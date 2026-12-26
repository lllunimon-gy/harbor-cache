# 复现实验

## 改变淘汰顺序

空资源架保存地图和手册，容量 896 KiB。目标调到 768 KiB。先读地图再刷新，随后读手册并再次刷新。观察候选如何变化。选中候选后继续访问该资源，再执行一次 trim，核对 `testTrimRecomputesAStalePreview`。

## 过期与预算相碰

“保存常用三项”包含 60 秒天气简报。等倒计时结束，先刷新预览，查看 expired 的位置，再点读取，应记录一次 miss。改用测试时钟把时间正好推进到截止时刻，对照 `testExpiryPagesPrecedeCapacityWithEqualTimes`，查看 270 条记录的稳定顺序。

## 中断与恢复

```sh
swift build --product harbor-probe
python3 Tools/crash_matrix.py
swift test --filter MaintenanceTests
swift test --filter RecoveryTests
```

脚本独立启动三个进程来准备、打断、复查每个阶段。退出码 86 是预设断点。流程结束再次用 Python SQLite 打开索引做完整性检查，并与内容目录逐文件比对。脚本只操作自己创建的临时目录。

延伸练习可在 `testFailedBatchRollsBackAllDeletes` 改变触发器的触发位置。预测中途失败时的索引行数，再看一次事务与逐项提交的差异。
