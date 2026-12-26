import XCTest
@testable import Harbor

private final class TestClock {
    var time: TimeInterval = 100
    func now() -> Date { Date(timeIntervalSince1970: time) }
}

final class MaintenanceTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default
    private var content: URL { root.appendingPathComponent("content") }
    private let clock = TestClock()

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func testBoundedPutAndUsageDoNotMaterializeTheTable() async throws {
        let cache = try DiskCache(directory: root, capacity: 4096, now: clock.now)
        for i in 0..<350 { try await cache.put(Data([1]), forKey: "key-\(i)") }
        let before = try await cache.indexWork()
        try await cache.put(Data([2, 3]), forKey: "key-0")
        try await cache.put(Data([1]), forKey: "new")
        let size = try await cache.usage()
        let work = try await cache.indexWork()
        XCTAssertEqual(size, 352)
        XCTAssertEqual(work.rows - before.rows, 1)
        XCTAssertLessThanOrEqual(work.page, 1)
        print("Harbor replacement + insertion + usage, materialized rows = \(work.rows - before.rows)")
        try await cache.close()
        let reopened = try DiskCache(directory: root, capacity: 4096)
        let restored = try await reopened.usage()
        let recovery = try await reopened.indexWork()
        XCTAssertEqual(restored, size)
        XCTAssertEqual(recovery.rows, 351)
        XCTAssertEqual(recovery.page, 128)
        try await reopened.close()
    }

    func testExpiryPagesPrecedeCapacityWithEqualTimes() async throws {
        let cache = try DiskCache(directory: root, capacity: 1000, now: clock.now)
        for i in (0..<270).reversed() {
            try await cache.put(Data([3]), forKey: String(format: "%03d", i), ttl: i >= 130 ? 1 : nil)
        }
        clock.time += 1
        let plan = try await cache.previewTrim(to: 5)
        let limited = try await cache.previewTrim(to: 5, limit: 12)
        XCTAssertEqual(plan.count, 265)
        XCTAssertEqual(limited.map(\.key), plan.prefix(12).map(\.key))
        XCTAssertEqual(plan.map(\.key), (Array(130..<270) + Array(0..<125)).map { String(format: "%03d", $0) })
        XCTAssertEqual(plan.filter { $0.reason == "expired" }.count, 140)
        let first = try await cache.trimStep(to: 5, limit: 17)
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.removedEntries, 17)
        let rest = try await cache.trim(to: 5)
        XCTAssertEqual(rest.removedEntries, 248)
        XCTAssertFalse(rest.hasMore)
        let stats = await cache.statistics
        XCTAssertEqual(stats.committedDeletionBatches, 5)
        let left = try await cache.items()
        XCTAssertEqual(left.map(\.key), ["125", "126", "127", "128", "129"])
        let size = try await cache.usage()
        XCTAssertEqual(size, 5)
        try await cache.close()
    }

    func testQueryPlansUseBothIndexesWithoutTemporarySort() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let index = try Index(url: root.appendingPathComponent("index.sqlite"))
        for (sql, name) in [(Index.expiredSQL, "entries_expiry"), (Index.oldestSQL, "entries_lru")] {
            let plan = try index.queryPlan(for: sql).joined(separator: "\n")
            print("Harbor query plan \(plan)")
            XCTAssertTrue(plan.contains(name), plan)
            XCTAssertFalse(plan.contains("TEMP B-TREE"), plan)
        }
    }

    func testFailedBatchRollsBackAllDeletes() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let index = try Index(url: root.appendingPathComponent("index.sqlite"))
        let rows = ["a", "b"].map {
            Entry(key: $0, file: "\(UUID()).blob", bytes: 1, expires: nil, accessed: 0)
        }
        for row in rows { try index.upsert(row) }
        try index.execute("""
            CREATE TRIGGER fail_delete BEFORE DELETE ON entries WHEN OLD.key='b'
            BEGIN SELECT RAISE(ABORT, 'injected'); END
            """)
        XCTAssertThrowsError(try index.remove(rows))
        XCTAssertEqual(try index.page(after: nil, limit: 2).map(\.key), ["a", "b"])
        try index.execute("DROP TRIGGER fail_delete")
        try index.remove(rows)
        XCTAssertTrue(try index.page(after: nil, limit: 2).isEmpty)
    }

    func testAccessTimesRemainIndependentForCanonicallyEquivalentKeys() async throws {
        let cache = try DiskCache(directory: root, capacity: 10, now: clock.now)
        let a = "\u{e9}", b = "e\u{301}"
        try await cache.put(Data([1]), forKey: a)
        try await cache.put(Data([2]), forKey: b)
        clock.time += 1
        _ = try await cache.get(a)
        clock.time += 1
        _ = try await cache.get(b)
        let candidates = try await cache.previewTrim(to: 1)
        XCTAssertEqual(candidates.first.map { Data($0.key.utf8) }, Data(a.utf8))
        try await cache.close()
    }

    func testExpiryOnPutUnderBudgetAndInvalidTTL() async throws {
        let cache = try DiskCache(directory: root, capacity: 50, now: clock.now)
        try await cache.put(Data(), forKey: "a", ttl: 2)
        clock.time += 2
        try await cache.put(Data([2]), forKey: "b")
        let rows = try await cache.items()
        XCTAssertEqual(rows.map(\.key), ["b"])
        for ttl: Double in [.infinity, .nan, -1, 0] {
            do {
                try await cache.put(Data([5]), forKey: "b", ttl: ttl)
                XCTFail("invalid TTL")
            } catch CacheError.invalidConfiguration {}
        }
        let saved = try await cache.get("b")
        XCTAssertEqual(saved, Data([2]))
        try await cache.close()
    }
}

extension MaintenanceTests {
    func testOpeningWithSmallerCapacityAndTrimmingInSteps() async throws {
        let original = try DiskCache(directory: root, capacity: 20, now: clock.now)
        try await original.put(Data(repeating: 1, count: 8), forKey: "first")
        clock.time += 1
        try await original.put(Data(repeating: 2, count: 4), forKey: "second")
        clock.time += 1
        try await original.put(Data(repeating: 3, count: 5), forKey: "third")
        try await original.close()
        let reopened = try DiskCache(directory: root, capacity: 5, now: clock.now)
        let before = try await reopened.usage()
        XCTAssertEqual(before, 17)
        let one = try await reopened.trimStep(to: 5, limit: 1)
        XCTAssertEqual(one.removedLogicalBytes, 8)
        XCTAssertTrue(one.hasMore)
        _ = try await reopened.get("second")
        let final = try await reopened.trimStep(to: 5, limit: 1)
        XCTAssertFalse(final.hasMore)
        let after = try await reopened.usage()
        XCTAssertLessThanOrEqual(after, 5)
        try await reopened.close()
    }
}
