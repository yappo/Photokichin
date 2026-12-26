import CoreImage
import Foundation
import ImageIO
import PhotokichinApplication
import PhotokichinDomain
import UniformTypeIdentifiers
import Vision

struct LocalPhotoReviewer: PhotoReviewing {
    let reader: ImageIOMediaReader
    let sceneAnalyzer: VisionSceneAnalyzer
    let context = CIContext(options: [.cacheIntermediates: false])

    func preview(_ photo: PhotoGroup, maxPixel: Int) -> Data? {
        for url in [photo.renderedImageURL, photo.rawURL].compactMap({ $0 }) {
            if let data = reader.thumbnailData(url: url, maxPixel: maxPixel) { return data }
        }
        return nil
    }

    @concurrent
    func focusSample(for photo: PhotoGroup, target: FocusTarget) async throws -> FocusSample? {
        for url in [photo.renderedImageURL, photo.rawURL].compactMap({ $0 }) {
            try Task.checkCancellation()
            if let sample = readSample(url, target: target) { return sample }
        }
        return nil
    }

    private func readSample(_ url: URL, target: FocusTarget) -> FocusSample? {
        guard let source = reader.imageSource(for: url),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let full = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              full.width == width, full.height == height else { return nil }

        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 768]
        guard let overview = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let preview = encode(overview, as: .jpeg) else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int32 ?? 1
        let image = CIImage(cgImage: full).oriented(forExifOrientation: orientation)
        let bounds = image.extent
        let point: CGPoint
        let location: FocusLocation
        switch target {
        case .manual(let selected):
            point = selected
            location = .manual
        case .eye(let reference):
            let eye = detectEye(in: overview, near: reference)
            point = eye ?? reference ?? CGPoint(x: 0.5, y: 0.5)
            location = eye == nil ? .unconfirmed : .eye
        }
        let w = min(192, bounds.width), h = min(192, bounds.height)
        let x = (bounds.minX + point.x * bounds.width - w / 2).rounded()
        let y = (bounds.maxY - point.y * bounds.height - h / 2).rounded()
        let rect = CGRect(x: min(max(bounds.minX, x), bounds.maxX - w),
                          y: min(max(bounds.minY, y), bounds.maxY - h), width: w, height: h)
        guard let pixels = context.createCGImage(image, from: rect),
              let data = encode(pixels, as: .png) else { return nil }
        // Score only the immediate neighborhood of the requested eye/subject, even near borders.
        let localX = bounds.minX + point.x * bounds.width - rect.minX
        let localY = rect.maxY - (bounds.maxY - point.y * bounds.height)
        let radius = min(16, min(w, h) / 2)
        let detail = CGRect(x: localX - radius, y: localY - radius, width: radius * 2, height: radius * 2)
            .integral.intersection(CGRect(origin: .zero, size: rect.size))
        guard let patch = pixels.cropping(to: detail) else { return nil }
        return FocusSample(overview: preview, imageSize: bounds.size, crop: data, cropSize: rect.size,
                           center: point, location: location, sharpness: sharpness(of: patch))
    }

    private func detectEye(in image: CGImage, near target: CGPoint?) -> CGPoint? {
        let request = VNDetectFaceLandmarksRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        func center(_ eye: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let points = eye?.pointsInImage(imageSize: size), !points.isEmpty else { return nil }
            return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count) / size.width,
                           y: 1 - points.map(\.y).reduce(0, +) / CGFloat(points.count) / size.height)
        }
        let faces = (request.results ?? []).sorted { $0.boundingBox.width > $1.boundingBox.width }.map { face in
            (left: center(face.landmarks?.leftEye), right: center(face.landmarks?.rightEye))
        }
        return Self.selectEye(in: faces, near: target)
    }

    static func selectEye(in faces: [(left: CGPoint?, right: CGPoint?)], near target: CGPoint?) -> CGPoint? {
        guard let target else { return faces.lazy.compactMap { $0.left ?? $0.right }.first }
        // Compare faces for ambiguity only after choosing the nearer eye of each face.
        let ranked = faces.compactMap { face -> (CGPoint, CGFloat)? in
            [face.left, face.right].compactMap { $0 }
                .map { ($0, hypot($0.x - target.x, $0.y - target.y)) }
                .min { $0.1 < $1.1 }
        }.sorted { $0.1 < $1.1 }
        guard let nearest = ranked.first, nearest.1 < 0.18 else { return nil }
        if ranked.count > 1, ranked[1].1 - nearest.1 < 0.04 { return nil }
        return nearest.0
    }

    private func encode(_ image: CGImage, as format: UTType) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, format.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func sharpness(of image: CGImage) -> Double {
        let w = image.width, h = image.height
        guard w > 2, h > 2 else { return 0 }
        var pixels = [UInt8](repeating: 0, count: w * h)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let gray = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
            gray.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let values = bytes.bindMemory(to: UInt8.self)
            var total = 0.0
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    let dx = Double(values[i+1]) - Double(values[i-1])
                    let dy = Double(values[i+w]) - Double(values[i-w])
                    total += dx * dx + dy * dy
                }
            }
            return total / Double((w-2) * (h-2))
        }
    }
}
