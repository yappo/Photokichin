import CryptoKit
import Foundation
import PhotokichinApplication
import PhotokichinDomain
import Vision

struct VisionSceneAnalyzer: SceneAnalyzing {
    let reader: any MediaReading
    let cacheURL: URL

    // Revision 2 distances are not probabilities. Compare adjacent frames and
    // the first frame to keep a pan from chaining two unrelated subjects.
    private func matches(_ print: FeaturePrintObservation, _ other: FeaturePrintObservation) -> Bool {
        guard let distance = try? print.distance(to: other) else { return false }
        return distance <= 0.38
    }

    @concurrent
    func analyze(_ photos: [PhotoGroup], progress: @Sendable (Int) async -> Void) async throws -> SceneAnalysis {
        let cache = SceneFeatureCache(url: cacheURL)
        var result = SceneAnalysis()
        var unavailable: Set<String> = []
        var anchor: (id: String, date: Date, feature: FeaturePrintObservation)?
        var previous: (photo: PhotoGroup, date: Date, feature: FeaturePrintObservation?)?

        for (index, photo) in photos.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: 32) { await progress(index) }
            guard let date = captureDate(for: photo) else {
                previous = nil
                anchor = nil
                unavailable.insert(photo.id)
                continue
            }

            var currentFeature: FeaturePrintObservation?
            if let last = previous, last.photo.directory == photo.directory,
               abs(date.timeIntervalSince(last.date)) <= 4 {
                let lastFeature: FeaturePrintObservation?
                if let known = last.feature { lastFeature = known }
                else { lastFeature = try await feature(for: last.photo, cache: cache) }
                currentFeature = try await feature(for: photo, cache: cache)
                if let lastFeature, let currentFeature, matches(currentFeature, lastFeature) {
                    if let first = anchor,
                       abs(date.timeIntervalSince(first.date)) <= 12,
                       matches(currentFeature, first.feature) {
                        result.sceneByPhoto[photo.id] = first.id
                    } else if anchor == nil {
                        anchor = (last.photo.id, last.date, lastFeature)
                        result.sceneByPhoto[last.photo.id] = last.photo.id
                        result.sceneByPhoto[photo.id] = last.photo.id
                    } else {
                        // The previous frame already belongs to the old scene.
                        anchor = nil
                    }
                } else {
                    anchor = nil
                }
                if currentFeature == nil { unavailable.insert(photo.id) }
                if lastFeature == nil { unavailable.insert(last.photo.id) }
            } else {
                anchor = nil
            }
            previous = (photo, date, currentFeature)
        }
        try Task.checkCancellation()
        result.unavailableCount = unavailable.count
        return result
    }

    private func captureDate(for photo: PhotoGroup) -> Date? {
        if let date = photo.metadata.captureDate { return date }
        for url in [photo.renderedImageURL, photo.rawURL].compactMap({ $0 }) {
            if let date = reader.readMetadata(url: url)?.captureDate { return date }
        }
        return nil
    }

    private func feature(for photo: PhotoGroup, cache: SceneFeatureCache?) async throws -> FeaturePrintObservation? {
        for url in [photo.renderedImageURL, photo.rawURL].compactMap({ $0 }) {
            try Task.checkCancellation()
            guard let preview = reader.thumbnailData(url: url, maxPixel: 512) else { continue }
            let key = Data(SHA256.hash(data: preview))
            if let hit = cache?.read(key) { return hit }
            try Task.checkCancellation()
            if let feature = try? await GenerateImageFeaturePrintRequest(.revision2).perform(on: preview) {
                cache?.store(feature, key: key)
                return feature
            }
        }
        try Task.checkCancellation()
        return nil
    }
}
