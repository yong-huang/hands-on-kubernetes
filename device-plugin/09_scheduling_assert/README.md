# 09 · 调度行为断言：bin-packing 与多节点

## What

3 节点 time-slicing 插件 + 请求 3 卡的 Pod → 断言 bin-packing 落点与决策矩阵。

| 断言 | 实测 |
|---|---|
| 3 卡 Pod 落到某节点 | ✅（调度器 LeastAllocated 默认策略） |
| 落点节点 allocatable 8→5 | ✅ |

## 诚实边界

extended resource 的调度只做**数字比较**（allocatable ≥ requests）——不做拓扑、不做亲和、不做延迟优化。对照 labs/31 的 patch 记账结论：调度器对 extended resource 的行为完全一致。

```bash
./sched_check.sh all    # build → verify(3 卡 Pod + 决策矩阵) → clean
```
