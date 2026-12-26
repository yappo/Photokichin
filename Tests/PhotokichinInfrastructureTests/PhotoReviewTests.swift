import CoreImage
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import PhotokichinApplication
@testable import PhotokichinDomain
@testable import PhotokichinInfrastructure

@Suite("On-device photo review")
struct PhotoReviewTests {
    private func makeReviewer(_ root: URL) -> LocalPhotoReviewer {
        let reader = ImageIOMediaReader(pipeline: InfrastructureTestSupport.metadataPipeline)
        return LocalPhotoReviewer(reader: reader, sceneAnalyzer: VisionSceneAnalyzer(reader: reader, cacheURL: root.appending(path: "features.sqlite")))
    }

    private func shot(_ url: URL) -> PhotoGroup {
        PhotoGroup(id: url.path, basename: url.deletingPathExtension().lastPathComponent, directory: url.deletingLastPathComponent(),
                   renderedImageURL: url, rawURL: nil, movieURL: nil, captureDate: nil, metadata: .empty,
                   importedRenderedImage: false, importedRAW: false, isMetadataLoaded: false)
    }

    private func writeChart(_ url: URL, blur: Double) throws {
        let context = try #require(CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
        context.setFillColor(gray: 0, alpha: 1)
        // Upper left of the unrotated image becomes upper right after orientation 6.
        for x in stride(from: 0, to: 320, by: 8) { context.fill(CGRect(x: x, y: 200, width: 4, height: 200)) }
        let chart = CIImage(cgImage: try #require(context.makeImage()))
        let filtered = blur == 0 ? chart : chart.clampedToExtent().applyingGaussianBlur(sigma: blur)
        let image = try #require(CIContext().createCGImage(filtered, from: chart.extent))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(dest))
    }

    @Test("Oriented full-resolution crops measure only the chosen subject")
    func focusPatches() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reviewer = makeReviewer(dir)
        let sharp = shot(dir.appending(path: "sharp.jpg"))
        let blurred = shot(dir.appending(path: "blurred.jpg"))
        try writeChart(try #require(sharp.renderedImageURL), blur: 0)
        try writeChart(try #require(blurred.renderedImageURL), blur: 2)
        let target = FocusTarget.manual(CGPoint(x: 0.75, y: 0.25))
        let a = try #require(try await reviewer.focusSample(for: sharp, target: target))
        let b = try #require(try await reviewer.focusSample(for: blurred, target: target))
        let white = try #require(try await reviewer.focusSample(for: sharp, target: .manual(CGPoint(x: 0, y: 1))))
        #expect(a.location == .manual)
        #expect(a.imageSize == CGSize(width: 400, height: 640))
        let crop = try #require(CGImageSourceCreateWithData(a.crop as CFData, nil))
        let raster = try #require(CGImageSourceCreateImageAtIndex(crop, 0, nil))
        #expect(raster.width == 192 && raster.height == 192)
        #expect(a.sharpness > b.sharpness && b.sharpness > white.sharpness)
        let auto = try #require(try await reviewer.focusSample(for: sharp, target: .eye(near: nil)))
        #expect(auto.location == .unconfirmed)
        #expect(try await reviewer.focusSample(for: shot(dir.appending(path: "missing.jpg")), target: target) == nil)
    }

    @Test("Eye snapping picks either eye without treating the same face as two people")
    func eyeSelection() {
        let left = CGPoint(x: 0.45, y: 0.4)
        let right = CGPoint(x: 0.48, y: 0.4)
        let faces: [(left: CGPoint?, right: CGPoint?)] = [(left, right)]
        #expect(LocalPhotoReviewer.selectEye(in: faces, near: nil) == left)
        #expect(LocalPhotoReviewer.selectEye(in: faces, near: left) == left)
        #expect(LocalPhotoReviewer.selectEye(in: faces, near: right) == right)
        #expect(LocalPhotoReviewer.selectEye(in: [(nil, right)], near: nil) == right)
        #expect(LocalPhotoReviewer.selectEye(in: faces, near: .zero) == nil)
        let other = CGPoint(x: 0.54, y: 0.4)
        let between = CGPoint(x: 0.51, y: 0.4)
        #expect(LocalPhotoReviewer.selectEye(in: [(left, right), (other, nil)], near: between) == nil)
    }

    @Test("A rejected scene overrides a subject hit, while unavailable inference keeps it")
    func imageSearchEvidence() {
        let candidate = "被写体候補 · bird"
        #expect(LocalPhotoReviewer.resolvedEvidence(candidate, imageMatch: false) == nil)
        #expect(LocalPhotoReviewer.resolvedEvidence(candidate, imageMatch: nil) == candidate)
        #expect(LocalPhotoReviewer.resolvedEvidence(nil, imageMatch: nil) == nil)
        #expect(LocalPhotoReviewer.resolvedEvidence(nil, imageMatch: true) == "Apple Intelligence · 画像の内容")
    }

    @Test("Candidates link back to the closest exemplar, including within a shared cluster")
    func labelClusters() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appending(path: "A.jpg")
        try writeChart(a, blur: 0)
        let b = dir.appending(path: "B.jpg")
        let plain = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 400))
        try CIContext().writeJPEGRepresentation(of: plain, to: b, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let aCopy = dir.appending(path: "a-copy.jpg"), bCopy = dir.appending(path: "b-copy.jpg")
        try FileManager.default.copyItem(at: a, to: aCopy)
        try FileManager.default.copyItem(at: b, to: bCopy)
        let groups = try await makeReviewer(dir).labelClusters(examples: [shot(a), shot(b)], candidates: [shot(bCopy), shot(a), shot(aCopy)]) { _ in }
        #expect(Set(groups.flatMap(\.examples).map(\.id)) == [a.path, b.path])
        let matches = groups.flatMap(\.matches)
        #expect(matches.count == 2)
        #expect(matches.first { $0.id == aCopy.path }?.exampleID == a.path)
        #expect(matches.first { $0.id == bCopy.path }?.exampleID == b.path)
    }

