# 18 · 面板即代码：重建幂等 + UI 态生死对照

## Background

仪表盘交付的两种哲学：UI 手工搭（改完即真相，环境迁移靠导出导入）vs 面板即代码（provisioning 文件是唯一真相源）。后者的一切价值都归结为一个可测性质：**删卷重建后，代码态哈希不变；UI 态产物消失**。本实验用规范哈希（JSON 排序键后 sha256）把这个性质变成断言，顺带实测了 Grafana 对 provisioned 仪表盘的原生写保护——保护强度超出预期。

## What

栈与 lab 16 同构（pyshop + prometheus + traffic + grafana + 命名数据卷 `grafana-data`），仪表盘沿用 6 面板 JSON。

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| rebuild | 整栈 down -v 重建，前后哈希对比 | 哈希不变——provisioning 幂等 |
| drift | API 保存 provisioned 仪表盘 + API 建 UI 态仪表盘 | ① 保存被 **HTTP 400 拒绝**（ProvisionedDashboardGuard）② UI 态 uid=ui-drift 创建成功 |
| heal | 只删 grafana 命名卷重建 | 代码态哈希回归基准 **且** UI 态仪表盘 404（删卷即逝） |

哈希取 `GET /api/dashboards/uid` 的 dashboard 对象做 `json.dumps(sort_keys=True)` 后 sha256 前 16 位——与键序无关，只认内容。

## When to Use

典型场景：仪表盘改动进 Git 后的回归验证；环境迁移验收（新集群起栈即得同一批面板）；治理"UI 上能不能随手改"的团队约定（provisioning 打开即天然锁定）。

何时不用：探索期（provisioning 的写保护会挡住 UI 试验——探索完导出 JSON 入库再打开）；单人玩具栈（约定无意义时）。

同类方案对比：Terraform grafana provider 声明式管仪表盘（多环境更强）；本实验用原生 provisioning——零工具链，容器重启即验证。

## Quick Start

```bash
./dash_as_code.sh all     # 全流程: up → rebuild → drift → heal → clean
./dash_as_code.sh heal    # 只跑回归段（需先跑过 up）
```

成功判据：rebuild 哈希不变；provisioned 保存被 400 拒；heal 后代码态哈希回归且 ui-drift 404。

诚实预期：哈希覆盖的是仪表盘 JSON 内容本身；面板数据的加载状态、annotation 等运行时产物不参与哈希。

## How It Works

provisioning 是单向管线：启动时文件 → 内存态 + sqlite 写入；文件永远重新压过数据库（同一 uid 下文件版本即权威）。命名卷 `grafana-data` 承载 sqlite——**删卷 = 抹掉全部 UI/API 产物**，而文件还在挂载目录里，重建即还原。这就是"代码态唯一真相源"的机制基础：真相在只读挂载的文件里，状态在可删的卷里。

## Pitfalls & Q&A

### Q1：想通过 API 改 provisioned 仪表盘，被 400 打脸？

Grafana 的 ProvisionedDashboardGuard 会拒绝任何对 provisioned 资源的 API/UI 保存（连 admin 也不行）。这不是 bug 是设计：provisioned 资源的写路径只有 provisioning 文件。要改就改文件然后重启/reload Grafana。比"哈希回归"更硬的保证——写路径直接封死。

### Q2：UI 建的仪表盘会保留吗？

会——存在 `grafana-data` 卷里，重启容器都在；但**删卷就没了**（本实验 heal 段实测 ui-drift 变 404）。所以 UI 产物不是交付物：要保留就导出 JSON 入库，走 provisioning。团队约定因此可以用一句话讲清：UI 只用来探索，探索完导出入库。

### Q3：哈希为什么要排序键？

Grafana API 返回的 JSON 键序在版本间会变化，直接 sha256 原文会因无关重排误报漂移。`json.dumps(d, sort_keys=True)` 规范化后哈希只对内容敏感。规范哈希是所有"结构等价"断言的通用前置。

### Q4：删卷会不会把 prometheus 数据也删了？

`docker volume rm` 只删目标卷；`down -v` 删本 compose 项目全部卷（含 prometheus TSDB）——本实验数据无状态，无所谓。生产栈里"重置 Grafana"应只 rm grafana 专属卷。
