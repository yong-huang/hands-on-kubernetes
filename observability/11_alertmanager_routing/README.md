# 11 · Alertmanager 路由、抑制与静默：通知的"调度系统"

## Background

Prometheus 只负责"产生告警"，告警产生之后发给谁、合并成几条、要不要压掉，是 Alertmanager 的职责。没有这层的运维现状：同一个 DB 宕机触发 47 条告警轰炸值班群（每条 metrics 序列各炸一次），critical 和派生 warning 混在一起，真正要先处理的事故被淹没。

Alertmanager 用三个机制解决：**路由树**把告警按标签分发到对应团队；**分组**把同组告警合并成一条通知；**抑制规则**把被更高级告警掩盖的派生告警压掉。静默（silence）则是计划内维护时的人工降噪开关。

## What

本实验起一个最小栈：alertmanager（9093）+ webhook mock receiver（9094，记录每一批通知供断言）。告警不来自 Prometheus，而是用 API 直接注入（`POST /api/v2/alerts`），便于精确控制每条告警的标签。

| 机制 | 配置位置 | 教学断言 |
|---|---|---|
| 路由树 | `route.routes`（severity+team 双维 matchers） | 三种告警分发到 3/3 个 receiver |
| 分组 | `group_by` + `group_wait` | 同组 5 条并发告警合并为 1 次通知 |
| 抑制 | `inhibit_rules`（critical 压 warning，equal: instance） | warning 在 API 中处于 suppressed 且不进通知 |
| 静默 | `POST /api/v2/silences` | 建静默后同名告警不再出通知，API 可查 |

## When to Use

典型场景：按团队/严重级分派值班通知；告警风暴降噪（风暴根因 + 派生告警）；计划内维护窗口的静默。

何时不用：告警只有一条通路且量很小（Alertmanager 是分布式告警的调度层，单通知需求不需要它）；需要持久化历史告警（Alertmanager 只管"当下"，历史要看 alertmanager 的存储或上游系统）。

同类方案对比：Grafana OnCall（与 Grafana 告警深度集成）；PagerDuty/Opsgenie（商业值班系统，Alertmanager 通过 receiver 对接它们）。本实验用 webhook mock receiver 替代真实通知渠道，便于断言。

## Quick Start

```bash
./alert_routing.sh all      # 全流程：up → route → group → inhibit → silence → clean
./alert_routing.sh silence  # 只跑静默段
```

成功判据：路由 3/3、分组合并 5→1、warning 处于 suppressed、静默后通知为 0——四组断言全 ok。

诚实预期：时序参数（group_wait 1s / group_interval 2s / repeat_interval 1h）是教学加速值，生产默认是 30s/5m/4h。

## How It Works

告警注入后，Alertmanager 按 route 树自顶向下匹配：子路由命中即分发（`continue: false` 默认不继续），未命中任何子路由落到根 receiver（default-log）。分组按 `group_by` 标签聚合，`group_wait` 内到达的告警合并为一条通知。

抑制规则在告警通知前评估：同 instance（`equal: ["instance"]`）上存在 critical 告警时，其 warning 被标记 suppressed（API 中 `status.inhibitedBy` 指向 critical 的指纹），不进入通知流程。

静默通过 API 创建（matchers + endsAt），命中静默的告警跳过通知但仍在 API 中可见——计划内维护的降噪与告警审计两不误。

## Pitfalls & Q&A

### Q1：重新注入同名告警，mock 里却没有新通知？

上一轮的告警还没 resolve（endsAt=0001 永久 firing）。同名标签 = 同一指纹，Alertmanager 在 repeat_interval 内不重发。脚本的 `resolve` 函数用过去时间戳的 endsAt 重发同名告警把状态清掉，再注入新告警。

### Q2：inhibit 规则为什么用 `equal: ["instance"]`？

抑制的语义是"根因告警掩盖派生告警"——两者的关联键就是出问题的实例。DB 宕机（db-01）应该压掉 db-01 的连接超时 warning，而不是压掉别的实例的。`equal` 里漏掉 instance 会导致"全集群任何 critical 压掉所有 warning"。

### Q3：`--cluster.listen-address` 为什么要置空？

Alertmanager 默认开集群 gossip（9094 端口），本实验的 mock receiver 恰好也要用 9094。单实例教学环境关掉集群模式即可。
