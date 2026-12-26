import Foundation

/// Owns one dedicated directory. No operation suspends between an index change and accounting.
public actor DiskCache {
    private let files: ContentFiles
    private var lease: DirectoryLease?
    private var index: Index?
    private let budget: Int64
    private let now: () -> Date
    private let fault: ((CacheWriteStage) throws -> Void)?
    private var total: Int64
    // SQLite uses binary UTF-8 equality. Swift String would coalesce canonically equivalent keys.
    private var touches: [Data: (String, Double)] = [:]
    public private(set) var statistics: CacheStatistics

    public init(directory: URL, capacity: Int64, now: @escaping () -> Date = Date.init,
                fault: ((CacheWriteStage) throws -> Void)? = nil) throws {
        guard capacity > 0, directory.isFileURL else { throw CacheError.invalidConfiguration }
        let fm = FileManager.default
        let root = directory.standardizedFileURL
        try ContentFiles.check(root, directory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let lease = try DirectoryLease(root)
        let content = root.appendingPathComponent("content", isDirectory: true)
        try ContentFiles.check(content, directory: true)
        try fm.createDirectory(at: content, withIntermediateDirectories: true)
        for name in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm", "index.sqlite-journal"] {
            try ContentFiles.check(root.appendingPathComponent(name), directory: false)
        }
        let index = try Index(url: root.appendingPathComponent("index.sqlite"))
        let files = ContentFiles(directory: content)
        let recovered = try files.reconcile(index)
        self.files = files
        self.lease = lease
        self.index = index
        self.budget = capacity
        self.now = now
        self.fault = fault
        self.total = recovered.0
        self.statistics = recovered.1
    }

    private func db() throws -> Index {
        guard let index else { throw CacheError.closed }
        return index
    }

    private func validate(_ key: String) throws {
        guard !key.isEmpty, key.utf8.count <= 1024, !key.utf8.contains(0) else { throw CacheError.invalidKey }
    }

    private func timestamp() throws -> Double {
        let time = now().timeIntervalSince1970
        guard time.isFinite else { throw CacheError.invalidConfiguration }
        return time
    }

    public func put(_ data: Data, forKey key: String, ttl: TimeInterval? = nil) throws {
        try validate(key)
        let bytes = Int64(data.count)
        guard bytes <= budget else { throw CacheError.oversizedEntry }
        let index = try db()
        let old = try index.find(key)
        let time = try timestamp()
        let expiry = ttl.map { time + $0 }
        if let expiry, !expiry.isFinite || expiry <= time { throw CacheError.invalidConfiguration }
        let (updated, overflow) = (total - (old?.bytes ?? 0)).addingReportingOverflow(bytes)
        guard !overflow else { throw CacheError.oversizedEntry }
        let file = try files.write(data)
        try fault?(.contentWritten)
        try index.upsert(Entry(key: key, file: file, bytes: bytes, expires: expiry, accessed: time))
        total = updated
        touches[Data(key.utf8)] = nil
        statistics.bytesWritten += bytes
        try fault?(.indexCommitted)
        if let old {
            do { try files.unlink(old.file) }
            catch { statistics.fileDeletionFailures += 1 }
        }
        if total > budget {
            _ = try trim(to: budget)
        } else if try index.hasExpired(at: time) {
            _ = try trim(to: budget)
        }
    }

    public func get(_ key: String) throws -> Data? {
        try validate(key)
        guard let entry = try db().find(key) else {
            statistics.misses += 1
            return nil
        }
        let time = try timestamp()
        guard entry.expires.map({ $0 > time }) ?? true, let data = try files.read(entry) else {
            _ = try discard([entry], evicted: false)
            statistics.misses += 1
            return nil
        }
        touches[Data(key.utf8)] = (key, time)
        if touches.count >= 64 { try flushAccessTimes() }
        statistics.hits += 1
        statistics.bytesRead += Int64(data.count)
        return data
    }

    public func remove(_ key: String) throws {
        try validate(key)
        guard let item = try db().find(key) else { return }
        _ = try discard([item], evicted: false, reportFirstFailure: true)
    }

    public func flushAccessTimes() throws {
        try db().touch(Array(touches.values))
        touches.removeAll(keepingCapacity: true)
    }

    /// Binary key order. Does not count as a cache hit or advance LRU.
    public func items(after key: String? = nil, limit: Int = 64) throws -> [CacheItem] {
        if let key { try validate(key) }
        guard (1...256).contains(limit) else { throw CacheError.invalidConfiguration }
        let time = try timestamp()
        return try db().page(after: key, limit: limit).map { item in
            let accessed = touches[Data(item.key.utf8)]?.1 ?? item.accessed
            return CacheItem(key: item.key, bytes: item.bytes, expires: item.expires.map(Date.init(timeIntervalSince1970:)),
                             lastAccess: Date(timeIntervalSince1970: accessed),
                             isExpired: item.expires.map { $0 <= time } ?? false)
        }
    }

    public func usage() throws -> Int64 {
        _ = try db()
        return total
    }

    /// Diagnostics for the query regression tests. Counts rows materialized as Swift entries.
    func indexWork() throws -> (rows: Int, page: Int) {
        let index = try db()
        return (index.rowReads, index.largestPage)
    }

    public func close() throws {
        guard index != nil else { return }
        try flushAccessTimes()
        index = nil
        lease = nil
    }
}

