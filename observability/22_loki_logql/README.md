# 22 · Loki LogQL 进阶：双源对拍 + 基数治理

## Background

日志数据的可信度问题很少被验证：查询出的计数对不对、和真实发生量差多少，没人对拍。本实验造了一个"自证体系"——确定性日志发生器自带计数（每 30 行把检查点写进日志流），LogQL 的统计结果与地面真值逐点对拍（≤5%）；同时把基数治理做成断言：**每请求唯一的 trace_id 绝不做 label**，低基数的 endpoint 才进索引。

## What

栈：loki（3100，TSDB/fs 单二进制）+ promtail（json 管线）+ log-writer（1 行/秒结构化 JSON 日志 + `/stats` 自报 + 检查点行）。

| 断言段 | 查询 | 教学断言 |
|---|---|---|
| reconcile | `count_over_time({job="synthlogs"} \| json \| kind!="checkpoint" [24h])` vs 检查点真值 | 总量差 1.1%、错误量差 0.0%（≤5%） |
| logql | `sum by (endpoint) (count_over_time(... \| json \| status >= 500 [24h]))` | json 管道解析 + 字段过滤 + 聚合可用 |
| cardinality | `GET /loki/api/v1/labels` | `endpoint` 在索引、`trace_id` 不在索引 |

## When to Use

典型场景：日志管道改造后的采集完整性回归（丢了多少行、错多少）；新 label 设计评审（基数估算——每个 label 组合都是一条流）；LogQL 教学验证。

何时不用：一次性 grep 式查日志（直接 query 不需要对拍）；已由 Loki 运维体系覆盖（kps 的 Loki 亦有自监控）。

同类方案对比：LogCLI 的 stats 输出（给查询耗时，不给正确性）；本实验的检查点对拍是"采集正确性"口径。

## Quick Start

```bash
./logql_check.sh all    # 全流程: up → reconcile(约2min积累样本) → logql → cardinality → clean
```

成功判据：总量/错误量对拍差 ≤5%；per-endpoint 5xx 计数可聚合；label 集 = endpoint+filename+job+service_name（无 trace_id）。

诚实预期：对拍允许 ≤5% 是为了容纳同秒写入的 ±1 行边界效应（检查点与其覆盖的最后一行可能同秒，ts 排序边界差一行）。

## How It Works

**双源对拍的时序陷阱**（本实验最大的工程量）：直接"现在查 Loki vs 现在取 /stats"有两个系统性偏差——① promtail 批处理滞后，最近几秒没进库；② 先取 stats 再查 Loki，writer 在间隙里又写了新行。解法是**让计数真值随日志流走**：writer 每 30 行写一条 checkpoint（含当时的 emitted/errors），对拍时取 T_c=now−30s 之前最近的一条检查点，并把 LogQL 计数窗终点对齐到**检查点自身的 ts**（而非 T_c——窗口错位会把检查点之后、T_c 之前的行多算进来，实测 +8）。快照自洽后，滞后与不对称全部消掉。

**基数治理**：promtail pipeline 只把 `endpoint` label 化（3 个值 → 3 条流）；`trace_id`（每行唯一）留在 JSON 字段里，查询时用 `| json | trace_id="..."` 现场解析。断言读 `/loki/api/v1/labels`——索引里没有 trace_id 即治理生效。若把 trace_id label 化：每秒 1 条新流 × 24h = 8.6 万流，索引与内存双双爆炸。

## Pitfalls & Q&A

### Q1：count_over_time 的即时查询返回什么形状？

**resultType=vector**（每条流一个聚合值，键 `value`）——与原始流的 streams（键 `values` 数组）不同；且 vector 会按 label 分列（本实验 3 个 endpoint = 3 条），取总数要跨 result **求和**，只取 `result[0]` 会拿到 1/3 的数。解析函数要同时兼容两种形状。

### Q2：对拍差 66% 是怎么来的？

三重偏差叠加：ingestion 批处理滞后（查询"现在"时最近几秒没入库）＋统计取数不对称＋计数窗终点与真值快照错位。任何一项单独都可能把对拍打爆——所以正确做法不是调大容差，而是把真值和窗口对齐到同一时刻（检查点机制）。

### Q3：检查点为什么写进日志流而不是独立接口？

让真值与数据**同流同溯**：检查点行本身经过 promtail/Loki 的同一管线（同样的滞后、同样的丢行风险），对拍的是"Loki 里看到的计数 vs 写入时的计数"，两侧暴露在完全相同的采集路径上——真值放独立接口就测不出采集层丢行。

### Q4：LogQL 里 `status >= 500` 对字符串字段有效吗？

有效——LogQL 的 label filter 对数字字面量做数值比较（解析出的 "500" 转数值）。但注意 promtail 的 json stage 只提取声明的字段做 label，`status` 在 Loki 里是**行内 JSON 字段**，过滤靠 `| json |` 现场解析——每次查询都要重新解析，高频查询应考虑 pipeline 里加 structured_metadata 或索引化低基数字段。
