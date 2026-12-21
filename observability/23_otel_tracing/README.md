# 23 · OTel + Tracing：OTLP 全链路 + trace_id 三向关联

## Background

追踪的门槛通常是 SDK——本实验用**手搓 OTLP/HTTP JSON**（stdlib http.client，零依赖）把一条 3 span 父子链打进真 Jaeger all-in-one，再让同一个 trace_id 同时落进 metric exemplar（OpenMetrics 协议）与日志行——trace / metric / log 三向关联，全部可 API 断言。

## What

栈：jaeger all-in-one（16686 UI / 4318 OTLP/HTTP）+ prometheus（9091，`--enable-feature=exemplar-storage`）+ trace-emitter（python:3.13-slim，无第三方依赖）。

| 断言段 | API | 教学断言 |
|---|---|---|
| trace | `GET /api/traces/{trace_id}` | 3 span（POST /orders → INSERT orders → cache set）父子引用完整 |
| exemplar | `GET /api/v1/query_exemplars` | `pyshop_trace_mark_total` 样本携带 trace_id |
| cross | 三处 API + 日志文件 | **同一 trace_id 三向贯通** |

发射器三种载体的构造：① OTLP JSON（resourceSpans/scopeSpans/spans，enum 用字符串名）② OpenMetrics 指标行尾附 `# {trace_id="..."} 1.0 <ts>` exemplar ③ JSON 日志行——三者同源 trace_id，关联断言的地面真值。

## When to Use

典型场景：无 SDK 依赖环境（受限运行时）的链路接入；tracing 管道改造后的关联性回归（trace/exemplar/log 三处都能查到同一请求）；exemplar 存储特性验证。

何时不用：正式 SDK 场景（生产应使用 opentelemetry-sdk，自动处理采样/批量/重试）；Tempo/JAEGER 分布式部署（all-in-one 只做教学）。

同类方案对比：Tempo（本实验计划目标——镜像不可达，Jaeger 本地版替代，OTLP 标准接入语义一致）；opentelemetry-collector（多后端路由，单后端教学不需要）。

## Quick Start

```bash
./trace_check.sh all    # 全流程: up → trace → exemplar → cross → clean
./trace_check.sh cross  # 只跑三向关联（需先 up）
```

成功判据：3 span 入库带父子引用；exemplar 序列组含 trace_id；同一 trace_id 三处命中（轮询窗口内）。

诚实预期：exemplar 入库依赖下一轮抓取（5s），cross 段轮询至多 25s；`--enable-feature=exemplar-storage` 不开启时 query_exemplars 恒空。

## How It Works

OTLP/HTTP JSON 的结构：`resourceSpans[].resource.attributes`（service.name）→ `scopeSpans[].spans[]`（traceId 32hex / spanId 16hex / parentSpanId 构成父子链）。三个 span 的时间戳手工构造（100ms 量级差），形成"入口请求 → DB 查询 → 缓存写"的真实因果形状。

三向关联的机制基础：exemplar 是 Prometheus 里"指标样本 → trace_id"的桥——OpenMetrics 协议抓取时随样本入库；日志侧 trace_id 是普通 JSON 字段。任何一处拿到 trace_id，另外两处都可以精确回查——这正是分布式追踪"从任意支柱进入、沿 trace_id 串起全部"的设计意图。

## Pitfalls & Q&A

### Q1：OTLP push 返回 400 且响应体为空？

三连坑实测：① **enum 必须用字符串名**（`"kind": "SPAN_KIND_SERVER"`，数字枚举被 protojson 拒绝）；② **spanId 是 16 hex**（8 字节），traceId 才是 32 hex——`uuid4().hex` 直接给 spanId 会报 `invalid length for ID`；③ 多 span 父子链里每个 spanId 都要截取，漏一处整包 400。错误响应体可能为空，定位靠**逐字段二分 probe**（curl 单 span → 加字段 → 定位差异）。

### Q2：query_exemplars 返回形状为什么和文档不一样？

3.x 最新版是**每序列一组 + 嵌套 exemplars 数组**：`{seriesLabels, exemplars:[{labels, value, timestamp}]}`——不是扁平的 `exemplarLabels`。跨版本解析要做双形态兜底。

### Q3：exemplar_appended_total=0 但目标 up、exposition 正确？

exemplar **存储是特性开关**：`--enable-feature=exemplar-storage`（默认关闭）。开启前抓取正常、目标 up、指标有值，唯独 exemplar 全部丢弃——三个现象分离，最容易只查解析层。

### Q4：cross 段为什么需要轮询？

发射 → exemplar 入库之间隔一个抓取周期（scrape_interval 5s）：`/emit` 后立刻查 query_exemplars，最新 trace_id 还没进库。轮询 5s×5 兜住；同样地，jaeger 入库也有亚秒级延迟（trace 段 sleep 3）。
