# 10 · ⛓️ 指标字典与黄金四信号：先立户口，再谈观测

> 指标数量过百之后，"这个指标什么含义、谁在用、告警挂哪"成了每次排障的第一道障碍。指标字典（机读 YAML）给出答案，且与 `/metrics` 实际暴露集合做 **diff=0 的硬验收**——字典多一条是文档骗人，少一条是指标失控。四信号（延迟/流量/错误/饱和度）各 3 条查询全部实测落盘，作为系列前半程的汇总看板。

## Background

没有字典的指标体系常见的三类失控：同名指标不同团队各写一份、含义靠猜（`pyshop_orders_total` 里存的是什么口径？）、告警阈值没有依据。治理的起点是给每个指标立户口：名称、类型、单位、标签、含义、告警链接。

户口的难点在**保鲜**：手工文档必然漂移。本实验的解法是机械校验——脚本解析 `/metrics` 的 HELP 行得到实际暴露集合，与字典 YAML 做集合 diff，多一条少一条都判 FAIL。

## What

治理管线：`/metrics` 暴露集合（含平台噪音）→ 过滤口径 → 与字典 YAML 集合 diff → 断言为 0。同一数据源随后跑黄金四信号查询集（延迟/流量/错误/饱和度各 3 条）。

![字典治理与四信号架构图](images/dictionary_signals.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/10_metric_dictionary/images/dictionary_signals.html)
> （或本地打开 [`images/dictionary_signals.html`](images/dictionary_signals.html)）。

图中上方是治理链路（exposition → 治理口径 → diff 断言），下方是四信号查询与落盘。两者共享同一数据源——字典必须描述"真的在被抓的指标"。

## When to Use

| 黄金信号 | 判定的问题 | 本实验的查询示例 |
|:--|:--|:--|
| 延迟 Latency | 服务有多慢 | `histogram_quantile(0.9, rate(bucket[5m]))` |
| 流量 Traffic | 请求量多大 | `sum by (endpoint) (rate(total[5m]))` |
| 错误 Errors | 失败比例多高 | 4xx 速率 + 业务拒绝计数 + 状态分布 |
| 饱和度 Saturation | 资源还剩多少余量 | 队列深度的瞬时/均值/峰值 |

何时做字典：指标数量过两位数、或一个指标有两个以上消费方时——更早做也无妨，机读字典的成本就是一次 YAML。

## Quick Start

前置：实验 01 镜像已构建；docker 已启动；宿主 8000/9091 空闲。

```bash
./dictionary.sh all   # 起栈 → 四信号全覆盖流量 → diff → 四信号查询 → 清场
```

diff 验收（输出节选）：

```text
字典条目: 6 | 实际暴露: 6
[ok] diff = 0（字典与实际暴露完全一致）
```

四信号查询（12 条全部非空；输出节选）：

```text
  [ok] 延迟 latency: histogram_quantile(0.99, ...) → 7 条
  [ok] 流量 traffic: sum by (endpoint) (rate(...)) → 7 条
  [ok] 错误 errors: sum(rate(pyshop_http_requests_total{status=~"4.."}[5m]))... → 1 条
  [ok] 饱和度 saturation: max_over_time(pyshop_jobs_queue_depth[5m]) → 1 条
落盘: reports/four_golden_signals.json（失败查询 0 条）
```

诚实预期：首版 diff 直接 FAIL——exposition 里混着平台自动指标（process_*/python_*）与 `_created` 后缀序列，"字典要覆盖一切"的口径不成立，治理必须先定义过滤规则（见 Q1）。

## How It Works

### diff 的治理口径：先定义"什么该被登记"

exposition 里有两类非业务序列：客户端自动注入的 `process_*`/`python_gc_*`/`python_info`，与 OpenMetrics 语义的 `_created` 后缀序列。字典治理的对象是业务指标，diff 前先按前缀与后缀过滤——**口径不定，diff 永远不为 0**。

过滤后集合与字典 YAML 的 name 集合做双向 diff：暴露了但未登记（文档失控）、登记了但未暴露（文档骗人），两个方向都是 FAIL。

### 四信号查询集：来自字典、回到字典

12 条查询（每信号 3 条）全部基于字典登记的指标名构造。错误信号的三个视角值得注意：HTTP 层 4xx 速率（需要 /nope 探测流量）、业务层拒绝计数（amount≤0 的被拒单）、状态维度分布（sum by (status)）——同一个"错误"，三个观测面。

### 落盘即证据

查询结果序列化进 `reports/four_golden_signals.json`（时间戳 + 每条查询的序列数与样本值）。清单的验收标准是"全部执行成功且结果非空"——落盘让验收可复查。

## Pitfalls & Q&A

### Q1：diff 多出来的 process_* 是什么？

prometheus_client 默认注入的进程自监控指标（CPU/内存/FD/启动时间等）与 Python 解释器的 GC 指标。它们有价值（实验 27 的自监控用）但不属于业务字典——过滤口径里排除，实验 27 再请回来。

### Q2：_created 序列是干嘛的？

OpenMetrics 格式为 Counter/Histogram/Summary 附带的创建时间戳序列（`xxx_created`）。多数场景不消费它；字典登记基名即可，`_created` 由过滤规则覆盖。

### Q3：错误信号的三条查询为什么视角不同？

HTTP 4xx 速率=传输层失败；rejected 计数=业务层拒绝（amount≤0）；状态分布=两者之外的兜底视图。错误从来不是一个数——分层看才能定位是网络问题还是业务问题。

### Q4：字典谁来维护？

谁加指标谁登记。配合实验 29 的 CI 门禁：字典 diff 检查进入流水线后，加了指标不登记就合并不了——文档保鲜从"靠自觉"变成"靠门禁"。

### Q5：被拒单返回 200 而不是 4xx，合理吗？

业务拒绝是有效业务事件（实验 01 Q3 的设计），用 status 标签计数而非 HTTP 错误码。错误信号因此分了 HTTP 层与业务层两个视角——混在一个数里反而定位不了问题。
