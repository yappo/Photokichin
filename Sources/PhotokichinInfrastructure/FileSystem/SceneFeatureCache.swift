import Foundation
import SQLite3
import Vision

/// One connection per analysis. A missing, busy, or corrupt cache never
/// prevents selection. The key hashes the exact orientation-corrected preview.
final class SceneFeatureCache {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init?(url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard let handle else { return nil }
        guard status == SQLITE_OK,
              sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS vision_revision2 (digest BLOB PRIMARY KEY, feature BLOB NOT NULL) WITHOUT ROWID", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        db = handle
    }

    deinit { sqlite3_close(db) }

    func read(_ key: Data) -> FeaturePrintObservation? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT feature FROM vision_revision2 WHERE digest=?", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        bind(key, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        return try? PropertyListDecoder().decode(FeaturePrintObservation.self, from: data)
    }

    func store(_ feature: FeaturePrintObservation, key: Data) {
        guard let data = try? PropertyListEncoder().encode(feature) else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO vision_revision2 VALUES (?, ?)", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        bind(key, to: statement, at: 1)
        bind(data, to: statement, at: 2)
        sqlite3_step(statement)
    }

    private func bind(_ data: Data, to statement: OpaquePointer?, at index: Int32) {
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), transient)
        }
    }
}
