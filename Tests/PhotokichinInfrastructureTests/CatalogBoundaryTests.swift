import CryptoKit
import Foundation
import Testing
@testable import PhotokichinDomain
@testable import PhotokichinApplication
@testable import PhotokichinInfrastructure

@Suite("Catalog boundaries")
struct CatalogBoundaryTests {
    /// Exercises CatalogStore's state boundaries through its public API.
    /// These tests use temporary libraries and ordinary files only.
    @Test("Import registration is unique and transactional")
    func recordImportBoundary() throws {
        let root = temporaryRoot(named: "catalog-record-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)

        let first = root.appendingPathComponent("first/IMG_0001.JPG")
        let second = root.appendingPathComponent("second/IMG_0001.JPG")
        try write(Data("first-content".utf8), to: first)
        try write(Data("second-content".utf8), to: second)
        let sourceKey = "volume:camera-boundary:DCIM/100EOS_R/IMG_0001:JPG"

        try store.recordImport(
            sourceKey: sourceKey,
            variant: .renderedImage,
            destinationURL: first,
            sha256: boundaryHash(first),
            sourceFilename: "IMG_0001.JPG"
        )
        try store.recordImport(
            sourceKey: sourceKey,
            variant: .renderedImage,
            destinationURL: second,
            sha256: boundaryHash(second),
            sourceFilename: "IMG_0001.JPG"
        )
        #expect(store.summary().importedFileCount == 1, "re-registering one source and variant must not create a duplicate")
        #expect(
            store.importedDestination(sourceKey: sourceKey, variant: .renderedImage)?.standardizedFileURL == second.standardizedFileURL,
            "re-registering one source and variant must update its destination"
        )
        #expect(store.isImported(sourceKey: sourceKey, variant: .renderedImage), "updated import must remain imported")

        let rollbackRoot = root.appendingPathComponent("rollback")
        try FileManager.default.createDirectory(at: rollbackRoot, withIntermediateDirectories: true)
        let valid = rollbackRoot.appendingPathComponent("IMG_VALID.JPG")
        try write(Data("valid-record".utf8), to: valid)
        let outside = root.deletingLastPathComponent().appendingPathComponent("Photokichin-outside-\(UUID().uuidString).JPG")
        defer { try? FileManager.default.removeItem(at: outside) }

        let before = store.summary().importedFileCount
        do {
            try store.recordImports([
                CatalogImportRecord(
                    sourceKey: "volume:camera-boundary:DCIM/100EOS_R/IMG_VALID:JPG",
                    variant: .renderedImage,
                    destinationURL: valid,
                    sha256: boundaryHash(valid),
                    fileSize: Int64(Data("valid-record".utf8).count)
                ),
                // This URL is outside the library. CatalogStore must reject it
                // after the first row has been prepared and roll back both.
                CatalogImportRecord(
                    sourceKey: "volume:camera-boundary:DCIM/100EOS_R/IMG_INVALID:JPG",
                    variant: .renderedImage,
                    destinationURL: outside,
                    sha256: String(repeating: "0", count: 64),
                    fileSize: 1
                )
            ])
            Issue.record("recordImports must fail when a row is outside the library")
        } catch {
            // Expected failure. The observable assertions below verify the
            // transaction was rolled back rather than partially committed.
        }
        #expect(store.summary().importedFileCount == before, "recordImports must roll back every row after a later row fails")
        #expect(
            store.importedDestination(sourceKey: "volume:camera-boundary:DCIM/100EOS_R/IMG_VALID:JPG", variant: .renderedImage) == nil,
            "a record before a failed recordImports row must not remain"
        )
        #expect(
            store.importedDestination(sourceKey: "volume:camera-boundary:DCIM/100EOS_R/IMG_INVALID:JPG", variant: .renderedImage) == nil,
            "a failed recordImports row must not be registered"
        )
    }

    @Test("Inspection reports missing, candidate, conflict, and unregistered files")
    func inspectionBoundary() throws {
        let root = temporaryRoot(named: "catalog-inspection-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("imported", isDirectory: true)
        let recovered = root.appendingPathComponent("recovered", isDirectory: true)
        let extra = root.appendingPathComponent("extra", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)

        let missing = imported.appendingPathComponent("IMG_MISSING.JPG")
        let missingData = Data("missing-data".utf8)
        let missingKey = "volume:inspection:DCIM/100EOS_R/IMG_MISSING:JPG"
        try record(store, sourceKey: missingKey, destination: missing, data: missingData)
        try FileManager.default.removeItem(at: missing)

        let candidate = imported.appendingPathComponent("IMG_CANDIDATE.JPG")
        let candidateFile = recovered.appendingPathComponent("IMG_CANDIDATE.JPG")
        let candidateData = Data("candidate-data".utf8)
        let candidateKey = "volume:inspection:DCIM/100EOS_R/IMG_CANDIDATE:JPG"
        try record(store, sourceKey: candidateKey, destination: candidate, data: candidateData)
        try FileManager.default.removeItem(at: candidate)
        try write(candidateData, to: candidateFile)

        let conflict = imported.appendingPathComponent("IMG_CONFLICT.JPG")
        let originalConflictData = Data("original-conflict-content".utf8)
        let changedConflictData = Data("changed".utf8)
        let conflictKey = "volume:inspection:DCIM/100EOS_R/IMG_CONFLICT:JPG"
        try write(originalConflictData, to: conflict)
        try record(store, sourceKey: conflictKey, destination: conflict, data: originalConflictData)
        // The same known path now contains different bytes and a different
        // size, which is the catalog's explicit conflict condition.
        try write(changedConflictData, to: conflict)

        let unregistered = extra.appendingPathComponent("IMG_UNREGISTERED.JPG")
        try write(Data("unregistered-data".utf8), to: unregistered)

        let inspection = try store.inspectLibrary()
        let issues = inspection.issues
        #expect(inspection.summary.unregisteredPhotoCount == 2, "inspectLibrary must report the recovered candidate and the unregistered photo")
        #expect(
            issues.contains { $0.sourceKey == missingKey && $0.issueType == "missing" && $0.candidateURL == nil },
            "inspectLibrary must report a known file with no candidate as missing"
        )
        #expect(
            issues.contains {
                $0.sourceKey == candidateKey &&
                $0.issueType == "candidate" &&
                $0.candidateURL?.standardizedFileURL == candidateFile.standardizedFileURL
            },
            "inspectLibrary must report a same-name, same-content candidate"
        )
        #expect(
            issues.contains { $0.sourceKey == conflictKey && $0.issueType == "conflict" && $0.candidateURL == nil },
            "inspectLibrary must report a same-name file with different content as a conflict"
        )
    }

    @Test("Relink accepts matching content and forget removes an issue")
    func relinkAndForgetBoundary() throws {
        let root = temporaryRoot(named: "catalog-relink-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        let imported = root.appendingPathComponent("imported", isDirectory: true)
        let recovered = root.appendingPathComponent("recovered", isDirectory: true)
        let wrong = root.appendingPathComponent("wrong", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recovered, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wrong, withIntermediateDirectories: true)
        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)

        let relinkPath = imported.appendingPathComponent("IMG_RELINK.JPG")
        let relinkKey = "volume:relink:DCIM/100EOS_R/IMG_RELINK:JPG"
        let expected = Data("the-correct-candidate".utf8)
        try record(store, sourceKey: relinkKey, destination: relinkPath, data: expected)
        try FileManager.default.removeItem(at: relinkPath)
        let correctCandidate = recovered.appendingPathComponent("IMG_RELINK.JPG")
        let wrongCandidate = wrong.appendingPathComponent("IMG_RELINK.JPG")
        try write(expected, to: correctCandidate)
        try write(Data("a-wrong-candidate!!".utf8), to: wrongCandidate)

        let forgetPath = imported.appendingPathComponent("IMG_FORGET.JPG")
        let forgetKey = "volume:relink:DCIM/100EOS_R/IMG_FORGET:JPG"
        try record(store, sourceKey: forgetKey, destination: forgetPath, data: Data("forget-me".utf8))
        try FileManager.default.removeItem(at: forgetPath)
        let inspection = try store.inspectLibrary()
        guard let relinkIssue = inspection.issues.first(where: { $0.sourceKey == relinkKey }),
              let forgetIssue = inspection.issues.first(where: { $0.sourceKey == forgetKey }) else {
            throw NSError(domain: "PhotokichinTests", code: 61, userInfo: [NSLocalizedDescriptionKey: "relink and forget issues were not created"])
        }
        #expect(relinkIssue.issueType == "candidate", "the correct same-name candidate must be offered for relink")

        do {
            try store.relink(issueID: relinkIssue.id, to: wrongCandidate)
            Issue.record("relink must reject a candidate with the wrong SHA-256")
        } catch {
            // Expected failure. The issue and destination remain unchanged.
        }
        #expect(
            store.issues().contains { $0.id == relinkIssue.id },
            "a rejected relink candidate must leave the issue open"
        )
        #expect(
            store.importedDestination(sourceKey: relinkKey, variant: .renderedImage)?.standardizedFileURL == relinkPath.standardizedFileURL,
            "a rejected relink candidate must not change the recorded destination"
        )

        try store.relink(issueID: relinkIssue.id, to: correctCandidate)
        #expect(
            store.importedDestination(sourceKey: relinkKey, variant: .renderedImage)?.standardizedFileURL == correctCandidate.standardizedFileURL,
            "relink must accept the candidate whose SHA-256 matches the record"
        )
        #expect(!store.issues().contains { $0.id == relinkIssue.id }, "a successful relink must resolve its issue")

        try store.forget(issueID: forgetIssue.id)
        #expect(!store.issues().contains { $0.id == forgetIssue.id }, "forget must remove the issue")
        #expect(store.importedDestination(sourceKey: forgetKey, variant: .renderedImage) == nil, "forget must remove the imported record")
        #expect(!store.isImported(sourceKey: forgetKey, variant: .renderedImage), "a forgotten record must not remain imported")
    }

    @Test("Legacy source identities migrate with conflict handling")
    func sourceIdentityMigrationBoundary() throws {
        let root = temporaryRoot(named: "catalog-source-migration-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceRoot = root.appendingPathComponent("card", isDirectory: true)
        let volumeUUID = "ABCDEF01-2345-6789-ABCD-EF0123456789"
        let successSource = sourceRoot.appendingPathComponent("DCIM/100EOS_R/IMG_SUCCESS.JPG")
        let conflictSource = sourceRoot.appendingPathComponent("DCIM/100EOS_R/IMG_CONFLICT.JPG")
        let otherCardSource = sourceRoot.appendingPathComponent("DCIM/100EOS_R/IMG_OTHER_CARD.JPG")
        let successLegacy = SourceIdentity.legacyKey(url: successSource, variant: .renderedImage)
        let conflictLegacy = SourceIdentity.legacyKey(url: conflictSource, variant: .renderedImage)
        let otherCardLegacy = SourceIdentity.legacyKey(url: otherCardSource, variant: .renderedImage)
        let successNew = SourceIdentity.key(url: successSource, variant: .renderedImage, sourceRoot: sourceRoot, volumeUUID: volumeUUID)
        let conflictNew = SourceIdentity.key(url: conflictSource, variant: .renderedImage, sourceRoot: sourceRoot, volumeUUID: volumeUUID)

        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let successDestination = root.appendingPathComponent("success/IMG_SUCCESS.JPG")
        let conflictLegacyDestination = root.appendingPathComponent("conflict-legacy/IMG_CONFLICT.JPG")
        let conflictNewDestination = root.appendingPathComponent("conflict-new/IMG_CONFLICT.JPG")
        let otherDestination = root.appendingPathComponent("other/IMG_OTHER_CARD.JPG")
        try write(Data("success".utf8), to: successDestination)
        try write(Data("conflict-legacy".utf8), to: conflictLegacyDestination)
        try write(Data("conflict-new".utf8), to: conflictNewDestination)
        try write(Data("other-card".utf8), to: otherDestination)
        try record(store, sourceKey: successLegacy, destination: successDestination, data: Data("success".utf8))
        try record(store, sourceKey: conflictLegacy, destination: conflictLegacyDestination, data: Data("conflict-legacy".utf8))
        try record(store, sourceKey: conflictNew, destination: conflictNewDestination, data: Data("conflict-new".utf8))
        try record(store, sourceKey: otherCardLegacy, destination: otherDestination, data: Data("other-card".utf8))

        try FileManager.default.createDirectory(at: successSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("success".utf8).write(to: successSource)
        let successGroup = migrationGroup(url: successSource)
        let conflictGroup = migrationGroup(url: conflictSource)
        let result = try store.migrateSourceIdentities(
            groups: [successGroup, conflictGroup],
            sourceRoot: sourceRoot,
            volumeUUID: volumeUUID
        )
        #expect(result.migratedCount == 1, "source identity migration must migrate only the non-conflicting scanned row")
        #expect(result.conflictCount == 1, "source identity migration must report a target-key conflict")
        guard let backupURL = result.backupURL else {
            throw NSError(domain: "PhotokichinTests", code: 62, userInfo: [NSLocalizedDescriptionKey: "source identity migration did not return a backup URL"])
        }
        #expect(FileManager.default.fileExists(atPath: backupURL.path), "source identity migration must create a pre-migration backup")

        #expect(store.isImported(sourceKey: successNew, variant: .renderedImage), "the scanned legacy row must be readable by its new source identity")
        #expect(!store.isImported(sourceKey: successLegacy, variant: .renderedImage), "the migrated row must no longer be readable by its legacy source identity")
        #expect(store.isImported(sourceKey: conflictLegacy, variant: .renderedImage), "a conflicting legacy row must remain unchanged")
        #expect(store.isImported(sourceKey: otherCardLegacy, variant: .renderedImage), "a legacy row absent from the current scan must remain unchanged")
        #expect(!store.isImported(sourceKey: SourceIdentity.key(url: otherCardSource, variant: .renderedImage, sourceRoot: sourceRoot, volumeUUID: volumeUUID), variant: .renderedImage), "migration must not guess another card's row from its filename")

        // Open the returned backup through CatalogStore's public API after
        // copying it into the normal catalog location. It must still contain
        // the legacy key, proving the backup preceded the migration.
        let backupRoot = root.appendingPathComponent("backup-copy")
        let backupCatalogDirectory = backupRoot.appendingPathComponent(".photokichin", isDirectory: true)
        try FileManager.default.createDirectory(at: backupCatalogDirectory, withIntermediateDirectories: true)
        let backupCatalog = backupCatalogDirectory.appendingPathComponent("catalog.sqlite")
        try FileManager.default.copyItem(at: backupURL, to: backupCatalog)
        let backupStore = try InfrastructureTestSupport.catalogStore(libraryRoot: backupRoot)
        #expect(backupStore.importedDestination(sourceKey: successLegacy, variant: .renderedImage) != nil, "the pre-migration backup must contain the legacy row")
        #expect(!backupStore.isImported(sourceKey: successLegacy, variant: .renderedImage), "a database-only copy has no verified photo")
        #expect(!backupStore.isImported(sourceKey: successNew, variant: .renderedImage), "the pre-migration backup must not contain the new source identity")
    }

    @Test("Backup failures preserve the source catalog")
    func backupFailureBoundary() throws {
        let root = temporaryRoot(named: "catalog-backup-failure-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let missingParent = root.appendingPathComponent("does-not-exist/subdirectory/catalog.sqlite")
        do {
            try store.backup(to: missingParent)
            Issue.record("backup must fail when its destination parent does not exist")
        } catch {
            // Expected deterministic failure.
        }
        #expect(!FileManager.default.fileExists(atPath: missingParent.path), "a failed backup must not leave a catalog file")
        #expect(store.integrityReport() == "ok", "a failed backup must not damage the source catalog")
    }

    @Test("Filename identity drives candidate matching and verified camera reuse")
    func filenameIdentityBoundary() throws {
        let root = temporaryRoot(named: "catalog-filename-boundaries")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let imported = root.appendingPathComponent("imported/IMG_0001.JPG")
        let library = root.appendingPathComponent("library/IMG_0001.JPG")
        let contents = Data("same-camera-content".utf8)
        try write(contents, to: imported)
        try write(contents, to: library)

        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)
        let digest = try boundaryHash(imported)
        try store.recordImport(
            sourceKey: "camera:test:IMG_0001:JPG",
            variant: .renderedImage,
            destinationURL: imported,
            sha256: digest,
            sourceFilename: "IMG_0001.JPG"
        )
        try store.recordLibraryAsset(
            url: library,
            variant: .renderedImage,
            sha256: digest,
            fileSize: Int64(contents.count)
        )

        let candidates = store.matchCandidates(
            sourceFilenameKey: "img_0001.jpg",
            fileSize: Int64(contents.count),
            variant: .renderedImage
        )
        #expect(candidates.count == 2, "metadata-only candidate lookup must include imported and library records")
        #expect(candidates.allSatisfy { $0.filenameKey == "img_0001.jpg" }, "candidate lookup must retain normalized filename keys")
        #expect(
            store.matchCandidates(sourceFilenameKey: "other.jpg", fileSize: Int64(contents.count), variant: .renderedImage).isEmpty,
            "candidate lookup must use the normalized filename key as well as size and variant"
        )
        #expect(
            store.existingContentDestination(sha256: digest, variant: .renderedImage, fileSize: Int64(contents.count)) != nil,
            "a verified camera hash must find an existing library destination"
        )
        #expect(
            store.existingContentDestination(sha256: digest, variant: .raw, fileSize: Int64(contents.count)) == nil,
            "a matching hash with another variant must not be reused"
        )

        let partial = root.appendingPathComponent("camera/.photokichin-partial-test")
        let cameraDestination = root.appendingPathComponent("camera/IMG_0001.JPG")
        try FileManager.default.createDirectory(at: cameraDestination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: partial)
        let installed = try FileTransferService().installCameraDownloadedFile(
            partialURL: partial,
            destinationURL: cameraDestination,
            variant: .renderedImage,
            sourceKey: "camera:test:IMG_0001:JPG",
            sourceFilename: "IMG_0001.JPG",
            catalog: store,
            expectedFileSize: Int64(contents.count),
            cancellation: nil
        )
        #expect(!installed, "camera import must reuse the verified existing file")
        #expect(!FileManager.default.fileExists(atPath: cameraDestination.path), "camera reuse must not create a duplicate destination file")
    }

    @Test("Library inspection uses the shared classifier for all contributed still-image formats")
    func inspectionRecognizesProductionStillFormats() throws {
        let root = temporaryRoot(named: "catalog-production-formats")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try InfrastructureTestSupport.catalogStore(libraryRoot: root)

        let baselineFiles: [(String, AssetVariant)] = [
            ("baseline/IMG_BASE.JPG", .renderedImage),
            ("baseline/IMG_BASE.CR3", .raw),
            ("baseline/IMG_PAIR.JPG", .renderedImage),
            ("baseline/IMG_PAIR.CR3", .raw)
        ]
        for (relativePath, variant) in baselineFiles {
            let url = root.appendingPathComponent(relativePath)
            try write(Data("registered \(relativePath)".utf8), to: url)
            try store.recordLibraryAsset(
                url: url,
                variant: variant,
                sha256: boundaryHash(url),
                fileSize: Int64(try Data(contentsOf: url).count)
            )
        }

        let contributedExtensions = ["HIF", "HEIF", "HEIC", "CR2", "ARW", "NEF", "RAF", "RW2", "ORF", "PEF", "DNG"]
        for (index, extensionName) in contributedExtensions.enumerated() {
            try write(
                Data("unregistered \(extensionName)".utf8),
                to: root.appendingPathComponent("unregistered/IMG_\(index).\(extensionName)")
            )
        }

        // Movies, excluded RAW movie, excluded Sigma X3F, and unknown files
        // must not enter the still-image library inspection count.
        for filename in ["CLIP.MOV", "CLIP.MP4", "CLIP.NEV", "PHOTO.X3F", "README.TXT"] {
            try write(Data("ignored \(filename)".utf8), to: root.appendingPathComponent("ignored/\(filename)"))
        }

        let inspection = try store.inspectLibrary()
        #expect(inspection.summary.registeredAssetCount == baselineFiles.count)
        #expect(inspection.summary.unregisteredPhotoCount == contributedExtensions.count)
    }

    private func record(_ store: CatalogStore, sourceKey: String, destination: URL, data: Data) throws {
        try write(data, to: destination)
        try store.recordImport(
            sourceKey: sourceKey,
            variant: .renderedImage,
            destinationURL: destination,
            sha256: boundaryHash(destination),
            sourceFilename: destination.lastPathComponent
        )
    }

    private func migrationGroup(url: URL) -> PhotoGroup {
        PhotoGroup(
            id: url.deletingPathExtension().path,
            basename: url.deletingPathExtension().lastPathComponent,
            directory: url.deletingLastPathComponent(),
            renderedImageURL: url,
            rawURL: nil,
            movieURL: nil,
            captureDate: nil,
            metadata: .empty,
            importedRenderedImage: false,
            importedRAW: false,
            isMetadataLoaded: false
        )
    }

    private func temporaryRoot(named name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Photokichin-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func boundaryHash(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
}
