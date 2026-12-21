# 16 · Grafana 面板工程：provisioning 代码化 + API 可验收

## Background

"面板工程"最常见的交付方式是 UI 里手工拖拽——换环境重建、改一个查询要人肉同步、无法评审。本实验把面板当代码交付：数据源与仪表盘全量 provisioning（启动即加载，不进 UI），验收走 Grafana HTTP API——6 种面板类型、3 个链式变量的联动关系、数据源连通、查询真实返回，全部可自动断言。可验收的面板才算工程，否则只是截图。

## What

最小栈：pyshop-api + prometheus（9091）+ grafana（3000，11.1.0）+ 轻量流量发生器（让面板/变量有真实数据）。

| 断言段 | API | 教学断言 |
|---|---|---|
| panels | `GET /api/dashboards/uid/pyshop-panels` | 6 面板：timeseries/stat/gauge/bargauge/table/heatmap，每面板带数据源与查询 |
| vars | 同上 `templating.list` | 3 变量链式联动：method 的 query 引用 `$endpoint`，status 引用 `$endpoint+$method` |
| datasource | `GET /api/datasources/uid/prometheus` | provisioning 固定 uid，面板按 uid 引用 |
| live | `POST /api/ds/query` | 查询真实返回数据帧（`sum(up)` → 1） |

6 面板覆盖 Grafana 最常用的 6 种可视化形态；变量联动用 `label_values(...{endpoint=~"$endpoint"}, method)` 的链式 query——上一级选择收窄下一级可选值。

## When to Use

典型场景：仪表盘随代码仓库交付与评审；环境迁移（provisioning 文件即全部）；面板质量回归（改动后跑断言）。

何时不用：一次性探索性看图（UI 拖拽更快，导出 JSON 后再代码化）；告警规则测试（lab 12 的 promtool 单测）。

同类方案对比：Terraform grafana provider（适合多环境大规模管理）；本实验用 Grafana 原生 provisioning——零额外工具，文件即全部。

## Quick Start

```bash
./panels_check.sh all     # 全流程: up → panels → vars → datasource → live → clean
./panels_check.sh vars    # 只断言变量联动
```

成功判据：五段断言全 ok。UI 侧验证：浏览器开 http://localhost:3000（admin/admin），仪表盘 "16 · Grafana 面板工程" 已在 labs 文件夹。

诚实预期：traffic 发生器混入 404/405 让错误率/状态码变量有素材；可用率面板在无 5xx 时渲染空——这是公式语义（0/0），不是面板故障。

## How It Works

provisioning 加载链：`GF_PATHS_PROVISIONING` 指向目录 → datasources/prom.yml 建 uid=prometheus 的数据源 → dashboards/provider.yml 扫描 dashboards/ 目录加载 JSON → 面板与变量全部以 uid 引用数据源（字符串引用 name 会随改名断链）。Grafana 加载时按 schemaVersion 自动迁移旧格式 JSON——API 读回的是迁移后的结构。

变量联动的实现是 PromQL 的 `label_values(metric{filter}, label)` 查询：子变量的 query 里内嵌父变量占位符，父级变化触发子级选项刷新。`includeAll` + `=~"$endpoint"` 的搭配让全选（`$__all` → `.*`）也能通过 regex 匹配。

## Pitfalls & Q&A

### Q1：`POST /api/ds/query` 返回空帧？

时间字段 `from/to` 必须是 **epoch 毫秒字符串**——`"now-15m"` 是 Grafana 前端记法，API 静默解析失败返回空帧（HTTP 200！）。此外查询要带 `queryType: "instant"` 与 `instant: true`，否则按 range 语义解析。这是 API 自动化验收最常踩的静默失败。

### Q2：面板 JSON 里的 datasource 引用怎么写？

用 `{type: prometheus, uid: prometheus}`（provisioning 固定的 uid）。用 name 引用在改名后断链；用变量引用（`${DS_PROMETHEUS}`）则必须在 templating 里定义 datasource 变量——本实验固定数据源，直接 uid 最简。

### Q3：为什么变量 query 用 `=~"$endpoint"` 而不是 `="$endpoint"`？

变量 `includeAll` 打开后选中"All"时值为 `$__all`，只有 regex 匹配（`=~`）才能展开为通配（默认 `.*`）；精确匹配（`=`）在全选时一条都匹配不上。链式变量的 query 里对父级引用一律 `=~`。

### Q4：provisioning 加载失败但没有明显报错？

看 Grafana 容器日志的 provisioning 段：JSON 语法错/uid 冲突/路径错都只打 WARN 日志，Grafana 照常启动——"起了但没加载"。脚本的 `do_up` 显式轮询 `GET /api/dashboards/uid/<uid>` 直到 200，把加载失败从静默变成响亮报错。
