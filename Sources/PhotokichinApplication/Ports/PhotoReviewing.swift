import Foundation
import PhotokichinDomain

/// Coordinates in the displayed, orientation-corrected image, measured from the top left.
package enum FocusTarget: Sendable {
    case eye(near: CGPoint?)
    case manual(CGPoint)
}

package enum FocusLocation: Sendable {
    case eye, manual, unconfirmed
}

package struct FocusSample: Sendable {
    package let overview: Data
    package let imageSize: CGSize
    package let crop: Data
    package let cropSize: CGSize
    package let center: CGPoint
    package let location: FocusLocation
    package let sharpness: Double

    package init(overview: Data, imageSize: CGSize, crop: Data, cropSize: CGSize, center: CGPoint, location: FocusLocation, sharpness: Double) {
        self.overview = overview
        self.imageSize = imageSize
        self.crop = crop
        self.cropSize = cropSize
        self.center = center
        self.location = location
        self.sharpness = sharpness
    }
}

package struct ReviewPhoto: Identifiable, Sendable {
    package let id: String
    package let name: String
    package let preview: Data?

    package init(_ photo: PhotoGroup, preview: Data?) {
        id = photo.id
        name = photo.basename
        self.preview = preview
    }
}

package struct LabelMatch: Identifiable, Sendable {
    package let photo: ReviewPhoto
    package let exampleID: String
    package var id: String { photo.id }
    package init(photo: ReviewPhoto, exampleID: String) {
        self.photo = photo
        self.exampleID = exampleID
    }
}

package struct LabelCluster: Identifiable, Sendable {
    package let id: String
    package let examples: [ReviewPhoto]
    package let matches: [LabelMatch]
    package init(id: String, examples: [ReviewPhoto], matches: [LabelMatch]) {
        self.id = id
        self.examples = examples
        self.matches = matches
    }
}

package struct PhotoSearchHit: Identifiable, Sendable {
    package let photo: ReviewPhoto
    package let evidence: String
    package var id: String { photo.id }
    package init(photo: ReviewPhoto, evidence: String) {
        self.photo = photo
        self.evidence = evidence
    }
}

package protocol PhotoReviewing: Sendable {
    func focusSample(for photo: PhotoGroup, target: FocusTarget) async throws -> FocusSample?
    func labelClusters(examples: [PhotoGroup], candidates: [PhotoGroup], progress: @Sendable (Int) async -> Void) async throws -> [LabelCluster]
    func search(_ query: String, photos: [PhotoGroup], reference: PhotoGroup?, progress: @Sendable (Int, [PhotoSearchHit]) async -> Void) async throws -> String
}
