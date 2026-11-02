# 05 · pushgateway 语义：中转站不是消息队列

> 批任务跑完就退出，Pull 抓取永远来不及——pushgateway 是为这个场景生的中转站。但它的语义布满陷阱：指标推送后**永驻不消失**（本机实测：latest 版没有任何 TTL 旗标，"自动过期"是想当然）、失败必须显式推 0、DELETE 清理必须带完整分组路径。本实验用成功/失败双路径与删除对照把这三件事钉死。

## Background

Pull 模型的盲区是短生命周期任务：cron 脚本跑 30 秒就退出，抓取器可能整晚都没碰到它一次。pushgateway 的答案是让任务在退出前把指标**推**（POST）到中转站，中转站代替已死的任务暴露指标。

代价是语义反转：Pull 的指标"抓不到=服务挂了"，pushgateway 的指标"在=最后一次推送的结果"。任务死活与指标存在性脱钩，读的人和写的人都要重新理解"这个数是什么时候的"。

## What

数据流：批任务 set 指标 → push（POST）→ pushgateway 暂存 → 任何人可读。清理不走自动过期，只有两条路：同 job 与分组键（grouping key——job 之下附加的一组标签，用来区分同一作业的不同任务）的新值覆盖，或 DELETE API 定向删除。

![pushgateway 语义架构图](images/push_semantics.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/05_pushgateway/images/push_semantics.html)
> （或本地打开 [`images/push_semantics.html`](images/push_semantics.html)）。

图中从左到右是推送链路，右下角是本实验实测最容易翻车的 DELETE 路径。上方两张卡片是全部使用纪律与反面清单。

## When to Use

| 场景 | 是否用 pushgateway | 原因 |
|:--|:--|:--|
| cron 批任务的结果指标 | ✅ | 任务结束即退出，Pull 来不及 |
| 服务滚动发布的中间态 | ❌ | Pull 抓得到，且 pushgateway 是单点 |
| 多实例分布式计数聚合 | ❌ | 它只做按 job+分组的覆盖存储，不做聚合计算 |
| 常驻服务健康指标 | ❌ | 常驻服务该被 Pull（实验 02） |

## Quick Start

前置：Docker 已启动（`docker compose up` 是第一步命令的实际依赖）；实验 01 的 venv 已就绪（batch_job.py 复用其 prometheus_client，缺了脚本会自动创建）；宿主 9093 空闲。

```bash
./pushgateway.sh all   # 起栈 → 成功路径 → 失败路径 → 删除对照 → 汇总断言 → 清场
```

成功与失败路径（输出节选）：

```text
=====> [success-demo] 成功路径：success=1，退出码 0
已推送: success=1 duration=1.01s
退出码: 0
[ok] pushgateway 中 success=1 在场
=====> [fail-demo] 失败路径：显式推 success=0，退出码非 0
已推送: success=0 duration=0.31s
退出码: 1
[ok] 失败终态已显式入库（不会被人误读成还在跑）
```

删除对照（本实验的核心教学点；输出节选）：

```text
等 15s 再查——pushgateway 不会自动过期（与消息队列的本质区别）:
    [ok] 15s 后仍在场（预期行为）
DELETE 分组路径（⚠️ 实测：job 级路径对带 grouping_key 的组是 no-op，/
          必须带完整 key 段 /task/nightly-report 才真删）:
    DELETE 响应码: 202（202=受理，删除是异步的，等 2s 再断言）
    [ok] 删除后已消失
=====> [verify] 全部断言通过 [ok]（清理对照演示见 delete-demo）
```

诚实预期：`all` 以清场结束；实测 latest 版 pushgateway **没有 TTL 旗标**（设计如此：清理责任在使用方，不存在自动过期）。

## How It Works

### 先 set 后 push：顺序就是语义

push_to_gateway 把 registry（本地指标收集器，push 前先往里 set 值）当前值序列化后 POST 到 `/metrics/job/<job>/<分组标签路径>`。set 放在 push 之后等于推了个空值——这是所有 pushgateway 教程都不厌其烦强调的第一条。

### 失败路径必须显式推 0

任务崩溃退出时 push 代码根本没执行，pushgateway 里留着的仍是**上一次成功**的 success=1。读的人会把"最后一次成功"理解成"一切正常"。所以失败处理器的责任是：捕获异常 → 推 success=0 → 以非零退出码退出。三件事缺一不可。

### DELETE 的分组路径：必须带完整 grouping key

```bash
curl -X DELETE http://localhost:9093/metrics/job/pyshop-batch            # 实测 no-op！
curl -X DELETE http://localhost:9093/metrics/job/pyshop-batch/task/nightly-report   # ✅ 202
```

实测结论：任务用了 grouping_key（`task=nightly-report`）后，job 级 DELETE 返回 202 但**不删除**带 key 的组；必须带完整 key 段。删除是异步的（202 = 受理），断言消失前要等一拍。

## Pitfalls & Q&A

### Q1：pushgateway 的指标会自动过期吗？

不会（本机实测：latest 版无 TTL 旗标，推送 15 秒后原样在场）。官方立场是清理责任在使用方。两条清理路径：同 key 新值覆盖、DELETE API。永远在场的旧值是最大的语义陷阱——告警和面板都要意识到自己读的是"最后一次推送"。

### Q2：为什么我的失败任务在告警系统里"看起来是成功的"？

失败路径没有推 success=0 就退出了。pushgateway 不知道任务崩了——它只会忠实地展示最后一次收到的东西。修复：异常处理器里补推，退出码非零（本实验 fail-demo 的完整示范）。

### Q3：多个任务实例推同一个 job 会怎样？

同 job+同 grouping key 是覆盖；不同 grouping key 是并存（`/metrics` 里各自一条序列）。设计分组键时要回答"哪些实例的最新值应该互相覆盖、哪些应该并列"——这决定告警的聚合维度。

### Q4：pushgateway 高可用怎么办？

不建议。它是单点设计（持久化也只落本盘），官方文档明确不推荐多实例负载均衡。对可靠性要求高的批任务，把结果写数据库、用普通 exporter 暴露更稳。pushgateway 定位是低价值易重建的批任务指标中转。

### Q5：怎么验证推送真的成功了？

两级验证：pushgateway 自身 `/metrics`（文本里 grep 序列名，本实验脚本的做法）+ Prometheus 抓取 pushgateway 后的查询。只验第一级时注意 grep 用 `grep -F` 固定串匹配——标签顺序按字母序排列的规则（实验 01 Q2）同样适用于这里。
