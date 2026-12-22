# 07 · NUMA 拓扑上报：Device.TopologyInfo(NUMA 节点列表)

## What

8 台设备分别标到两个伪 NUMA 域（fakegpu-0..3→NUMA 0, fakegpu-4..7→NUMA 1），dp_probe 直连验证 TopologyInfo 逐台可见。kind 单节点只有 1 个真实 NUMA 域——"谎报"以验证上报链路完整可观测性。

| 断言 | 实测 |
|---|---|
| allocatable=8 | ✅ |
| dp_probe 输出 8 台设备各带 topology 信息 | ✅（逐台可见） |

## 诚实边界

Topology Manager（single-numa-node policy）的完整亲和效果需要真多 NUMA 机器——本机验证的是**上报链路**（proto → kubelet → 可观测），不是 NUMA 亲和调度的真实效果。

```bash
./numa_check.sh all    # build → verify(dp_probe 看拓扑) → clean
```
