# 15 · 端到端告警链路：MTTD/MTTN 计时落盘

## Background

这是告警系列（11-15）的收官实验：把规则（12）、路由（11）、通知（13）串成一条真实链路，用可编程故障源做三类注入，端到端计时并落盘。之前每个实验验证的是"某一段的机制"，本实验回答的是"故障发生后，值班多久知道"——MTTD（Time To Detect）与 MTTN（Time To Notify），数字说话。

## What

最小栈：synth-exporter（可编程合成故障源，9101）+ prometheus（9091）+ alertmanager（9093）+ webhook mock（9094，每批通知带 `received_at` 时间戳）。

三类故障共用一个故障源（`GET /control?fault=<n>&state=on|off` 或停容器）：

| 故障 | 注入方式 | 触发规则 | 实测 MTTD | 实测 MTTN |
|---|---|---|---|---|
| 指标劣化 | control fault=1（ratio 0.0→0.9） | SynthErrorRatioHigh | 12.5s | 1.0s |
| 指标消失 | control fault=3（停输出 synth_metric） | SynthMetricMissing（absent） | 13.9s | 1.0s |
| target 宕机 | `docker compose stop synth-exporter` | SynthTargetDown（up==0） | 12.8s | 1.0s |

计时锚点：t0=注入完成 → t1=AM `startsAt`（条件首次满足）→ t2=mock `received_at`（通知落地）。产物落盘 `data/mttd_mttn.json`（含每类故障的三锚点原始时刻）。

## When to Use

典型场景：告警链路改造后的回归验收（换通知渠道/调 group_wait 后对比 MTTD/MTTN）；SLO 承诺论证（"5 分钟内通知到人"是否成立）；新故障类型接入前的链路演练。

何时不用：单段机制调试（各分段实验已覆盖）；无真实通知渠道的纯规则测试（lab 12 的 promtool 单测更快）。

同类方案对比：生产中 MTTD/MTTN 通常靠 PagerDuty/Opsgenie 的事件时间戳回推；本实验用 mock 的 `received_at` 直测，链路每一段的延迟可归因。

## Quick Start

```bash
./e2e_chain.sh all      # 全流程: up → chain(三类故障计时) → report(落盘) → clean
./e2e_chain.sh chain    # 只跑注入与计时
```

成功判据：三类故障 MTTD ∈ [5,25]s、MTTN ∈ [0.5,10]s，均值落盘 `data/mttd_mttn.json`。

诚实预期：MTTD 里含 scrape(5s)+评估(5s) 的固定开销；`for: 10s` 教学加速值（生产 1-5m 会等比放大 MTTN——见 Q1，for 与通知时效的关系与直觉相反）。

## How It Works

链路延迟构成（以 target 宕机为例）：容器停 → 下一次抓取失败（≤5s）→ up==0 进评估（≤5s）→ 条件满足（startsAt）→ POST 给 AM → group_wait（1s）→ mock 落地。MTTD 覆盖前两段（scrape+eval），MTTN 覆盖 POST+group_wait。

故障源设计：一个 stdlib `http.server` 实现的合成 exporter，指标内容由 `/control` 开关切换——劣化（改值）、消失（停输出）、宕机（容器生命周期，第三类）。三类故障三种触发机制（阈值/absent/up），覆盖规则引擎的三种表达式形态。

## Pitfalls & Q&A

### Q1：通知会等 `for` 窗口吗？——不会（实测反直觉）

实测 MTTN=1.0s：**Prometheus 在 pending 期间就把告警 POST 给 AM，AM 收到即入组投递**——`for` 窗口完全不延迟通知，它只影响 Prometheus 侧状态机（firing 判定/resolved 标注）。这意味着"用 for 降噪"的预期在生产里不成立：条件闪烁时 pending POST 照样通知（秒级 resolved 再补一封）。降噪要靠 AM 端的 group_wait/repeat/抑制。想验证：把规则 `for` 改成 5m，本实验的 MTTN 依然 ≈1s。

### Q2：MTTD 的锚点为什么用 AM 的 startsAt？

AM 的 `startsAt` 字段携带的是 Prometheus POST 里告警的 `activeAt`（条件首次满足时刻），不是 AM 收到时刻——所以 t1 精确等于"指标第一次满足条件"，MTTD 纯粹度量抓取+评估延迟。若想度量"AM 收到延迟"，可在 mock 侧对比 POST 与通知的时间差。

### Q3：三类故障为什么共用一个 exporter？

故障注入的可控性优先：单一进程 + 控制口 = 注入/恢复都是一次 HTTP 调用（毫秒级、可重复、无副作用），断言窗口里没有等待容器启停的噪声（宕机类除外——它必须停容器，是唯一用生命周期注入的）。生产故障演练（chaos engineering）的注入器设计同理：控制面与故障面分离。

### Q4：为什么 mock 要记 `received_at`？

通知落地时刻只能由接收方记录——AM 不提供"通知送达"的查询 API，webhook mock 在收到 POST 时打时间戳是唯一可靠的 MTTN 锚点。这也是生产接 webhook 渠道时值得做的事：渠道侧记录到达时间，链路延迟可归因到段。
