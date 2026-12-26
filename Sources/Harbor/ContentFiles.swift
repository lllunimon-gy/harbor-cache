import Foundation
import HarborObjC

final class DirectoryLease {
    private let fd: Int32
    init(_ root: URL) throws {
        fd = root.appendingPathComponent(".harbor.lock").path.withCString { HBLockDirectory($0) }
        if fd < 0 { throw CacheError.directoryInUse }
    }
    deinit { HBUnlockDirectory(fd) }
}

struct ContentFiles {
    let directory: URL

    static func isBlob(_ name: String) -> Bool {
        name.utf8.count == 41 && name.hasSuffix(".blob") && UUID(uuidString: String(name.dropLast(5))) != nil
    }

    private static func isTemp(_ name: String) -> Bool {
        name.utf8.count == 40 && name.hasSuffix(".tmp") && UUID(uuidString: String(name.dropLast(4))) != nil
    }

    static func check(_ url: URL, directory: Bool) throws {
        let kind = url.path.withCString { HBInspectPath($0, nil) }
        guard kind == 0 || kind == (directory ? 2 : 1) else { throw CacheError.unsafeDirectory }
    }

    func write(_ data: Data) throws -> String {
        let name = UUID().uuidString
        let temporary = directory.appendingPathComponent(name + ".tmp")
        let destination = directory.appendingPathComponent(name + ".blob")
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination.lastPathComponent
    }

    func read(_ entry: Entry) throws -> Data? {
        let path = directory.appendingPathComponent(entry.file).path
        let descriptor = path.withCString { HBOpenContent($0, entry.bytes) }
        if [-ENOENT, -ELOOP, -EINVAL, -EISDIR].contains(descriptor) { return nil }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(-descriptor)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.readToEnd() ?? Data()
        return Int64(data.count) == entry.bytes ? data : nil
    }

    func unlink(_ name: String) throws {
        guard Self.isBlob(name) || Self.isTemp(name) else { throw CacheError.invalidIndex }
        let code = directory.appendingPathComponent(name).path.withCString { HBUnlinkRegular($0) }
        guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    }

    /// Validate a page before removing invalid rows. I/O errors abort recovery, never imply absence.
    func reconcile(_ db: Index) throws -> (Int64, CacheStatistics) {
        var stats = CacheStatistics()
        var last: String?
        var total: Int64 = 0
        while true {
            let page = try db.page(after: last, limit: 128)
            guard let tail = page.last else { break }
            var missing: [Entry] = []
            for item in page {
                var length: Int64 = 0
                let kind = directory.appendingPathComponent(item.file).path.withCString { HBInspectPath($0, &length) }
                guard kind >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(-kind)) }
                if kind == 1 && item.bytes == length {
                    let (sum, overflow) = total.addingReportingOverflow(length)
                    guard !overflow else { throw CacheError.invalidIndex }
                    total = sum
                } else {
                    missing.append(item)
                }
            }
            try db.remove(missing)
            stats.recoveredEntries += missing.count
            last = tail.key
            if page.count < 128 { break }
        }
        var failure: Error?
        let listing = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [],
                                                      options: [.skipsSubdirectoryDescendants]) { _, error in
            failure = error
            return false
        }
        guard let listing else { throw CacheError.unsafeDirectory }
        for case let url as URL in listing {
            try autoreleasepool {
                let name = url.lastPathComponent
                if Self.isBlob(name) {
                    if try db.references(name) { return }
                } else if !Self.isTemp(name) {
                    return
                }
                let kind = url.path.withCString { HBInspectPath($0, nil) }
                guard kind >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(-kind)) }
                guard kind == 1 else { return }
                do {
                    try unlink(name)
                    stats.recoveredFiles += 1
                } catch {
                    stats.fileDeletionFailures += 1
                }
            }
        }
        if let failure { throw failure }
        return (total, stats)
    }
}
