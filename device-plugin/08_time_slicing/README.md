# 08 · time-slicing 模拟：一卡拆多份额（记账放大）

## What

REPLICAS=2 → 4 物理 × 2 逻辑 = 8 逻辑设备（ID 形如 phys0-logical0）。Allocate 注入 FAKE_GPU_IDS（逻辑 ID）+ FAKE_PHYSICAL_IDS（物理归属）。

| 断言 | 实测 |
|---|---|
| allocatable=8（4×2 逻辑） | ✅ |
| 4 Pod 各分到逻辑 ID + 物理归属 | ✅（不同 Pod 可映射同一物理卡——记账隔离≠算力隔离） |

## 诚实边界

time-slicing 的本质是**记账放大**——NVIDIA k8s-device-plugin 的 `replicas` 配置做的事完全一样：物理设备不变，逻辑设备 ID = 物理ID + 逻辑后缀，Allocate 映射回物理卡。算力隔离需要 MPS/MIG 等真隔离机制，记账只是让调度器看到更多的"卡"。

```bash
./ts_check.sh all    # build → verify(4 Pod) → clean
```