extension DiskCache {
    /// Apply expired rows first. Within a group a key is the stable tiebreaker.
    private func select(to target: Int64, at time: Double, limit: Int,
                        emit: (Entry, String) -> Void) throws {
        guard target >= 0, limit > 0 else { throw CacheError.invalidConfiguration }
        let index = try db()
        var remaining = total
        var slots = limit
        for expired in [true, false] {
            if !expired {
                guard remaining > target else { return }
                try flushAccessTimes()
            }
            var cursor: Entry?
            while slots > 0 {
                let count = min(slots, 64)
                let page = try index.candidates(expired: expired, at: time, after: cursor, limit: count)
                for item in page {
                    if !expired && remaining <= target { return }
                    remaining -= item.bytes
                    slots -= 1
                    emit(item, expired ? "expired" : "capacity")
                }
                if page.count < count { break }
                cursor = page.last
            }
            if slots == 0 { return }
        }
    }

    /// Returns the complete plan. Use the limit overload to bound the preview's memory.
    public func previewTrim(to target: Int64) throws -> [EvictionCandidate] {
        try previewTrim(to: target, limit: .max)
    }

    public func previewTrim(to target: Int64, limit: Int) throws -> [EvictionCandidate] {
        var result: [EvictionCandidate] = []
        try select(to: target, at: timestamp(), limit: limit) { item, reason in
            result.append(EvictionCandidate(key: item.key, bytes: item.bytes, reason: reason))
        }
        return result
    }

    private func discard(_ entries: [Entry], evicted: Bool, reportFirstFailure: Bool = false) throws -> [String] {
        guard !entries.isEmpty else { return [] }
        try db().remove(entries)
        for entry in entries {
            total -= entry.bytes
            touches[Data(entry.key.utf8)] = nil
        }
        if evicted { statistics.evictions += entries.count }
        statistics.committedDeletionBatches += 1
        try fault?(.indexRemoved)
        var failures: [String] = []
        for entry in entries {
            do { try files.unlink(entry.file) }
            catch {
                statistics.fileDeletionFailures += 1
                if reportFirstFailure { throw error }
                failures.append(entry.file)
            }
        }
        return failures
    }

    /// Commit at most one batch. Call again if hasMore is true. Each call reevaluates the current LRU.
    public func trimStep(to target: Int64, limit: Int = 64) throws -> TrimResult {
        guard (1...256).contains(limit) else { throw CacheError.invalidConfiguration }
        return try step(to: target, limit: limit, at: timestamp())
    }

    private func step(to target: Int64, limit: Int, at time: Double) throws -> TrimResult {
        let index = try db()
        var selected: [Entry] = []
        try select(to: target, at: time, limit: limit) { entry, _ in selected.append(entry) }
        let before = total
        let failures = try discard(selected, evicted: true)
        let more = try total > target || index.hasExpired(at: time)
        if more && selected.isEmpty { throw CacheError.invalidIndex }
        return TrimResult(removedEntries: selected.count, removedLogicalBytes: before - total,
                          fileDeletionFailures: failures, hasMore: more)
    }

    /// Multiple small transactions at a single expiry cutoff. A later failure preserves earlier commits.
    public func trim(to target: Int64) throws -> TrimResult {
        let time = try timestamp()
        let before = total
        var failures: [String] = []
        var removed = 0
        while true {
            let result = try step(to: target, limit: 64, at: time)
            failures.append(contentsOf: result.fileDeletionFailures)
            removed += result.removedEntries
            if !result.hasMore { break }
        }
        return TrimResult(removedEntries: removed, removedLogicalBytes: before - total,
                          fileDeletionFailures: failures, hasMore: false)
    }
}
