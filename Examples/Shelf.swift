import SwiftUI
import Harbor

struct Pack: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let kb: Int
    let ttl: TimeInterval?
    let marker: UInt8
    var bytes: Data { Data(repeating: marker, count: kb * 1024) }

    static let all = [
        Pack(id: "map", title: "湖畔步道", symbol: "map", kb: 512, ttl: nil, marker: 1),
        Pack(id: "guide", title: "观鸟手册", symbol: "book.closed", kb: 384, ttl: nil, marker: 2),
        Pack(id: "weather", title: "天气简报", symbol: "cloud.sun", kb: 128, ttl: 60, marker: 3),
        Pack(id: "audio", title: "沿途讲解", symbol: "headphones", kb: 768, ttl: nil, marker: 4)
    ]
}

@MainActor
final class Shelf: ObservableObject {
    @Published private(set) var used: Int64 = 0
    @Published private(set) var hits = 0
    @Published private(set) var misses = 0
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var inventory: [String: CacheItem] = [:]
    @Published private(set) var plan: [EvictionCandidate] = []
    @Published var targetKB = 768

    let capacity: Int64 = 1536 * 1024
    @Published private(set) var ready = false
    private var cache: DiskCache?
    private let stage = ProcessInfo.processInfo.environment["HARBOR_SMOKE"]
    private var budget: Int64 { Int64(targetKB) * 1024 }
    private var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(stage == nil ? "HarborShelf" : "HarborSmoke")
    }

    func start() {
        guard cache == nil, !busy else { return }
        busy = true
        let folder = root, capacity = capacity
        Task {
            defer { busy = false }
            do {
                let db = try await Task.detached(priority: .userInitiated) {
                    try DiskCache(directory: folder, capacity: capacity)
                }.value
                cache = db
                if let stage { try await smoke(stage, db) }
                else { try await refresh(db) }
                ready = true
            } catch {
                try? await cache?.close()
                cache = nil
                message = "资源架暂时不可用。\(error.localizedDescription)"
            }
        }
    }

    private func refresh(_ db: DiskCache) async throws {
        let rows = try await db.items()
        var items: [String: CacheItem] = [:]
        for item in rows { items[item.key] = item }
        inventory = items
        used = try await db.usage()
        let stats = await db.statistics
        hits = stats.hits
        misses = stats.misses
        plan = try await db.previewTrim(to: budget, limit: 16)
    }

    private func run(_ action: @escaping (DiskCache) async throws -> String?) {
        guard let cache, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let notice = try await action(cache)
                try await refresh(cache)
                message = notice
            } catch {
                try? await refresh(cache)
                message = "未能完成，已尝试重新读取索引。\(error.localizedDescription)"
            }
        }
    }

    func save(_ item: Pack) {
        run { cache in
            try await cache.put(item.bytes, forKey: item.id, ttl: item.ttl)
            return "已保存\(item.title)"
        }
    }

    func open(_ item: Pack) {
        run { cache in
            guard let bytes = try await cache.get(item.id) else { return "未命中，请重新保存\(item.title)" }
            return bytes == item.bytes ? "已读取\(item.title) · \(item.kb) KiB" : "资源内容不符，请重新保存"
        }
    }

    func install() {
        run { cache in
            for item in Pack.all.prefix(3) {
                try await cache.put(item.bytes, forKey: item.id, ttl: item.ttl)
            }
            return "已保存地图、手册和一分钟有效的天气简报"
        }
    }

    func preview() {
        if !ready { start(); return }
        run { _ in nil }
    }

    func trim() {
        let target = budget
        run { cache in
            let result = try await cache.trim(to: target)
            let failures = result.fileDeletionFailures.count
            return "移除 \(result.removedEntries) 项，逻辑用量减少 \(result.removedLogicalBytes / 1024) KiB"
                + (failures == 0 ? "" : "，\(failures) 个文件待重试")
        }
    }

    private func smoke(_ stage: String, _ db: DiskCache) async throws {
        #if targetEnvironment(simulator)
        if stage == "seed" {
            for item in Pack.all.prefix(2) { try await db.put(item.bytes, forKey: item.id) }
        }
        let data = try await db.get("map")
        let candidates = try await db.previewTrim(to: budget)
        let removed = stage == "reopen" ? try await db.trim(to: budget).removedEntries : 0
        try await refresh(db)
        let report: [String: Any] = [
            "stage": stage, "used": used, "hits": hits, "misses": misses, "keys": inventory.keys.sorted(),
            "valid": data == Pack.all[0].bytes, "removed": removed, "candidates": candidates.map(\.key)
        ]
        let url = root.deletingLastPathComponent().appendingPathComponent("harbor-\(stage).json")
        try JSONSerialization.data(withJSONObject: report).write(to: url, options: .atomic)
        #endif
    }
}
