import PhotokichinDomain

/// Identifiers always refer to whole shots (including their RAW companion).
package struct SceneAnalysis: Sendable {
    package var sceneByPhoto: [String: String] = [:]
    package var unavailableCount = 0

    package init() {}
}

package protocol SceneAnalyzing: Sendable {
    func analyze(_ photos: [PhotoGroup], progress: @Sendable (Int) async -> Void) async throws -> SceneAnalysis
}
