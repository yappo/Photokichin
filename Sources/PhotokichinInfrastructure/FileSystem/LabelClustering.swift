import Foundation
import PhotokichinApplication
import PhotokichinDomain
import Vision

extension LocalPhotoReviewer {
    @concurrent
    func labelClusters(examples: [PhotoGroup], candidates: [PhotoGroup], progress: @Sendable (Int) async -> Void) async throws -> [LabelCluster] {
        struct Example {
            let photo: PhotoGroup
            let feature: FeaturePrintObservation
            let cluster: Int
        }
        struct Match {
            let photo: PhotoGroup
            let example: String
            let distance: Double

            func precedes(_ other: Match) -> Bool {
                distance == other.distance ? photo.id < other.photo.id : distance < other.distance
            }
        }
        let cache = SceneFeatureCache(url: sceneAnalyzer.cacheURL)
        var references: [Example] = []
        var representatives: [Example] = []
        for (index, photo) in examples.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: 16) { await progress(index) }
            guard let feature = try await sceneAnalyzer.feature(for: photo, cache: cache) else { continue }
            let nearest = representatives.compactMap { item in
                (try? feature.distance(to: item.feature)).map { (item.cluster, $0) }
            }.min { $0.1 < $1.1 }
            let cluster = nearest.flatMap { $0.1 <= 0.65 ? $0.0 : nil } ?? representatives.count
            let example = Example(photo: photo, feature: feature, cluster: cluster)
            if cluster == representatives.count { representatives.append(example) }
            references.append(example)
        }
        guard !references.isEmpty else { return [] }
        var matches = Array(repeating: [Match](), count: representatives.count)
        let exampleIDs = Set(examples.map(\.id))
        for (index, photo) in candidates.enumerated() where !exampleIDs.contains(photo.id) {
            try Task.checkCancellation()
            if index.isMultiple(of: 16) { await progress(examples.count + index) }
            guard let feature = try await sceneAnalyzer.feature(for: photo, cache: cache) else { continue }
            var closest: (Example, Double)?
            for example in references {
                guard let distance = try? feature.distance(to: example.feature),
                      distance < (closest?.1 ?? .infinity) else { continue }
                closest = (example, distance)
            }
            guard let (seed, distance) = closest, distance <= 0.80 else { continue }
            let match = Match(photo: photo, example: seed.photo.id, distance: distance)
            let cluster = seed.cluster
            let slot = matches[cluster].firstIndex(where: match.precedes) ?? matches[cluster].count
            if slot < 10 {
                matches[cluster].insert(match, at: slot)
                if matches[cluster].count > 10 { matches[cluster].removeLast() }
            }
        }
        await progress(examples.count + candidates.count)
        let members = Dictionary(grouping: references, by: \.cluster)
        return try representatives.map { representative in
            try Task.checkCancellation()
            let examples = try (members[representative.cluster] ?? []).map { item in
                try Task.checkCancellation()
                return ReviewPhoto(item.photo, preview: preview(item.photo, maxPixel: 144))
            }
            let ranked = try matches[representative.cluster].map { item in
                try Task.checkCancellation()
                return LabelMatch(photo: ReviewPhoto(item.photo, preview: preview(item.photo, maxPixel: 144)), exampleID: item.example)
            }
            return LabelCluster(id: representative.photo.id, examples: examples, matches: ranked)
        }
    }
}
