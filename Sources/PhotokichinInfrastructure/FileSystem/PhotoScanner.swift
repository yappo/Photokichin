import Foundation
import PhotokichinApplication
import PhotokichinDomain

struct PhotoScanner: PhotoScanning {
    private let classifier: any MediaFormatClassifying
    private let traversalPolicy: FilesystemTraversalPolicy

    init(
        classifier: any MediaFormatClassifying,
        traversalPolicy: FilesystemTraversalPolicy
    ) {
        self.classifier = classifier
        self.traversalPolicy = traversalPolicy
    }

    func scan(
        root: URL,
        initialPresentationBatchSize: Int,
        initialPresentationGroupTarget: Int,
        progress: (@Sendable ([PhotoGroup], Int) -> Void)?
    ) throws -> [PhotoGroup] {
        try Self.scan(
            root: root,
            initialPresentationBatchSize: initialPresentationBatchSize,
            initialPresentationGroupTarget: initialPresentationGroupTarget,
            progress: progress ?? { _, _ in },
            classifier: classifier,
            traversalPolicy: traversalPolicy
        )
    }

    private static func scan(
        root: URL,
        initialPresentationBatchSize: Int,
        initialPresentationGroupTarget: Int,
        progress: @escaping @Sendable ([PhotoGroup], Int) -> Void,
        classifier: any MediaFormatClassifying,
        traversalPolicy: FilesystemTraversalPolicy
    ) throws -> [PhotoGroup] {
        // Ask the card for file attributes only after the extension identifies
        // a photo or movie. Removable media can contain thousands of control
        // and sidecar files, and each resourceValues call can be a separate
        // round trip to the card reader.
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        var scanError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in scanError = error; return false }
        ) else { throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: root.path]) }

        var groups: [String: PhotoGroup] = [:]
        var supportedFileCount = 0
        let presentationBatchSize = max(1, initialPresentationBatchSize)
        let presentationTarget = max(1, initialPresentationGroupTarget)
        var nextPresentationCount = min(presentationBatchSize, presentationTarget)
        for case let url as URL in enumerator {
            if Task.isCancelled { return [] }
            // Support contributions own directory traversal rules. Evaluate
            // them before classification or any resource access so skipped
            // subtrees never cause a card round trip.
            if url.hasDirectoryPath, traversalPolicy.shouldSkipDirectory(url) {
                enumerator.skipDescendants()
                continue
            }

            // This check must precede resourceValues: unsupported files such
            // as CTG and camera control files should not touch the card again.
            guard let variant = classifier.variant(forFilename: url.lastPathComponent) else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }

            supportedFileCount += 1
            let stem = url.deletingPathExtension().standardizedFileURL.path
            var group = groups[stem] ?? Self.photoGroup(id: stem, url: url, date: values.contentModificationDate)
            var primary = url
            if let existing = group.url(for: variant), existing != url {
                // Keep the conventional JPEG/RAW pair together regardless of directory order.
                let preferred = SourceIdentity.prefers(url, over: existing, variant: variant)
                let extra = preferred ? existing : url
                primary = preferred ? url : existing
                let id = "file:" + extra.standardizedFileURL.path
                var single = Self.photoGroup(id: id, url: extra, date: (try? extra.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
                single.setFile(extra, for: variant)
                groups[id] = single
            }
            group.setFile(primary, for: variant)
            groups[stem] = group

            // Build the initial list one renderable grid row at a time. Both
            // the row width and the upper bound come from the measured list
            // layout, so the scanner contains no fixed photo/file threshold.
            // Once the visible viewport and its adjacent prefetch viewports
            // are populated, visibility tracking owns further scheduling.
            if groups.count >= nextPresentationCount,
               nextPresentationCount <= presentationTarget {
                progress(sortedGroups(groups), supportedFileCount)
                if nextPresentationCount == presentationTarget {
                    nextPresentationCount = .max
                } else {
                    nextPresentationCount = min(
                        presentationTarget,
                        nextPresentationCount + presentationBatchSize
                    )
                }
            }
        }

        if let scanError { throw scanError }
        let result = sortedGroups(groups)
        progress(result, supportedFileCount)
        return result
    }

    private static func photoGroup(id: String, url: URL, date: Date?) -> PhotoGroup {
        PhotoGroup(id: id, basename: url.deletingPathExtension().lastPathComponent,
                   directory: url.deletingLastPathComponent(), renderedImageURL: nil, rawURL: nil, movieURL: nil,
                   captureDate: date, metadata: .empty, importedRenderedImage: false, importedRAW: false, isMetadataLoaded: false)
    }

    private static func sortedGroups(_ groups: [String: PhotoGroup]) -> [PhotoGroup] {
        var result = groups.values.sorted {
            if $0.captureDate != $1.captureDate { return ($0.captureDate ?? .distantFuture) < ($1.captureDate ?? .distantFuture) }
            return $0.basename.localizedStandardCompare($1.basename) == .orderedAscending
        }
        for index in result.indices {
            result[index].presentationOrder = index
        }
        return result
    }

}
