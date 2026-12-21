# 27 · 自监控与容量：8 项健康 + 慢 target 检出

## Background

Prometheus 挂了谁来告警？答案是它自己——自监控（self-monitoring）把抓取失败、规则评估失败、WAL 异常、通知投递失败这些"监控系统自身的病"变成指标再变成告警。本实验的 8 项健康检查覆盖自监控的经典清单，并实测一个反直觉细节：**抓取超时的 target 也会记录 scrape_duration**——慢告警因此有真实素材。

## What

栈：prometheus（9091，自抓取 + 慢 target）+ grafana（3000，8 面板）+ slow-target（故意 2.5s 响应 vs 2s 抓取超时）。

**面板即告警同源**：8 项健康检查同时是告警规则（rules/health.yml）与面板查询（dashboard 8 个 stat 面板），脚本断言两边 **expr 集合完全一致**——改任何一边都会被检出：

| # | 告警 | 表达式核心 |
|---|---|---|
| 1 | SelfScrapeDown | `up{job="prometheus"} == 0` |
| 2 | HeadSeriesHigh | `prometheus_tsdb_head_series > 50000` |
| 3 | WalTruncateFail | `increase(prometheus_wal_truncations_failed_total[10m]) > 0` |
| 4 | SelfScrapeSlow | `scrape_duration_seconds{job="prometheus"} > 1` |
| 5 | RuleEvalFailures | `increase(prometheus_rule_evaluation_failures_total[10m]) > 0` |
| 6 | ConfigReloadFail | `prometheus_config_last_reload_successful == 0` |
| 7 | NotifyFailures | `increase(alertmanager_notifications_failed_total[10m]) > 0` |
| 8 | SlowTargetScrape | `scrape_duration_seconds{job="slow-target"} > 1` |

## When to Use

典型场景：监控系统的自身 SLO 验收（监控系统失联 = 全部告警失明）；容量评审（HeadSeriesHigh 是基数风险的第一道哨兵）；新 target 接入后的性能回归（慢抓取挤占抓取并发）。

何时不用：单机玩具栈（自监控的价值随监控对象数量增长）；已由 kube-prometheus-stack 管理的环境（其自带同类规则，lab 20）。

## Quick Start

```bash
./self_check.sh all     # 全流程: up → health → slow → live → clean
./self_check.sh slow    # 只跑慢 target 检出
```

成功判据：规则数=面板数=8 且 expr 集合一致；慢 target 的 scrape_duration≈2.0s 且 SlowTargetScrape firing；自监控自身无误报；8 个面板表达式逐条可查询。

诚实预期：慢 target 的抓取以超时告终（up==0），duration 记录的是"超时时刻的耗时"（≈timeout 值）——所以慢告警与不可用告警会同时存在，通知侧用 lab 11 的抑制把 TargetDown 压到 SlowTarget 之下更符合处置优先级。

## How It Works

自监控的数据源是 Prometheus 抓自己（`job="prometheus"`，target `localhost:9090`）——它暴露的 go_/process_/prometheus_ 前缀指标构成自监控面板与容量告警的全部素材。慢 target 的检出不依赖 up：超时的抓取失败仍会写 `scrape_duration_seconds`（值≈超时阈值），"响应慢"先于"彻底不可用"被看见，这正是分级处置的抓手。

## Pitfalls & Q&A

### Q1：为什么面板和告警要"同源"？

面板显示的数值与告警触发的数值来自同一表达式时，"看到异常"与"收到告警"永远一致；两边手写两份迟早漂移。脚本断言 expr 集合相等——这是团队里"告警为什么面板没变红"一类扯皮的根治手段。

### Q2：慢 target 超时了 scrape_duration 还有值？

记录。抓取失败的样本（up==0）旁仍会写 scrape_duration_seconds（值≈超时设定）与 scrape_samples_scraped=0——失败也有元数据。注意 up==0 时 scrape_duration 的含义是"耗尽超时"而非"真实响应时间"。

### Q3：HeadSeriesHigh 阈值 50000 怎么定？

本教学栈随便给；生产按 lab 26 的磁盘模型反推：head series × 每序列成本 × 保留时长对上内存/盘预算，再留 2-3 倍余量。阈值要与 sample_limit（lab 26 预案一）联动——告警线必须低于兜底线，否则拦住时已经晚了。

### Q4：NotifyFailures 为什么重要？

通知失败 = 告警"发了但没人收到"——最危险的静默失败。它依赖 Prometheus 抓自己时才能看到（`alertmanager_notifications_failed_total` 是 Prometheus 进程内的 AM 客户端指标）；配合 lab 11 的 webhook mock 可做端到端通知链路的健康闭环。
