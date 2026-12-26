import Foundation
import CSQLite

struct Entry {
    let key: String
    let file: String
    let bytes: Int64
    let expires: Double?
    let accessed: Double
}

final class Index {
    private var db: OpaquePointer?
    private static let columns = "key,file,bytes,expires,accessed"
    static let expiredSQL = """
        SELECT \(columns) FROM entries WHERE expires IS NOT NULL AND expires <= ?
        ORDER BY expires,key LIMIT ?
        """
    static let oldestSQL = """
        SELECT \(columns) FROM entries WHERE expires IS NULL OR expires > ?
        ORDER BY accessed,key LIMIT ?
        """
    private(set) var rowReads = 0
    private(set) var largestPage = 0

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            throw CacheError.database("open failed")
        }
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            try execute("""
                CREATE TABLE IF NOT EXISTS entries (
                    key TEXT PRIMARY KEY, file TEXT NOT NULL UNIQUE,
                    bytes INTEGER NOT NULL CHECK(bytes >= 0), expires REAL, accessed REAL NOT NULL
                )
                """)
            try execute("CREATE INDEX IF NOT EXISTS entries_expiry ON entries(expires,key) WHERE expires IS NOT NULL")
            try execute("CREATE INDEX IF NOT EXISTS entries_lru ON entries(accessed,key)")
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private func check(_ code: Int32, _ expected: Int32 = SQLITE_OK) throws {
        guard code == expected else { throw CacheError.database(String(cString: sqlite3_errmsg(db))) }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw CacheError.database("empty statement") }
        return statement
    }

    private func bind(_ value: String, _ position: Int32, _ statement: OpaquePointer) throws {
        try check(value.withCString {
            sqlite3_bind_text(statement, position, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        })
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) throws -> String {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, column) else { throw CacheError.invalidIndex }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard count <= 1024 else { throw CacheError.invalidIndex }
        guard let value = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8),
              !value.utf8.contains(0) else { throw CacheError.invalidIndex }
        return value
    }

    private func rows(_ sql: String, bindValues: (OpaquePointer) throws -> Void) throws -> [Entry] {
        let s = try prepare(sql)
        defer { sqlite3_finalize(s) }
        try bindValues(s)
        var result: [Entry] = []
        while true {
            let status = sqlite3_step(s)
            if status == SQLITE_DONE { break }
            try check(status, SQLITE_ROW)
            let key = try text(s, 0)
            let file = try text(s, 1)
            let bytes = sqlite3_column_int64(s, 2)
            let expiryType = sqlite3_column_type(s, 3)
            let expires = expiryType == SQLITE_NULL ? nil : sqlite3_column_double(s, 3)
            let accessed = sqlite3_column_double(s, 4)
            guard !key.isEmpty, key.utf8.count <= 1024, ContentFiles.isBlob(file),
                  sqlite3_column_type(s, 2) == SQLITE_INTEGER, bytes >= 0,
                  [SQLITE_NULL, SQLITE_INTEGER, SQLITE_FLOAT].contains(expiryType), expires?.isFinite != false,
                  [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(s, 4)), accessed.isFinite else {
                throw CacheError.invalidIndex
            }
            result.append(Entry(key: key, file: file, bytes: bytes, expires: expires, accessed: accessed))
        }
        rowReads += result.count
        largestPage = max(largestPage, result.count)
        return result
    }

    func page(after key: String?, limit: Int) throws -> [Entry] {
        let predicate = key == nil ? "" : " WHERE key > ?"
        return try rows("SELECT \(Self.columns) FROM entries\(predicate) ORDER BY key LIMIT ?") { s in
            if let key { try bind(key, 1, s) }
            try check(sqlite3_bind_int64(s, key == nil ? 1 : 2, Int64(limit)))
        }
    }

    func find(_ key: String) throws -> Entry? {
        try rows("SELECT \(Self.columns) FROM entries WHERE key=?") { try bind(key, 1, $0) }.first
    }

    func references(_ file: String) throws -> Bool {
        let s = try prepare("SELECT 1 FROM entries WHERE file=?")
        defer { sqlite3_finalize(s) }
        try bind(file, 1, s)
        let code = sqlite3_step(s)
        if code == SQLITE_ROW { return true }
        try check(code, SQLITE_DONE)
        return false
    }

    func hasExpired(at time: Double) throws -> Bool {
        let s = try prepare("SELECT 1 FROM entries WHERE expires IS NOT NULL AND expires <= ? LIMIT 1")
        defer { sqlite3_finalize(s) }
        try check(sqlite3_bind_double(s, 1, time))
        let code = sqlite3_step(s)
        if code == SQLITE_ROW { return true }
        try check(code, SQLITE_DONE)
        return false
    }

    func candidates(expired: Bool, at time: Double, after last: Entry?, limit: Int) throws -> [Entry] {
        let base = expired ? Self.expiredSQL : Self.oldestSQL
        let sql: String
        if last != nil {
            let condition = expired ? "expires IS NOT NULL AND expires <= ?" : "(expires IS NULL OR expires > ?)"
            let order = expired ? "expires,key" : "accessed,key"
            sql = """
                SELECT \(Self.columns) FROM entries WHERE \(condition) AND (\(order)) > (?,?)
                ORDER BY \(order) LIMIT ?
                """
        } else {
            sql = base
        }
        return try rows(sql) { s in
            try check(sqlite3_bind_double(s, 1, time))
            if let last {
                try check(sqlite3_bind_double(s, 2, expired ? last.expires ?? time : last.accessed))
                try bind(last.key, 3, s)
            }
            try check(sqlite3_bind_int64(s, last == nil ? 2 : 4, Int64(limit)))
        }
    }

    func queryPlan(for sql: String) throws -> [String] {
        let s = try prepare("EXPLAIN QUERY PLAN " + sql)
        defer { sqlite3_finalize(s) }
        var details: [String] = []
        while true {
            let status = sqlite3_step(s)
            if status == SQLITE_DONE { return details }
            try check(status, SQLITE_ROW)
            details.append(try text(s, 3))
        }
    }

    func upsert(_ entry: Entry) throws {
        let s = try prepare("""
            INSERT INTO entries (key,file,bytes,expires,accessed) VALUES(?,?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET file=excluded.file,bytes=excluded.bytes,
                expires=excluded.expires,accessed=excluded.accessed
            """)
        defer { sqlite3_finalize(s) }
        try bind(entry.key, 1, s)
        try bind(entry.file, 2, s)
        try check(sqlite3_bind_int64(s, 3, entry.bytes))
        if let expires = entry.expires { try check(sqlite3_bind_double(s, 4, expires)) }
        try check(sqlite3_bind_double(s, 5, entry.accessed))
        try check(sqlite3_step(s), SQLITE_DONE)
    }

    private func batch<T>(_ sql: String, values: [T], bindValues: (OpaquePointer, T) throws -> Void) throws {
        guard !values.isEmpty else { return }
        let s = try prepare(sql)
        defer { sqlite3_finalize(s) }
        try execute("BEGIN IMMEDIATE")
        do {
            for item in values {
                try check(sqlite3_reset(s))
                try bindValues(s, item)
                try check(sqlite3_step(s), SQLITE_DONE)
                guard sqlite3_changes(db) == 1 else { throw CacheError.invalidIndex }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func remove(_ entries: [Entry]) throws {
        try batch("DELETE FROM entries WHERE key=? AND file=?", values: entries) { s, entry in
            try bind(entry.key, 1, s)
            try bind(entry.file, 2, s)
        }
    }

    func touch(_ values: [(String, Double)]) throws {
        try batch("UPDATE entries SET accessed=? WHERE key=?", values: values) { s, item in
            try check(sqlite3_bind_double(s, 1, item.1))
            try bind(item.0, 2, s)
        }
    }
}
