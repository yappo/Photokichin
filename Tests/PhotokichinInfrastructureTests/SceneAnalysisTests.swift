import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PhotokichinInfrastructure

@Suite("Vision scene selection")
struct SceneAnalysisTests {
    private func writePhoto(at url: URL, alternate: Bool = false, second: Int?) throws {
        let context = try #require(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: alternate ? 0 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        context.setFillColor(red: alternate ? 0.1 : 0.9, green: alternate ? 0.8 : 0.1, blue: 0.1, alpha: 1)
        if alternate {
            for n in stride(from: 0, to: 256, by: 24) {
                context.fill(CGRect(x: n, y: 0, width: 12, height: 256))
            }
        } else {
            context.fillEllipse(in: CGRect(x: 52, y: 52, width: 152, height: 152))
        }
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [:]
        if let second {
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: String(format: "2026:12:10 12:00:%02d", second)]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test("Grouping requires both capture time and matching previews; a replaced photo invalidates its feature")
    func groupShots() async throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let reader = ImageIOMediaReader(pipeline: InfrastructureTestSupport.metadataPipeline)
        let cacheURL = tmp.appending(path: "cache/scene.sqlite")
        let analyzer = VisionSceneAnalyzer(reader: reader, cacheURL: cacheURL)
        let seconds: [Int?] = [0, 1, 2, 30, nil]
        for (index, second) in seconds.enumerated() {
            try writePhoto(at: tmp.appending(path: "\(index).jpg"), alternate: index == 2, second: second)
        }
        try Data().write(to: tmp.appending(path: "0.CR3"))
        let shots = try InfrastructureTestSupport.scan(root: tmp).sorted { $0.basename < $1.basename }
        #expect(shots.count == 5)
        #expect(shots[0].rawURL != nil)
        let result = try await analyzer.analyze(shots) { _ in }
        #expect(result.sceneByPhoto == [shots[0].id: shots[0].id, shots[1].id: shots[0].id])
        #expect(result.unavailableCount == 1)
        let preview = try #require(reader.thumbnailData(url: tmp.appending(path: "0.jpg"), maxPixel: 512))
        let cache = try #require(SceneFeatureCache(url: cacheURL))
        #expect(cache.read(Data(SHA256.hash(data: preview))) != nil)
        try writePhoto(at: tmp.appending(path: "1.jpg"), alternate: true, second: 1)
        let replaced = try await analyzer.analyze(shots) { _ in }
        #expect(replaced.sceneByPhoto == [shots[1].id: shots[1].id, shots[2].id: shots[1].id])
    }
}
