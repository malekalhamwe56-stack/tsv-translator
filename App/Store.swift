import Foundation
import SQLite3

/// Translation memory kept on the phone.
final class Store {
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init() {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        sqlite3_open(folder.appendingPathComponent("memory.sqlite").path, &db)
        sqlite3_busy_timeout(db, 5000)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v TEXT NOT NULL)", nil, nil, nil)
    }

    /// Each pair is [key, value]; a null value deletes the key.
    func put(_ pairs: [[Any]]) {
        var insert: OpaquePointer?
        var remove: OpaquePointer?
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO kv(k,v) VALUES(?,?)", -1, &insert, nil)
        sqlite3_prepare_v2(db, "DELETE FROM kv WHERE k=?", -1, &remove, nil)
        for pair in pairs where pair.count == 2 {
            guard let key = pair[0] as? String else { continue }
            if let value = pair[1] as? String {
                sqlite3_bind_text(insert, 1, key, -1, transient)
                sqlite3_bind_text(insert, 2, value, -1, transient)
                sqlite3_step(insert)
                sqlite3_reset(insert)
            } else {
                sqlite3_bind_text(remove, 1, key, -1, transient)
                sqlite3_step(remove)
                sqlite3_reset(remove)
            }
        }
        sqlite3_finalize(insert)
        sqlite3_finalize(remove)
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Every value whose key starts with prefix, keyed without it.
    func map(prefix: String) -> [String: String] {
        var out: [String: String] = [:]
        for row in rows(prefix: prefix) { out[row[0]] = row[1] }
        return out
    }

    /// JSON array of [key without prefix, value].
    func all(prefix: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: rows(prefix: prefix))
        return String(decoding: data, as: UTF8.self)
    }

    private func rows(prefix: String) -> [[String]] {
        var query: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT k,v FROM kv WHERE k>=? AND k<?", -1, &query, nil)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, prefix, -1, transient)
        sqlite3_bind_text(query, 2, prefix + "\u{10FFFF}", -1, transient)
        let skip = prefix.unicodeScalars.count
        var rows: [[String]] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let k = sqlite3_column_text(query, 0), let v = sqlite3_column_text(query, 1) else { continue }
            let key = String(String.UnicodeScalarView(String(cString: k).unicodeScalars.dropFirst(skip)))
            rows.append([key, String(cString: v)])
        }
        return rows
    }
}
