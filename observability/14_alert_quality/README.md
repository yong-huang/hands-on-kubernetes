# 14 · 告警质量治理：20 target 风暴收口 + 5 问 checklist

## Background

一条 `up == 0` 规则在 20 个 target 上就是 20 条潜在告警。没有治理时，一次网络抖动 = 值班群 20 条刷屏；真正的问题（根因）被派生告警淹没。lab 11 教了分组的"机制"，本实验量化它的"收益"：同一故障，收口前 5 封碎片通知，收口后 1 封完整通知——并把"什么告警值得存在"固化成 5 问 checklist。

## What

最小栈：20 个 nginx target（教学靶标，只需 up==1）+ prometheus（9091）+ alertmanager（9093）+ webhook mock（9094）。

| 阶段 | 配置 | 教学断言 |
|---|---|---|
| 风暴 | `group_by: ["..."]`（按全部标签） | 停 5 个 target → 5 条 TargetDown → **5 封独立通知**（每封 1 条碎片） |
| 收口 | `group_by: [alertname]` | 7 个 target down → **1 封完整通知**（7 条合并） |
| checklist | 5 问 | 每条告警上线前逐条过（脚本输出 + 本文 Q&A） |

20 个 target 用 YAML anchor 复用一个服务定义；nginx 挂载 stub 配置让 `/metrics` 返回合法 exposition（教学靶标只需要 up==1）。

## When to Use

典型场景：新告警规则上线前的质量评审；告警风暴复盘（哪些规则违反 5 问）；多环境告警模板的收口参数评审（group_by/抑制/静默三层是否闭环）。

何时不用：告警还没接入 Alertmanager（先跑 lab 11/12）；业务告警（PaymentsFailing 这类低频高价值告警不需要收口工程）。

同类方案对比：Alerta/kapacitor 自带降噪聚合（与 AM 的 group_by 等价）；本实验用 webhook mock 量化对比，任何通知渠道（邮件/IM）的收口逻辑相同。

## Quick Start

```bash
./storm_taming.sh all          # 全流程: up → storm(5封) → regroup(1封) → checklist → clean
./storm_taming.sh regroup      # 只跑收口段
```

成功判据：风暴段通知批次=5（每封 1 条碎片）；收口段批次=1 且批内 7 条全在；checklist 五问逐条输出。

诚实预期：收口断言依赖"第 7 个 target 的强制 flush"（见 Q4），网络抖动下 Prometheus→AM 的 POST 会分批迟到——脚本的到达驱动门控（`wait_active`）把渐进更新隔离在断言窗口外，保证跨环境可复现。

## How It Works

**风暴的数学**：`up == 0` 保留每条序列的 job/instance 标签 → N 个 target = N 条独立告警。收口第一层在 Alertmanager 的 route：`group_by: [alertname]` 把同名告警聚进同一 aggrGroup，`group_wait` 窗口内到达的合并为一封通知，后续到达触发"渐进更新"（新告警 join 绕过 repeat_interval 强制 flush，且 flush 必含组内全部成员）。

**收口的第二层在规则侧**：本实验的 TargetDown 走了 5 问里的第 3 问（症状类才 page）——根因类告警（如连接池满）应降级为 info 并用 `inhibit_rules` 挂到症状下，值班只看症状通知（lab 11 已演示抑制）。

## Pitfalls & Q&A

### Q1：`group_by: []` 是"不分组、每条一封"？

**错，且方向反了**。空列表 = 按空键分组 = 全部告警并成一个组（反而是一种极端收口）。真正的"每条告警独立成组"必须用特殊值 `group_by: ["..."]`（按全部标签分组）。实测：`[]` 时 5 条告警合并 1 封；`["..."]` 时 5 条告警 5 封。这对语义陷阱足以让一次"治理评审"得出完全相反的结论。

### Q2：nginx 靶标 up 恒为 0？

两个坑叠加：① Prometheus 默认抓 `/metrics`，裸 nginx 返回 404 → 抓取失败 → up=0；② 给 `/metrics` 用 `return 200 "..."` 后，响应 Content-Type 继承 nginx 全局 `default_type application/octet-stream`，**Prometheus 3.x 严格校验 exposition 类型**直接拒收。修法：server 块里 `default_type text/plain`，返回注释体（0 样本的合法 exposition）。

### Q3：切换 group_by 配置后，收口断言拿到 0 批？

分组"已通知"记忆（nflog）在 AM 内存里：`POST /-/reload` 只重载路由树、**保留 nflog**——同名分组 1h repeat_interval 内不重发。必须 `docker compose restart alertmanager`（清 nflog）。脚本还把 restart 排在 mock_reset 之前，避免清屏前后的批次竞态。

### Q4：收口断言为什么用"第 7 个 target 强制 flush"而不是等自然通知？

网络抖动下 Prometheus→AM 的重发 POST 会分批迟到，每次新到达都触发一次渐进更新 flush（实测 1→3→6→7 是分组的**正确语义**——滚动故障中的增量更新）。若等自然通知，断言拿不到"单一批次含全部"。设计：`wait_active 6` 门控"全部进组"（期间渐进批次全部落在随后被清掉的窗口）→ `mock_reset` → 停第 7 个 target → 新告警 join 的强制 flush 必含组内全部成员 → 恒为 1 批 × 7。

### Q5：5 问 checklist 怎么用？

每条告警上线前逐条过，任何一问答不上就降级或删除：
1. **能行动吗**——收到的人当下有明确动作；否则降级为仪表盘/工单
2. **有 runbook 吗**——`annotations.runbook_url` 可达且步骤可执行；无 runbook 不上 page
3. **症状还是原因**——对用户可见的症状才 page；原因类降 info + inhibit 挂到症状下
4. **阈值有依据吗**——能写出"为什么是这个数"（SLO/容量推导）
5. **通知收口了吗**——分组/抑制/静默三层过后，风暴时通知数有上限（本实验实测 7→1）
