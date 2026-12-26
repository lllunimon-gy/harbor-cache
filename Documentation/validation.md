# 验证与复现

[4711581 的完整运行](https://github.com/lllunimon-gy/harbor-cache/actions/runs/51910939532) 通过 20 项 Swift 测试、3 个子进程中断实验、Release 构建和模拟器重开。第一次写入 917,504 字节，重开后读地图命中，清理手册后剩 524,288 字节。

[c7940a6 的复查](https://github.com/lllunimon-gy/harbor-cache/actions/runs/51913116787) 增至 21 项 Swift 测试，额外替换一份已索引的内容为符号链接，验证拒绝读取、原目标未改动、失败计数可见。三处中断和两次启动继续通过。

`testBoundedPutAndUsageDoNotMaterializeTheTable` 在已有 350 行时依次执行覆盖、新增、查用量。此过程只转换 1 行 Swift Entry。重建时读回 351 行，单页最大 128 行。查询计划可见过期索引范围查找和 LRU 索引顺序扫描，未使用临时排序树。这里的行数只统计 SQLite 返回给 Swift 的条目，不能推导 SQLite 内部访问页数或用户可见时延。

[09263ab 的主分支验证](https://github.com/lllunimon-gy/harbor-cache/actions/runs/51916116290) 通过 22 项 Swift 测试、三处中断、外部调用方编译及重开。新增用例把容量调低，在相邻清理批次之间读取一次，验证后续选择会重新计算。

```sh
swift test --enable-code-coverage
xcodebuild -project Examples/HarborExample.xcodeproj -scheme HarborExample \
  -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
python3 Tools/simulator_smoke.py
```

在仓库根目录执行。需要 Mac、Xcode 和可用的 iPhone 模拟器运行时。脚本在本地创建并移除本次专用的模拟器，保留 `artifacts/` 中的结果与截图。两次启动共用一次安装。CI 另用最新 SDK 构建 Release 示例。

构建产物中的显示名称、AppIcon 和包内隐私清单由 `Tools/simulator_smoke.py` 检查。首次冷启动若 simctl 等待超时且没有进程号或业务标记，额外尝试一次。已返回的失败、业务断言和重开都不重试。`python3 Tools/check_readme.py` 将 README 的 Swift 代码作为外部包调用方编译。

隐私清单中 `C617.1` 对应应用自有目录的文件元数据检查。清单随 Swift Package 资源打包。分发前根据实际集成方式复核 [Apple 的用途说明](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons)。示例没有上传逻辑。

仍需在设备上检查锁屏文件保护、磁盘接近耗尽时的写入失败、后台暂停和大库冷启动耗时。中断矩阵覆盖进程退出，没有模拟断电。
