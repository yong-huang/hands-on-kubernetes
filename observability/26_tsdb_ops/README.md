# 26 · TSDB 运维深入：磁盘模型 + 基数炸弹预案

## Background

TSDB 出事只有两种形态：盘被写满（磁盘模型没算过），或者基数炸弹（一次误发布的 label 拼接让序列数翻百倍）。前者要"容量按公式算得出来"，后者要"爆炸前有硬顶、爆炸时有告警、爆炸后能定位"。本实验把两件事都做成实测断言。

## What

最小栈：cards-exporter（可编程基数故障源，9101）+ prometheus（9091，`sample_limit: 2000` 兜底 + guard 告警组 + 自监控）。

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| diskmodel | 差分法：`Δdu(/prometheus) ÷ Δtsdb_head_samples_appended_total` 两窗对比 | 边际 **≈5 B/样本**（实测），两窗漂移 6.1% ≤ 30% |
| bomb | `/control?series=5000` | 预案三件套：① sample_limit 整批拒抓（lastError `sample limit exceeded`）② CardsTargetDown firing ③ cards 序列数仍 300（炸弹未入库）+ `/api/v1/status/tsdb` 可视 |

差分法口径：数据目录里预分配与固定开销不随样本数线性变化，两窗差分 `B = ΔD/ΔS` 只剩真正的边际成本——比拿总量除样本数可靠得多。

## When to Use

典型场景：容量规划评审（"我们 50 万序列、5s 抓取、15d 保留要多少盘"用公式直接算）；新服务接入前的基数评审（估算序列数 → 设 sample_limit）；TSDB 告警预案验收。

何时不用：block 压缩后的精确体积（2h 才切一个 block，教学时窗内只到 WAL 层）；长期留存策略（需多天观测）。

同类方案对比： Thanos/Mimir 的桶存储模型（本实验的单机模型是它的分母）；promtool tsdb analyze（事后分析工具，与本实验的在线预案互补）。

## Quick Start

```bash
./tsdb_ops.sh all     # 全流程: up → diskmodel(≈3min) → bomb → clean
./tsdb_ops.sh bomb    # 只跑炸弹预案
```

成功判据：基线 cards series=300；两窗边际 B 漂移 ≤30%；炸弹被 sample_limit 拒抓且告警 firing、基数未膨胀、复原正常。

诚实预期：边际值随标签数量/值长度浮动（本实验 5 B/样本，每序列仅 1 个恒定标签）；公式量级结论（WAL 数 B、block 1-2B）比精确常数更可靠。`headStats.numSeries` 含自监控 self-metrics（~700 条），精确计数用 `count({__name__=~"synth_card_.*"})`。

## How It Works

**磁盘模型**（WAL 阶段）：每样本 = 序列 ref（varint）+ 时间戳 + 值，经 snappy 压缩后实测 5 B 量级；2h 后 head 切 block，块内列式+varint 压缩到 1-2 B/样本。容量公式：`盘 ≈ 序列数 × 抓取间隔样本率 × B/样本 × 保留时长`，两段常数分别用差分法实测标定。

**基数预案**（三件套分层）：① **兜底**（containment）——`sample_limit` 让超限抓取整批失败，恶意基数根本进不了 head；② **检出**（detection）——`CardsTargetDown`/`HeadSeriesHigh` 告警把"拒绝"变成响亮信号；③ **可视**（visibility）——`/api/v1/status/tsdb` 的 headStats/cardinality 视图定位是哪个 label 组合在膨胀。

## Pitfalls & Q&A

### Q1：headStats.numSeries 报 1036 而不是 300？

`headStats.numSeries` 是 head 里**全部**序列——含自监控抓取自身的 go_/process_/prometheus_ 指标（~700 条）。精确业务计数用 `count({__name__=~"synth_card_.*"})`。做容量评审时同理：先扣掉自监控底噪。

### Q2：为什么用差分法而不是总量÷样本数？

数据目录含预分配（WAL segment、chunks 目录骨架）与固定元数据——总量/样本数在启动早期会给出离谱的大数。两窗差分后固定项相消，只剩边际成本；本实验两窗漂移 6.1%。

### Q3：sample_limit 拒抓后 lastError 是什么形态？

`sample limit exceeded`——注意不是 "exceeded sample limit"（字串序反着）。预案断言匹配 lastError 时用目标页实际措辞。拒抓的 target 表现为 health=down + up==0，所以预案二的告警就是普通的 TargetDown——**兜底机制把"新故障类型"降级成了"已知故障形态"**，这是好的预案设计。

### Q4：生产 sample_limit 给多少？

按"正常序列数的 2-3 倍"给硬顶：太小会误杀正常波动，太大会让炸弹多吃几倍内存才被拦。同时配套 `label_limit`/`label_value_length_limit`（label 数量与长度）——炸弹有时是"每个样本换个 label 值"，样本数不变但基数爆炸，sample_limit 拦不住这类。
