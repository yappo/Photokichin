import CryptoKit
import Foundation
import Testing
@testable import PhotokichinApplication
@testable import PhotokichinDomain
@testable import PhotokichinInfrastructure

@Suite("Library verification and recovery")
struct LibraryRecoveryTests {
    private func makeDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func copiedLibraryChecksItsOwnFilesWhileOriginalIsOnline() throws {
        let original = try makeDirectory()
        let copy = original.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: copy)
        }
        let data = Data("original".utf8)
        let photo = original.appendingPathComponent("IMG.JPG")
        try data.write(to: photo)
        do {
            let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: original)
            try catalog.recordImport(sourceKey: "card", variant: .renderedImage, destinationURL: photo, sha256: hash(data))
        }
        try FileManager.default.copyItem(at: original, to: copy)
        let copiedPhoto = copy.appendingPathComponent("IMG.JPG")
        try FileManager.default.removeItem(at: copiedPhoto)
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: copy)
        #expect(catalog.integrityReport() != "ok")
        #expect(try catalog.inspectLibrary().summary.missingCount == 1)
        #expect(catalog.issues().first?.lastKnownURL.standardizedFileURL == copiedPhoto.standardizedFileURL)
        #expect(!catalog.isImported(sourceKey: "card", variant: .renderedImage))
    }

    @Test func sameSizeConflictPersistsUntilTheCorrectBytesReturn() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let photo = root.appendingPathComponent("IMG.JPG")
        let data = Data("AAAA".utf8)
        try data.write(to: photo)
        try catalog.recordImport(sourceKey: "card", variant: .renderedImage, destinationURL: photo, sha256: hash(data))
        try Data("BBBB".utf8).write(to: photo)
        #expect(catalog.integrityReport().contains("内容不一致 1件"))
        #expect(catalog.issues().first?.lastKnownURL.standardizedFileURL == photo.standardizedFileURL)
        #expect(try catalog.inspectLibrary().summary.conflictCount == 1)
        #expect(!catalog.isImported(sourceKey: "card", variant: .renderedImage))
        try data.write(to: photo)
        #expect(try catalog.inspectLibrary().issues.isEmpty)
        #expect(catalog.isImported(sourceKey: "card", variant: .renderedImage))
    }

    @Test func recoveryRejectsReusedFilenameAndRestoresTheRecordedDestination() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let original = Data("original".utf8)
        let destination = root.appendingPathComponent("saved.JPG")
        let source = root.appendingPathComponent("replacement.JPG")
        try original.write(to: destination)
        try catalog.recordImport(sourceKey: "card", variant: .renderedImage, destinationURL: destination, sha256: hash(original))
        try FileManager.default.removeItem(at: destination)
        let issue = try #require(catalog.inspectLibrary().issues.first)
        try Data("replaced".utf8).write(to: source)
        let transfer = FileTransferService()
        #expect(throws: (any Error).self) {
            try transfer.restoreFile(from: source, issue: issue, catalog: catalog, cancellation: ImportCancellationToken())
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(catalog.issues().first?.expectedSHA256 == hash(original))
        try original.write(to: source)
        try transfer.restoreFile(from: source, issue: issue, catalog: catalog, cancellation: ImportCancellationToken())
        #expect(try Data(contentsOf: destination) == original)
        #expect(catalog.issues().isEmpty)
    }

    @Test func reusingNameAfterRelinkDoesNotReplaceTheMovedAsset() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let old = root.appendingPathComponent("IMG.JPG")
        let moved = root.appendingPathComponent("moved/IMG.JPG")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("original".utf8).write(to: old)
        try catalog.registerLibraryAssets(InfrastructureTestSupport.scan(root: root))
        try FileManager.default.moveItem(at: old, to: moved)
        let issue = try #require(catalog.inspectLibrary().issues.first)
        try catalog.relink(issueID: issue.id, to: moved)
        try Data("new".utf8).write(to: old)
        try catalog.registerLibraryAssets(InfrastructureTestSupport.scan(root: root))
        #expect(catalog.summary().registeredAssetCount == 2)
        #expect(catalog.libraryAssetStatus(for: moved))
        #expect(catalog.libraryAssetStatus(for: old))
    }

    @Test func forgettingLastVariantRetiresItsLabels() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let jpg = root.appendingPathComponent("IMG.JPG"), raw = root.appendingPathComponent("IMG.CR3")
        for url in [jpg, raw] { try Data(url.pathExtension.utf8).write(to: url) }
        try catalog.registerLibraryAssets(InfrastructureTestSupport.scan(root: root))
        let id = try #require(catalog.photoID(for: jpg))
        let label = try catalog.createLabel(name: "納品済", colorHex: "#FF9900")
        try catalog.setLabel(label.id, on: [id], assigned: true)
        try FileManager.default.removeItem(at: jpg)
        try catalog.forget(issueID: #require(catalog.inspectLibrary().issues.first).id)
        #expect(catalog.transferredLabels(for: id).count == 1)
        try FileManager.default.removeItem(at: raw)
        try catalog.forget(issueID: #require(catalog.inspectLibrary().issues.first).id)
        try Data("different photograph".utf8).write(to: jpg)
        try catalog.registerLibraryAssets(InfrastructureTestSupport.scan(root: root))
        let newID = try #require(catalog.photoID(for: jpg))
        #expect(newID != id && catalog.transferredLabels(for: newID).isEmpty)
    }

    @Test func competingRenderedFilesAreAllSelectableAndHaveDistinctHistory() throws {
        let source = try makeDirectory(), destination = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let catalog = try InfrastructureTestSupport.catalogStore(libraryRoot: destination)
        for name in ["IMG.HIF", "IMG.CR3", "IMG.JPG"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let groups = try InfrastructureTestSupport.scan(root: source)
        #expect(groups.count == 2)
        #expect(groups.first { $0.rawURL != nil }?.renderedImageURL?.pathExtension == "JPG")
        for group in groups {
            let result = try FileTransferService().importGroup(group, to: destination, template: "out", catalog: catalog)
            #expect(result.failedCount == 0)
        }
        #expect(catalog.summary().importedFileCount == 3)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("out").path)) == ["IMG.JPG","IMG.HIF","IMG.CR3"])
    }

    @Test func explicitExifOffsetsPreserveBothTheInstantAndShootingDay() throws {
        let reader = ImageIOMediaReader(pipeline: InfrastructureTestSupport.metadataPipeline)
        func metadata(offset: String) throws -> PhotoMetadata {
            try #require(reader.readMetadata(properties: ["{Exif}": [
                "DateTimeOriginal": "2026:07:01 00:15:00", "OffsetTimeOriginal": offset
            ]], filename: "IMG.JPG"))
        }
        let tokyo = try metadata(offset: "+09:00"), utc = try metadata(offset: "+00:00")
        let tokyoInstant = try #require(tokyo.captureDate), utcInstant = try #require(utc.captureDate)
        #expect(utcInstant.timeIntervalSince(tokyoInstant) == 9 * 3600)
        #expect(tokyo.captureLocalDate == utc.captureLocalDate)
    }

    @Test func removingAFolderIsReportedAsAReadError() throws {
        let root = try makeDirectory()
        #expect(try InfrastructureTestSupport.scan(root: root).isEmpty)
        try FileManager.default.removeItem(at: root)
        #expect(throws: (any Error).self) { try InfrastructureTestSupport.scan(root: root) }
    }
}
