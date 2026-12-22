# 06 · 设备 ID 隔离与独占语义

## Background

extended resource 的独占语义是"每台设备同一时刻只属于一个 Pod"——这是设备接入框架与 memory 等**可超卖资源**的本质差异。本实验在同一节点上并发跑 9 个单卡 Pod（8 台设备），实测三个断言：ID 无重复、第 9 个被拒（两种真实形态）、全节点 allocatable=0 证明不可超卖。

## What

| 断言段 | 手段 | 实测 |
|---|---|---|
| 同节点 ID 查重 | 8 个 Succeeded Pod 的 (node, FAKE_GPU_IDS) 复合键查重 | 0 重复 |
| 第 9 个 Pod | phase/reason/事件 | **Failed + UnexpectedAdmissionError**（调度器→kubelet 竞态窗口的真实形态） |
| 不可超卖 | 全节点 allocatable 求和 | 8 张卡全被独占（带独立验证，跨节点同名 ID 合法） |

## Quick Start

```bash
./run_isolation.sh      # 9 个 Pod 并发 + assert.sh ×3 轮
```

成功判据：同节点 ID 无重复；第 9 个 Pod 被拒（Pending+Insufficient **或** Failed+UnexpectedAdmissionError）；连跑 3 轮不红。

## 诚实发现：调度器→kubelet 竞态窗口

并发 burst 下第 9 个 Pod 的真实被拒形态是 **Failed + UnexpectedAdmissionError**（而非理想的 Pending+Insufficient）：调度器看 allocatable=8 时 Pod 1~8 的设备还没被 kubelet 分完 → 调度通过 → kubelet Allocate 时已分完 → Pod 直接 Failed（非 Pending）。生产上这是已知问题（Google 的 device-manager 侧有排队缓解），对学习者的收获是：**"调度通过 ≠ 分配成功"**，extended resource 的 Under-sell 断言要接受这两种形态。

## Pitfalls & Q&A

**Q1: 为什么 9 个 Pod 要钉到同一节点？**
3 节点各有独立编号的 8 台设备——不钉则第 9 个会跑到还有空位的其它节点，独占语义无从验证。跨节点的同名 ID（如两个节点都有 fakegpu-1）是合法的，global 查重会误报（composite key = node+ID 才是正确口径）。

**Q2: extended resource 为什么 requests 必须等于 limits？**
设备是**离散独占资源**——不像 CPU/memory 可以共享或超卖。API 层强制 requests==limits 是调度器对"不可超卖"语义的硬编码（对照 labs/31 的结论：调度器对 extended resource 只做数字比较）。

**Q3: UnexpectedAdmissionError 在生产怎么处理？**
生产插件/控制器会在 Pod Failed 时自动删除重建（Argo Rollout、NVIDIA GPU Operator 都有此逻辑）——本质是绕过调度器→kubelet 的竞态窗口。kubelet 侧也在逐步改善（device manager 的健康检测更精细）。
