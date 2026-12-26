import XCTest
@testable import Harbor

final class RecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var content: URL { root.appendingPathComponent("content") }
    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    func testRecoveryPreservesDirectoriesAndSymlinksWithOwnedLookingNames() async throws {
        let initial = try DiskCache(directory: root, capacity: 32)
        try await initial.close()
        let directory = content.appendingPathComponent("\(UUID()).blob")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let nested = directory.appendingPathComponent("\(UUID()).tmp")
        try Data([1]).write(to: nested)
        let link = content.appendingPathComponent("\(UUID()).tmp")
        try fm.createSymbolicLink(at: link, withDestinationURL: nested)
        let orphan = content.appendingPathComponent("\(UUID()).blob")
        try Data([3]).write(to: orphan)
        let reopened = try DiskCache(directory: root, capacity: 32)
        XCTAssertEqual(try Data(contentsOf: nested), Data([1]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), nested.path)
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
        let stats = await reopened.statistics
        XCTAssertEqual(stats.recoveredFiles, 1)
        try await reopened.close()
    }

    func testDeletionFailureLeavesAnUnmanagedDirectoryAndNoPhantomBytes() async throws {
        let cache = try DiskCache(directory: root, capacity: 32)
        try await cache.put(Data([1]), forKey: "a")
        let item = try XCTUnwrap(fm.contentsOfDirectory(at: content, includingPropertiesForKeys: nil).first)
        try fm.removeItem(at: item)
        try fm.createDirectory(at: item, withIntermediateDirectories: false)
        let nested = item.appendingPathComponent("keep")
        try Data([9]).write(to: nested)
        let result = try await cache.trim(to: 0)
        XCTAssertEqual(result.fileDeletionFailures, [item.lastPathComponent])
        let size = try await cache.usage()
        XCTAssertEqual(size, 0)
        XCTAssertEqual(try Data(contentsOf: nested), Data([9]))
        try await cache.close()
    }

    func testThrowAfterDeletionUpdatesAccountingAndRecovery() async throws {
        enum Stop: Error { case now }
        let cache = try DiskCache(directory: root, capacity: 32, fault: {
            if $0 == .indexRemoved { throw Stop.now }
        })
        try await cache.put(Data([2]), forKey: "key")
        do { try await cache.remove("key"); XCTFail("fault") } catch Stop.now {}
        let bytes = try await cache.usage()
        XCTAssertEqual(bytes, 0)
        try await cache.close()
        let fresh = try DiskCache(directory: root, capacity: 32)
        let result = try await fresh.get("key")
        let stats = await fresh.statistics
        XCTAssertNil(result)
        XCTAssertEqual(stats.recoveredFiles, 1)
        try await fresh.close()
    }

    func testMalformedIndexIsRejectedBeforePathUse() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let keep = root.appendingPathComponent("keep")
        try Data([8]).write(to: keep)
        do {
            let index = try Index(url: root.appendingPathComponent("index.sqlite"))
            try index.execute("INSERT INTO entries VALUES ('x','../keep',1,NULL,0)")
        }
        XCTAssertThrowsError(try DiskCache(directory: root, capacity: 32)) { error in
            guard case CacheError.invalidIndex = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data([8]))
    }

    func testRootSymlinkAndDanglingSidecarAreRefused() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try DiskCache(directory: alias, capacity: 32))
        try fm.createSymbolicLink(at: root.appendingPathComponent("index.sqlite-wal"),
                                  withDestinationURL: root.appendingPathComponent("missing"))
        XCTAssertThrowsError(try DiskCache(directory: root, capacity: 32))
    }
}

extension RecoveryTests {
    func testReplacingBlobWithLinkDoesNotReadOrDeleteTheTarget() async throws {
        let cache = try DiskCache(directory: root, capacity: 32)
        try await cache.put(Data([1]), forKey: "a")
        let item = try XCTUnwrap(fm.contentsOfDirectory(at: content, includingPropertiesForKeys: nil).first)
        let outside = root.appendingPathComponent("private-data")
        try Data([5]).write(to: outside)
        try fm.removeItem(at: item)
        try fm.createSymbolicLink(at: item, withDestinationURL: outside)
        let value = try await cache.get("a")
        XCTAssertNil(value)
        let stats = await cache.statistics
        XCTAssertEqual(stats.fileDeletionFailures, 1)
        XCTAssertEqual(stats.misses, 1)
        XCTAssertEqual(try Data(contentsOf: outside), Data([5]))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: item.path), outside.path)
        try await cache.close()
    }
}