    @Test("Search combines the camera day and EXIF lens without image inference")
    func metadataSearch() async throws {
        let root = FileManager.default.temporaryDirectory
        let reader = makeReviewer(root)
        let today = Calendar.current.startOfDay(for: .now)
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: today))
        let photos = [("a", yesterday, "RF24-70mm F2.8"), ("b", today, "RF24-70mm F2.8"), ("c", yesterday, "RF85mm F1.2")].map { name, day, lens in
            var group = shot(root.appending(path: name + ".jpg"))
            group.metadata.captureLocalDate = day
            group.metadata.lensModel = lens
            group.isMetadataLoaded = true
            return group
        }
        for query in ["昨日のこのレンズで撮った写真", "昨日のRF24-70mm F2.8で撮った写真"] {
            let ids = Mutex<[String]>([])
            _ = try await reader.search(query, photos: photos, reference: photos[0]) { _, batch in ids.withLock { $0.append(contentsOf: batch.map(\.id)) } }
            #expect(ids.withLock { $0 } == [photos[0].id])
        }
    }

    private static let owl = URL(fileURLWithPath: "/Library/User Pictures/Animals/Owl.heic")

    private static let guitar = URL(fileURLWithPath: "/Library/User Pictures/Instruments/Guitar.heic")
    private static let sunflower = URL(fileURLWithPath: "/Library/User Pictures/Flowers/Sunflower.heic")
    private static let hasSamples = [owl, guitar, sunflower].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }

    @Test("Visually different subjects within one label form separate groups", .enabled(if: hasSamples))
    func mixedSubjectGroups() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let seeds = [shot(Self.owl), shot(Self.guitar)]
        let groups = try await makeReviewer(dir).labelClusters(examples: seeds, candidates: seeds) { _ in }
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { $0.examples.count == 1 && $0.matches.isEmpty })
    }

    @Test("Japanese bird search finds the owl and excludes the flower and guitar", .enabled(if: hasSamples))
    func japaneseBirdSearch() async throws {
        let hits = Mutex<[PhotoSearchHit]>([])
        _ = try await makeReviewer(FileManager.default.temporaryDirectory).search("鳥が写っている写真", photos: [shot(Self.owl), shot(Self.sunflower), shot(Self.guitar)], reference: nil) { _, batch in
            hits.withLock { $0.append(contentsOf: batch) }
        }
        #expect(hits.withLock { $0.map(\.id) } == [Self.owl.path])
        #expect(hits.withLock { $0.map(\.evidence) } == ["Vision · bird"])
    }
}
