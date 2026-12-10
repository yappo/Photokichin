import Foundation
import Observation
import PhotokichinApplication
import PhotokichinDomain

enum ReviewTool: String, Identifiable {
    case focus = "ピントを等倍比較"
    case labels = "ラベルから似た写真を探す"
    case search = "写真を日本語で検索"
    var id: Self { self }
}

@MainActor @Observable
final class PhotoReviewModel {
    var tool: ReviewTool?
    var busy = false
    var status = ""
    var completed = 0
    var total = 0
    var focusPool: [PhotoGroup] = []
    var compared: [PhotoGroup] = []
    var samples: [String: FocusSample] = [:]
    var targets: [String: FocusTarget] = [:]
    var choices: [PhotoLabel] = []
    var labelID: String?
    var clusters: [LabelCluster] = []
    var hits: [PhotoSearchHit] = []
    var query = ""
    var searchAll = false
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    @discardableResult
    func cancel() -> Task<Void, Never>? {
        task?.cancel()
        generation = UUID()
        busy = false
        return task
    }

    @discardableResult
    func close() -> Task<Void, Never>? {
        let pending = cancel()
        tool = nil
        focusPool = []
        compared = []
        samples = [:]
        targets = [:]
        choices = []
        labelID = nil
        clusters = []
        hits = []
        status = ""
        completed = 0
        total = 0
        return pending
    }

    func run(total: Int, _ operation: @escaping @MainActor () async throws -> Void) {
        let previous = cancel()
        let token = generation
        busy = true
        status = ""
        completed = 0
        self.total = total
        task = Task(priority: .userInitiated) { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            do { try await operation() }
            catch { if !Task.isCancelled { status = error.localizedDescription } }
            if generation == token {
                busy = false
                task = nil
            }
        }
    }

    func updateProgress(_ value: Int, hits batch: [PhotoSearchHit] = []) {
        guard !Task.isCancelled else { return }
        completed = value
        hits.append(contentsOf: batch)
    }
}

extension AppModel {
    func openFocusComparison(_ photos: [PhotoGroup]) {
        guard photos.count >= 2, !isCameraSource, !isBusy, !isScanning else { return }
        review.close()
        review.focusPool = photos
        review.compared = Array(photos.prefix(4))
        review.tool = .focus
        updateFocusComparison()
    }

    func updateFocusComparison() {
        let photos = review.compared
        let targets = review.targets
        review.samples = [:]
        let reviewer = useCases.photoReviewer
        review.run(total: photos.count) { [review] in
            var reference: CGPoint?
            var missing = 0
            for (index, photo) in photos.enumerated() {
                try Task.checkCancellation()
                let target = targets[photo.id] ?? .eye(near: reference)
                let sample = try await reviewer.focusSample(for: photo, target: target)
                try Task.checkCancellation()
                if let sample {
                    review.samples[photo.id] = sample
                    if reference == nil, sample.location == .eye { reference = sample.center }
                } else { missing += 1 }
                review.updateProgress(index + 1)
            }
            if missing > 0 { review.status = "原寸画像を読み取れない写真が\(missing)枚あります。" }
        }
    }

    func openLabelReview() {
        review.close()
        review.choices = catalog?.labelSnapshot(for: []).labels ?? []
        review.labelID = review.choices.first?.id
        review.tool = .labels
        if review.labelID != nil { findLabelMatches() }
    }

    func findLabelMatches() {
        review.clusters = []
        guard let labelID = review.labelID, let catalog, let root = catalogRootURL else { return }
        let sourcePhotos = groups
        let libraryView = isLibraryView
        let browse = useCases.browsePhotos
        let reviewer = useCases.photoReviewer
        review.run(total: 0) { [review] in
            let libraryPhotos = try await browse.labeledPhotos(root: root, existing: libraryView ? sourcePhotos : nil, catalog: catalog, labelID: labelID)
            try Task.checkCancellation()
            let candidates = libraryView ? sourcePhotos.filter { $0.photoID != nil } : sourcePhotos
            review.total = libraryPhotos.count + candidates.count
            guard !libraryPhotos.isEmpty else { review.status = "このラベルに見本となる写真がありません。"; return }
            let clusters = try await reviewer.labelClusters(examples: libraryPhotos, candidates: candidates) { n in
                await review.updateProgress(n)
            }
            try Task.checkCancellation()
            review.clusters = clusters
            review.status = clusters.isEmpty ? "見本の画像を読み取れませんでした。" : "見本を\(clusters.count)組に分類しました。各組に近い候補を最大10枚表示します。"
        }
    }

    func approveLabel(for id: String) {
        guard let group = groupByID[id], let labelID = review.labelID, let root = catalogRootURL?.standardizedFileURL, let catalog else { return }
        if isLibraryView {
            guard let photoID = group.photoID else { return }
            do {
                try catalog.setLabel(labelID, on: [photoID], assigned: true)
                refreshLabelData()
                rebuildGroupedPhotos()
            } catch { review.status = error.localizedDescription }
        } else if pendingImportLabels[root]?[id]?.contains(labelID) == true {
            pendingImportLabels[root]?[id]?.remove(labelID)
        } else {
            pendingImportLabels[root, default: [:]][id, default: []].insert(labelID)
            selectAll(in: [group])
        }
    }

    func runPhotoSearch() {
        let text = review.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let photos = filteredGroupedPhotos.flatMap(\.1)
        let scenes = sceneAnalysis?.sceneByPhoto ?? [:]
        var seen = Set<String>()
        let input = review.searchAll ? photos : photos.filter { photo in
            guard let scene = scenes[photo.id] else { return true }
            return seen.insert(scene).inserted
        }
        let reference = navigationFocusedGroup
        let reviewer = useCases.photoReviewer
        review.hits = []
        review.run(total: input.count) { [review] in
            let status = try await reviewer.search(text, photos: input, reference: reference) { count, batch in
                await review.updateProgress(count, hits: batch)
            }
            try Task.checkCancellation()
            review.status = status
        }
    }
}
