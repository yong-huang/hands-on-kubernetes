# 25 · 三支柱同屏：metrics + logs + traces 时间轴对齐与互跳

## Background

三支柱（metrics/logs/traces）真正的价值在**关联**：同一个请求，指标里有它的样本、日志里有它的行、追踪里有它的 span——三处的时间戳必须咬合（≤2s），面板之间必须能互跳。本实验用一个 trace_id 同时落三种载体，对三源时间轴做极差断言，并把互跳链接做成 provisioning 可断言的产物。

## What

栈（全部本地镜像）：emitter（单 trace_id 三载体发射）+ prometheus（exemplar-storage 开启）+ loki/promtail（日志管道）+ jaeger all-in-one（OTLP 接收）+ grafana（prometheus+loki 双数据源）。

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| align | `/emit` 单事件 → 三源 API 取各自时间戳 | 极差 **1.04s**（span/log 同秒，exemplar 1.0s）≤2s |
| links | `GET /api/dashboards/uid/pillars` | 2 条 data link（→Jaeger /trace/{id}、→Loki explore 按 trace_id 过滤）+ 数据源 uid 齐 |

三载体的时间戳语义：span.startTime（请求真实开始）、日志 ts（写行时刻）、**exemplar ts = 请求真实发生时刻**（不是抓取时刻——这是本实验修掉的最后一个错位）。

## When to Use

典型场景：可观测性平台验收（三支柱是否真的"同屏"——时间轴咬合+导航链完整）；新接入服务的关联性冒烟测试；Grafana 数据源/链接的 provisioning 评审。

何时不用：单支柱内部分析（前序实验已覆盖）；生产级 trace 后端选型（本实验用 all-in-one 教学）。

同类方案对比：Grafana Tempo 数据源（trace↔metrics exemplar 自动关联，需要 Tempo）；本实验用 Jaeger UI 链接 + URL 参数传 trace_id——关联语义一致，实现更直白。

## Quick Start

```bash
./pillars_check.sh all    # 全流程: up → align → links → clean
./pillars_check.sh align  # 只跑时间轴对齐
```

成功判据：三源极差 ≤2s；data links 2 条且目标含 `${trace_id}`；datasources = [loki, prometheus]。

诚实预期：对齐容忍度 2s 由"日志行秒级时间戳 + promtail 批处理 + 抓取周期 5s"三重余量决定；若把 log ts 做到毫秒级、exemplar 随发随抓，极差可压进 1s。

## How It Works

时间轴咬合的前提是**同一个时钟、同一个事件**：emitter 在一次 `emit_round` 里构造 OTLP span（startTime=now_ns）、写日志行（ts=now 秒）、暴露带 exemplar 的指标行（ts=emit 时刻）——三处 ts 来自同一时刻。互跳的机制是 data link 的 URL 模板：`${trace_id}` 变量由面板数据或文本变量填充，点击即携带上下文打开目标视图（Jaeger UI /trace/{id} 或 Grafana explore 的 Loki 查询）。

## Pitfalls & Q&A

### Q1：极差 4.67s 卡在哪一处？

exemplar——它的 ts 原来写的是 **scrape 服务时刻**（Prometheus 来拉时才生成），比 emit 晚 1~2 个抓取周期。修正：emitter 在 emit_round 里记录 `last_emit_ts`，/metrics 的 exemplar 行用它——exemplar 的语义本来就是"这次聚合背后的那次真实请求"的时间戳。

### Q2：Jaeger API 的时间字段和 OTLP 一样吗？

不一样：OTLP 提交时用 `startTimeUnixNano`（纳秒），**查询 API 返回 UI 模型**的 `startTime` 是微秒——除以 1e6 而非 1e9。提交模型与查询模型字段名/单位都不同，对拍前必须各自确认。

### Q3：logs 面板为什么用 `|=` 而不用 json 解析 trace_id？

`|=`（行过滤）先按字节匹配缩小范围，再进 pipeline 解析——量大的流里这是标准省钱姿势。行过滤后的行仍然可以接 `| json | trace_id="..."` 做精确匹配，两者叠加。

### Q4：三源对齐还要注意什么写入顺序？

promtail 批处理会让日志"晚几秒入库"，但**入库存的是行的原始 ts**——对齐断言查的是 ts 而非入库时刻，所以批处理不破坏对齐；只需要在查询前给足批处理时间（本实验 sleep 10s）。
