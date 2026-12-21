# 28 · SLO 工程化：multiwindow burn rate + 燃尽复算

## Background

单一窗口的错误率告警有两个死穴：瞬时尖峰误报（1 分钟抖动就 page），持续劣化漏报（刚好压线的慢性病永远不触发）。Google SRE Workbook 的 multiwindow multi-burn-rate 方案用"长窗做证据 + 短窗做时效"配对解决。本实验把 4 窗口方案做成 promtool 单测——阈值语义、稀释数学、燃尽口径全部可手算验证。

## What

口径：SLO 99.5% → 错误预算率 0.005；burn rate = 实际错误率 ÷ 预算率。6 条 recording rule（1h/5m/6h/30m/3d/6d）+ 3 条多窗口告警：

| 告警 | 表达式（AND 配对） | 倍率 | 语义 |
|---|---|---|---|
| SLOBurnPage1 | burn_1h > 14.4 AND burn_5m > 14.4 | 14.4× | 每小时烧 2% 月度预算 → 立即 page |
| SLOBurnPage2 | burn_6h > 6 AND burn_30m > 6 | 6× | 每 6h 烧 5% → page |
| SLOBurnTicket | burn_3d > 1 AND burn_6d > 1 | 1× | 消耗快于计划 → 开单 |

四个 promtool 场景（evaluation_interval 5m）：

| 场景 | 输入阶梯 | 断言 |
|---|---|---|
| A 短尖峰 | 0.005×20 → 0.08 单步 → 0.005×60 | burn_5m=16 精确值；burn_1h=2.25；**page1 无样本**；ticket 仍 pending→firing |
| B 持续劣化 | 0.005×10 → 0.08×14 | 100m 无 pending（burn 13.5）；105m pending（14.75）；110m firing |
| C 6h 窗 | 0.005×5 → 0.035×80 | 75m 无 pending（4.75）；180m pending（6.03）；185m firing |
| D 预算内基线 | 0.003×3 → 0.006×1800 | 45m 无 pending（0.96）；60m pending（1.015）；65m firing |

燃尽复算：16 倍燃烧 1h = 16×(1/720) = **2.22% 月度预算**，等效燃尽时间 45h，回代校验 ≈1.0。

## When to Use

典型场景：SLO 告警上线前的阈值语义回归；"为什么这次抖动没 page/为什么这次没开单"的事后复盘依据；SLO 等级调整（改预算率时全量重跑单测）。

何时不用：还没有稳定 SLO 目标（先跑 lab 10 的错误率口径）；生产等价形态直接上（本实验用预聚合 gauge 定标，生产应换成 rate(counter) 的 recording rule——见 Q3）。

同类方案对比：Pyrra/SloTH 类 SLO 平台自动生成 multiwindow 规则；本实验手写手算，把每个常数（14.4/6/1）的来历钉死在测试里。

## Quick Start

```bash
./slo_check.sh all     # promtool 单测 + 燃尽复算（无需起栈，秒级）
```

成功判据：promtool SUCCESS + 燃尽回代 ≈1.0。

诚实预期：测试用预聚合 gauge（`synth_error_ratio`）定标——生产形态是 `rate(错误counter)/rate(总counter)` 的 recording rule，窗口语义相同但需 2 个采样点起步（见 lab 12 的首值时序）。

## How It Works

**稀释数学**（最容易算错的部分）：好样本本身携带 burn=1（恰在预算上），长窗加权 burn = `1 + f×(坏样本倍率−1)`，f 为窗内坏样本占比。所以 page1 的触发条件是 f > 13.4/15 = 0.893 而不是直觉的"倍率除出来"——场景 B 需要连续 ~55 分钟的 16 倍劣化才 page。短尖峰场景 A 里 burn_1h 只有 2.25（1 个坏样本 /12），被长窗彻底稀释。

**燃尽口径**：burn rate 的定义直接给出预算消耗速率——`消耗% = burn × (时长/月度总时长)`。16× 持续 1h = 2.22%，持续下去 45h 耗尽全部月度预算。复算回代（消耗×燃尽时间 ≈ 100%）验证口径自洽。

## Pitfalls & Q&A

### Q1：promtool values 的 "v xN" 到底生成几个样本？

N 个**区间**、N+1 个样本（首个值自带起点样本）。"0.005x20 0.08x1" 的尖峰落在 t=105m 而非 100m——本实验第一版全部断言时刻因此错位。探针（`expr: 裸序列` + 故意错的 exp 值）是定位这类偏差的最快手段。

### Q2：为什么场景 A 里 ticket 也响了？尖峰不是不该通知吗？

ticket 的阈值是 burn > 1——好样本恰好在预算上（burn=1），任何超预算样本都把 3d 窗 burn 拉过 1。这不是 bug：**预算消耗是永久的**，尖峰确实烧掉了预算，开单复盘是对的语义。要"尖峰不响"就得把基线压到预算内（场景 D 的 0.6 倍基线），让消耗有缓冲垫。

### Q3：gauge 定标和生产 counter 形态差在哪？

数学相同（burn = 实际/预算），窗口函数不同：gauge 用 `avg_over_time`，counter 用 `rate`——rate 有"至少 2 个采样点"的首值延迟（lab 12）与外推语义（v3 无半区间外推）。迁移时 recording rule 换函数、测试序列改阶梯计数器即可。

### Q4：14.4/6/1 这三个常数怎么来的？

Google SRE Workbook 默认值：14.4× = 1h 烧掉 2% 月度预算（30 天×24h=720h，2%×720/1h=14.4）；6× = 6h 烧 5%（5%×720/6=6）；1× = 3d 窗消耗率超过预算消耗速率。改 SLO 目标或月度窗口时要全部重推——这就是把它们写进单测的原因。
