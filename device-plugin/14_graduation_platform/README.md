# 14 · 🏁 毕业——假 GPU 训练平台一键交付

## What

time-slicing 插件(4×2=8) + ResourceQuota(配额 4) + 训练 Pod ×2(单卡) → 一键 up.sh 交付。

| 断言 | 实测 |
|---|---|
| 2 训练 Pod Succeeded + FAKE_GPU_IDS/物理归属断言 | ✅ |
| allocatable=6(8-2) | ✅ |

## Quick Start

```bash
./up.sh        # 一键交付
./assert.sh    # 断言(可反复跑)
```
