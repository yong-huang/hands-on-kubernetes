# 12 · 告警规则工程：for 时间窗、分级与单元测试

## Background

告警规则写完就上生产，是最常见的"静默故障"来源：表达式写错了永远不触发，`for` 写短了告警风暴，标签写错了路由到不了人。lab 11 已经证明了"告警产生之后"的调度逻辑，本实验解决"告警产生之前"的工程质量——**规则本身是可以做单元测试的**，promtool 提供了时间推进模拟：给定输入序列，断言告警在哪个时刻 pending、哪个时刻 firing。

本实验的 10 条规则覆盖告警设计的四个支柱：四信号（错误/延迟/流量/饱和）、exporter 哨兵（up/absent/抓取耗时）、severity 分级（同一问题的 warning→critical→预算燃烧三档）、runbook 路由（告警注解直达处置文档）。

## What

两段式验证：

| 阶段 | 工具 | 教学断言 |
|---|---|---|
| 离线单元测试 | `promtool test rules` | 10 条规则的 pending→firing 时间推进断言全绿（不依赖任何真实环境） |
| 规则加载核对 | `/api/v1/rules` | alerting 组恰好 10 条加载进 Prometheus |
| live 时间窗 | 停 pyshop + `/api/v1/alerts` | TargetDown（for: 1m）pending→firing 实测 ≈60s |
| 注解透出 | `annotations.runbook_url` | firing 告警自带 runbook 路由 |

10 条规则与测试断言的对应关系（每条都有 pending + firing 双断言）：

| 告警 | 信号 | for | 测试序列设计 |
|---|---|---|---|
| PyshopErrorRateHigh | 错误 0.3 | 1m | ok +42/err +18 每分钟 |
| PyshopErrorRateCritical | 错误 0.75 | 2m | ok +10/err +30 |
| PyshopErrorBudgetBurn | 预算燃烧 | 5m | 同上（三条阈值同源） |
| PyshopHighLatencyP99 | 延迟 | 3m | 桶每分钟 90/5/4/1/1 递增 |
| TargetDown | exporter | 1m | up=0 恒定 |
| PyshopMetricsMissing | exporter | 3m | 刻意不含指标序列 |
| PyshopScrapeDurationHigh | 抓取 | 3m | 1.5s 恒定 |
| PyshopPaymentsFailing | 饱和 | 2m | 每分钟 +5 笔失败 |
| PyshopOrdersRejectedSpike | 业务 | 1m | 每分钟 +180 拒绝单 |
| PyshopLowRequestRate | 流量 | 5m | 每分钟 +3 请求 |

## When to Use

典型场景：告警规则上线前的回归测试；阈值/for 调参后的时间窗验证；给团队新规则评审提供可执行的验收标准。

何时不用：规则还没稳定（先用真实环境观察分布再定阈值）；纯 dashboard 查询（promtool 只测规则，不测查询体验）。

同类方案对比：Grafana 的告警也有自己的测试格式（与 promtool 不兼容）；k6/压测类工具测的是"系统会不会触发告警"，promtool 测的是"告警逻辑对不对"——两者互补。

## Quick Start

```bash
./alert_engineering.sh test   # 只跑 promtool 单元测试（最快，无需起栈）
./alert_engineering.sh all    # 全流程：test → up → live 停机注入 → clean
```

成功判据：`test` 段 promtool 报 SUCCESS；`up` 段加载 10 条规则；`live` 段 TargetDown pending→firing 实测落在 [40s, 100s]（for: 1m ± 评估余量），MetricsMissing（for: 3m）最终 firing，runbook_url 注解透出。

诚实预期：live 段需要 ~3.5 分钟真实等待（两条 for 串行推进），这是 `for` 机制本身的语义，不可压缩。

## How It Works

promtool test rules 把规则文件加载进一个内存 Prometheus：输入序列按 evaluation_interval 步进，recording/alerting 规则逐拍求值，ALERTS 伪指标随告警状态机（inactive→pending→firing）写入时间序列。断言分两类：`promql_expr_test` 查任意表达式在指定时刻的样本（用于 pending），`alert_rule_test` 匹配指定时刻的 firing 告警（标签+注解必须完全一致）。

live 段复用同一套规则但跑在真实 Prometheus 里：`docker compose stop pyshop-api` 制造确定性故障，`up==0` 让 TargetDown 进入 pending，`absent(pyshop_http_requests_total)` 哨兵让 MetricsMissing 同步 pending；轮询 `/api/v1/alerts` 记录状态跃迁时刻，实测 pending→firing 间隔 ≈ for 值。

## Pitfalls & Q&A

### Q1：测试"随机"失败——每次跑挂的是不同规则？

promtool 对不同步进的组并行推进虚拟时钟。pyshop_rules.yml 的 recording 组 `interval: 5s`，告警组用测试文件的 1m：两组交错时告警组可能先评估同一时刻，而 rate 类序列在 t<1m 无输出（不足 2 个采样点），pending 起点整体后移 1m，firing 断言全越界。修复：测试的 `evaluation_interval` 与 recording 组 interval 对齐（都 5s），所有组在同一网格上步进。教训：**单元测试的 evaluation_interval 不是随便填的，必须与被依赖组的 interval 对齐**。

### Q2：手算的 rate 值全都不对？

Prometheus 3.x（prom/prometheus:latest）改了外推语义：`rate = 窗口内 delta ÷ 窗口全长`（[5m] = 300s），`increase = 窗口内原始 delta`，都没有 2.x 的半区间外推。每分钟 +60 的序列 rate = 60/300 = 0.2，不是直觉的 60/60 = 1.0。测试序列的增速（+180/min → rate 0.6）是按这个语义反推的。

### Q3：exp_labels 写了 instance 却报不匹配？

exp_labels/exp_annotations 必须与告警实际标签**完全一致**——标签集由表达式决定：走 `sum by (job)` 的 recording rule → 只有 job；走 `sum(...)`/`histogram_quantile(...)` 聚合 → job/instance 全丢；走 `increase()`/原始序列 → 标签全保留（连 `status="failed"` 都在）。断言前先想清楚表达式的输出形态，或用 `promql_expr_test` 探针看实际值。

### Q4：脚本轮询 `/api/v1/alerts` 一直拿不到状态？

两个 API 格式坑：Prometheus 的响应是 `data.alerts` 嵌套（Alertmanager 是裸数组）；告警对象用**扁平 `state` 字段**（`status.state` 嵌套是 Alertmanager 的格式）。两套 API 极易搞混——本脚本的 `alerts_api` 里各留了一行注释标记。
