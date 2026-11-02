# 09 · recording rules 与指标分层：给查询建缓存层

> 每个面板、每条告警都在重复计算同样的 rate——recording rules 把这些高频表达式变成"评估期写入 TSDB 的预计算序列"。本实验建立 RED 三层分层（原始序列 → 端点中间层 → 作业告警就绪层），配 promtool test 规则单测 8 用例、命名规范 lint，并用三端点对拍验证"中间层与全量表达式等价（含评估时点偏差的量化）"。

## Background

告警规则写 `sum by (job) (rate(...[5m])) > 阈值` 没问题；三个面板、五条告警都写同款表达式时，每次刷新都是一次完整重算——序列多时评估耗时线性上涨。

recording rules 的方案：按评估周期把常用表达式的结果写成新序列（record 子句）落进 TSDB（Time Series Database，Prometheus 自带的时序数据库）。之后面板与告警直接查预计算序列——查询变成取数，且结果是"评估时刻"的确定值。

预计算的代价是**评估时点偏差**：规则值永远比实时查询"旧"一个周期。本实验用三端点对拍量化了这一点（实测相对误差 0.65%~1.25%）。

## What

三层分层沿 RED 方法论展开：Rate（流量）与 Errors（错误率）各自从原始序列走向聚合层。

![RED 三层分层架构图](images/rules_pipeline.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/09_recording_rules/images/rules_pipeline.html)
> （或本地打开 [`images/rules_pipeline.html`](images/rules_pipeline.html)）。

图中最左是原始序列（按 endpoint×status 展开），中间层按 endpoint 聚合，告警就绪层按 job 聚合；promtool 门禁在下方，等价性断言在右上。

## When to Use

| 信号 | 表达式模式 | 分层落点 |
|:--|:--|:--|
| Rate 流量 | sum by (X) (rate(http_requests_total[5m])) | 中间层 endpoint:*、告警层 job:* |
| Errors 错误率 | 非二位状态速率 ÷ 总速率 | 同上两层 |
| 延迟分位数 | histogram_quantile(rate(bucket[5m])) | 同样值得加中间层（实验 28 的 SLO 前置） |

何时不用：一次性排障查询直接写全量表达式；recording rules 服务的是"反复被消费"的表达式。

## Quick Start

前置：实验 01 镜像已构建；宿主 8000/9091 空闲。

```bash
./rules.sh all   # promtool 门禁 → 起栈（规则挂载）→ 注流量 → 等价断言 → 清场
```

门禁与单测（输出节选）：

```text
=====> [check] promtool check rules + 命名 lint
  SUCCESS: 4 rules found
    [ok] 全部符合 <层级>:<作业>:<运算> 规范
=====> [test] promtool test rules（8 个用例）
  SUCCESS
```

等价性对拍（输出节选）：

```text
[1] /slow 速率——中间层: 0.367 | 全量: 0.372
    [ok] 相对误差 1.19% ≤5%（评估时点偏差）
[1] /jobs 速率——中间层: 0.340 | 全量: 0.340
    [ok] 相对误差 ≤5%（评估时点偏差）
[2] /nope 错误率: 1
    [ok] 范围合法且非零（404 分子来自注入的 /nope 流量）
=====> [verify] 全部断言通过 [ok]
```

诚实预期：对拍误差不为零——规则值是上个评估周期的快照；单测用例的首版还抓出过作者自己的算术错（404 的 endpoint 也是 /orders，端点速率必须含它）。

## How It Works

### 三层分层的表达式与命名

中间层按 endpoint 聚合（面板下钻用），告警就绪层按 job 聚合（阈值直接用）。命名遵守社区规范 `<层级>:<作业>:<运算>`：

```yaml
- record: endpoint:http_requests:rate5m
  expr: sum by (endpoint) (rate(pyshop_http_requests_total[5m]))
- record: job:http_error_ratio:rate5m
  expr: |
    sum by (job) (rate(pyshop_http_requests_total{status!~"2.."}[5m]))
    / sum by (job) (rate(pyshop_http_requests_total[5m]))
```

lint 脚本对 record 名做正则检查——命名不合规范的规则在门禁就被拦下。

### promtool test rules：规则的单元测试

输入序列用 `values: "0+60x20"` 语法合成（从 0 开始每步 +60，共 20 步），期望值全部可手算。本实验刻意让除法整除：ok=54/min + 404=6/min → 端点总速率恰好 1.0/s、错误率恰好 0.1——首版用 60+6 时 1/9 的无限循环小数在最后一位对不上，才改成整除设计。

### 评估时点偏差：中间层与全量必然有微小差异

规则值在上个评估周期计算落库，全量表达式实时算——流量衰减期两者差约 1%。这**不是 bug**，恰恰是推荐中间层的理由：结果落 TSDB，查询快且不受评估时点抖动影响。

## Pitfalls & Q&A

### Q1：为什么不用 `--record` 之类的命令行参数？

recording rules 是配置文件里的规则组（record + expr），随 Prometheus 加载并按 evaluation_interval 周期评估——没有命令行形式。写 YAML、过 promtool、挂 rule_files 是标准流程。

### Q2：错误率分子分母怎么保证对得上？

维度必须一致：分子分母都 sum by (endpoint)——本实验首版在 `/orders` 上查错误率查到空，因为 404 全在 `/nope` 路径（中间件按路径打标签），`/orders` 没有非 2xx 流量。

### Q3：interval 设 5 秒会不会太勤？

本实验调快（5s）为了让对拍断言快速拿到数据。生产默认 1m 足够；间隔越短评估开销越大，且预计算序列本身也占 TSDB。

### Q4：promtool test 的浮点最后一位对不上？

输入序列设计成让除法整除：1/9 这类无限循环小数在比较时最后一位会漂移。首版 60+6 的组合报 `0.0909…092 vs 0.0909…091`，改成 54+6（错误率恰 0.1）后稳定。

### Q5：规则改了怎么生效？

rule_files 挂载的文件变更会自动重载（Prometheus 周期性检查）。本实验用 compose 挂载单文件——修改后无需重启，下一个评估周期生效；生产同款机制。
