import Foundation
import Harbor

/// Exclusively for the process recovery test. Never accepts an existing user cache.
@main
struct Probe {
    enum Failure: Error { case badArguments, unexpectedState }

    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 3, let stage = CacheWriteStage(rawValue: args[1]),
              UUID(uuidString: args[2]) != nil,
              let base = ProcessInfo.processInfo.environment["HARBOR_PROBE_TMP"],
              base.hasPrefix("/") else { throw Failure.badArguments }
        let directory = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("HarborProbe-\(args[2])")
        let config = directory.appendingPathComponent("probe.txt")
        switch args[0] {
        case "seed":
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data(stage.rawValue.utf8).write(to: config, options: .withoutOverwriting)
            let cache = try DiskCache(directory: directory, capacity: 256)
            try await cache.put(Data([1]), forKey: "asset")
            try await cache.close()
            print(directory.path)
        case "interrupt":
            guard try Data(contentsOf: config) == Data(stage.rawValue.utf8) else { throw Failure.badArguments }
            let cache = try DiskCache(directory: directory, capacity: 256, fault: { point in
                if point == stage { _exit(86) }
            })
            if stage == .indexRemoved { try await cache.remove("asset") }
            else { try await cache.put(Data([2, 3]), forKey: "asset") }
            throw Failure.unexpectedState
        case "recover":
            guard try Data(contentsOf: config) == Data(stage.rawValue.utf8) else { throw Failure.badArguments }
            let cache = try DiskCache(directory: directory, capacity: 256)
            let expected: Data?
            switch stage {
            case .contentWritten: expected = Data([1])
            case .indexCommitted: expected = Data([2, 3])
            case .indexRemoved: expected = nil
            }
            let result = try await cache.get("asset")
            let used = try await cache.usage()
            let stats = await cache.statistics
            guard expected == result, used == Int64(expected?.count ?? 0),
                  stats.recoveredFiles == 1, stats.recoveredEntries == 0 else { throw Failure.unexpectedState }
            try await cache.close()
            print("\(stage.rawValue): PASS")
        default: throw Failure.badArguments
        }
    }
}
