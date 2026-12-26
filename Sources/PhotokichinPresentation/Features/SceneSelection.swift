import Foundation
import PhotokichinDomain
import PhotokichinApplication

struct SceneSection {
    let sceneID: String?
    var photos: [PhotoGroup]

    func visiblePhotos(expanded: Set<String>) -> [PhotoGroup] {
        guard let sceneID, !expanded.contains(sceneID) else { return photos }
        return Array(photos.prefix(1))
    }
}

extension AppModel {
    var canStartSceneAnalysis: Bool {
        sourceURL != nil && !isCameraSource && !isScanning && !isBusy && groups.count > 1
    }

    func toggleSceneGrouping() {
        if sceneAnalysis != nil || sceneProgress != nil {
            _ = cancelSceneGrouping()
            return
        }
        guard canStartSceneAnalysis else { return }
        let token = UUID()
        sceneAnalysisToken = token
        let previous = sceneAnalysisTask
        var days = groupedPhotos
        let priorityDay = firstVisiblePhotoID.flatMap { groupByID[$0]?.dateKey } ?? focusedGroup?.dateKey
        if let index = days.firstIndex(where: { $0.0 == priorityDay }), index > 0 {
            let visibleDay = days.remove(at: index)
            days.insert(visibleDay, at: 0)
        }
        let analyzer = useCases.sceneAnalyzer
        sceneProgress = 0
        sceneAnalysisTask = Task(priority: .utility) { [weak self] in
            await previous?.value
            var completed = 0
            do {
                for (_, photos) in days {
                    try Task.checkCancellation()
                    let offset = completed
                    let day = try await analyzer.analyze(photos) { [weak self] count in
                        await self?.updateSceneProgress(offset + count, token: token)
                    }
                    try Task.checkCancellation()
                    guard let self, sceneAnalysisToken == token else { return }
                    completed += photos.count
                    if sceneAnalysis == nil { sceneAnalysis = SceneAnalysis() }
                    sceneAnalysis?.sceneByPhoto.merge(day.sceneByPhoto) { _, new in new }
                    sceneAnalysis?.unavailableCount += day.unavailableCount
                    var keepVisible = focusedIDs
                    if let firstVisiblePhotoID { keepVisible.insert(firstVisiblePhotoID) }
                    if let viewerGroupID { keepVisible.insert(viewerGroupID) }
                    revealScenes(containing: keepVisible, in: day)
                    sceneProgress = completed
                    if !day.sceneByPhoto.isEmpty { rebuildNavigation() }
                }
            } catch {
                guard !Task.isCancelled, let self, sceneAnalysisToken == token else { return }
                errorMessage = "似たカットを調べられませんでした。"
            }
            guard let self, sceneAnalysisToken == token else { return }
            sceneAnalysisTask = nil
            sceneProgress = nil
        }
    }

    private func updateSceneProgress(_ count: Int, token: UUID) {
        if sceneAnalysisToken == token { sceneProgress = count }
    }

    func revealScenes(containing ids: Set<String>, in analysis: SceneAnalysis) {
        for id in ids {
            if let sceneID = analysis.sceneByPhoto[id], sceneID != id { expandedScenes.insert(sceneID) }
        }
    }

    @discardableResult
    func cancelSceneGrouping() -> Task<Void, Never>? {
        let task = sceneAnalysisTask
        task?.cancel()
        sceneAnalysisToken = UUID()
        sceneProgress = nil
        let hadResults = sceneAnalysis != nil
        sceneAnalysis = nil
        expandedScenes.removeAll()
        if hadResults {
            rebuildNavigation()
            let remaining = focusedIDs.filter { navigationPositionByID[$0] != nil }
            if remaining.count != focusedIDs.count {
                if remaining.isEmpty { focusFirstVisiblePhoto() }
                else { setFocus(ids: remaining) }
            }
        }
        // Keep the handle until a subsequent request has waited for outstanding I/O.
        return task
    }

    func toggleScene(_ id: String, representative: PhotoGroup) {
        if expandedScenes.remove(id) == nil { expandedScenes.insert(id) }
        rebuildNavigation()
        let visibleFocus = focusedIDs.filter { navigationPositionByID[$0] != nil }
        if visibleFocus.count != focusedIDs.count {
            if visibleFocus.isEmpty { focus(representative) }
            else { setFocus(ids: visibleFocus) }
        }
    }

    func sceneSections(for photos: [PhotoGroup]) -> [SceneSection]? {
        guard let analysis = sceneAnalysis, !analysis.sceneByPhoto.isEmpty else { return nil }
        var sections: [SceneSection] = []
        for photo in photos {
            let scene = analysis.sceneByPhoto[photo.id]
            if let last = sections.indices.last, sections[last].sceneID == scene {
                sections[last].photos.append(photo)
            } else {
                sections.append(SceneSection(sceneID: scene, photos: [photo]))
            }
        }
        return sections.contains { $0.sceneID != nil && $0.photos.count > 1 } ? sections : nil
    }
}
