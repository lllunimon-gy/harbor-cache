# Harbor

[![CI](https://github.com/lllunimon-gy/harbor-cache/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/lllunimon-gy/harbor-cache/actions/workflows/ci.yml)　**gy** · Swift 5.9+ / Objective-C · iOS 15+ / macOS 12+ · MIT

同一份地图昨天刚下载，今天清缓存时却被先删了。Harbor 把这条路径拆成可以逐步核对的三个问题。最后一次读取是否进入 LRU，过期内容是否先释放，索引提交后文件是否还在。

<img src="Documentation/shelf.png" width="310" alt="Harbor 示例的 iOS 模拟器运行截图">

## 跑一次离线资源架

在 Mac 上克隆仓库，用 Xcode 打开 [示例工程](Examples/HarborExample.xcodeproj)，选择 iPhone 模拟器运行。示例直接依赖仓库根目录的 Swift Package。已有工程可以在 Xcode 的 Add Package Dependencies 中选择本地目录，勾选 `Harbor` 产品。要固定版本，可使用仓库 URL 和经过验证的提交号。

```sh
git clone https://github.com/lllunimon-gy/harbor-cache.git
cd harbor-cache
swift test
open Examples/HarborExample.xcodeproj
```

点“保存常用三项”。读取湖畔步道，设置目标用量为 768 KiB。手册将排在地图之前被淘汰。等天气简报到期再刷新预览，观察清理原因和顺序变化。保存、读取、清理都使用真实的 SQLite 索引和文件，样本内容是本地占位字节。

## 集成到已有业务

```swift
import Foundation
import Harbor

func exercise(_ directory: URL) async throws {
    let cache = try DiskCache(directory: directory, capacity: 32 * 1024 * 1024)
    do {
        try await cache.put(Data("map".utf8), forKey: "trip/map", ttl: 3600)
        let local = try await cache.get("trip/map")
        let plan = try await cache.previewTrim(to: 8 * 1024 * 1024, limit: 16)
        print(local?.count as Any, plan.map { $0.reason })
        let step = try await cache.trimStep(to: 8 * 1024 * 1024, limit: 32)
        print(step.removedLogicalBytes, step.hasMore, step.fileDeletionFailures)
        try await cache.close()
    } catch {
        try? await cache.close()
        throw error
    }
}
```

目录用应用私有的 `Library/Caches` 子目录。打开时会做对账，放到后台执行。一个目录只允许一个写实例。`nil` 表示未命中，业务可以自行补下载。遇到 I/O 错误先检查目录状态，索引提交之后也可能报错，重试前应核对当前值。

| 操作 | 读写成本和边界 |
|---|---|
| `put` / `usage` | 主键查旧行，提交后更新容量。预算内用过期索引探测，容量查询直接读计数。 |
| `get` / `items` | 前者会更新访问时间。后者按二进制 key 分页，只查看元数据，最多 256 条。 |
| `previewTrim` / `trimStep` | 预览可限制行数。执行前重算，一批至多 256 条。先删过期，再按访问时间与 key 排序。 |
| `trim` / `close` | 前者以 64 行一批清到目标。后者提交待写访问时间并释放租约。 |

预算只覆盖索引中的内容长度。数据库、WAL、临时文件、过期但尚未淘汰的条目、孤儿占用要区分看待。`usage` 包含尚未删除的过期行。恢复会保留未知文件、目录和链接。同长度的内容损坏需要业务校验。缓存可被系统清除，唯一副本应存放到其他位置。

[设计](Documentation/design.md) · [动手实验](Documentation/experiments.md) · [验证记录](Documentation/validation.md) · [变更记录](CHANGELOG.md) · [参与开发](CONTRIBUTING.md)
