# 19 · 三层下钻全景页：overview → service → instance

## Background

排障时的真实路径是一条漏斗：先看全景（哪个端点异常）→ 下钻到服务（该端点哪种方法慢）→ 下钻到实例（哪台实例坏）。三张独立仪表盘如果不打通，值班要在页面间手动复制标签值。Grafana 的 data link + 变量传参把漏斗变成三次点击，本实验把"链路是否真的能传参"做成 API 断言。

## What

栈与 16 同构，provisioning 三个仪表盘（uid：overview / service-dash / instance-dash）：

| 层 | 内容 | 下钻手段 |
|---|---|---|
| overview | 各端点速率 + 存活实例 | 面板 data link → `/d/service-dash?var-endpoint=${__field.labels.endpoint}` |
| service | 该端点各方法速率 + P99（变量 endpoint/method） | data link → `/d/instance-dash?var-endpoint=$endpoint&var-instance=${__field.labels.instance}` |
| instance | 该实例存活 + 错误率（变量 endpoint/instance） | 终点层 |

断言三要素：① overview 的 data link URL 模板含 `/d/service-dash` 与 `${__field.labels.endpoint}`；② service 的 link 同时携带 `${__field.labels.instance}` 与上层变量 `var-endpoint=$endpoint`；③ 两张目标页的子变量 query 均引用 `$endpoint`（label_values 链式）。

## When to Use

典型场景：多团队共用监控的导航规范（全景页进、详情页修）；故障演练路径标准化（同一入口点三次点击到根因面板）。

何时不用：单层小仪表盘（无下钻需求）；跨数据源跳转（要走 Grafana 的 external link 或 onCall 工单链接，不是本实验的 data link）。

同类方案对比：面板 data link（本实验，标签级传参，最细）；仪表盘 link（右上角，页面级）；navigation/predictive 变量（Grafana 11 的 explore logs 联动——同原理的更重形态）。

## Quick Start

```bash
./drill_check.sh all     # 全流程: up → links → clean
./drill_check.sh links   # 只跑链路断言（需先 up）
```

成功判据：三个 uid 全部 provisioned；两条 data link 的 URL 模板含正确的目标 uid 与标签占位符；子变量 query 引用父级。

诚实预期：断言校验的是"链接模板与变量链是否正确"（API 层）；点击跳转后的实际渲染在 UI 层完成，`from/to` 占位符会把当前时间窗带过去。

## How It Works

data link 挂在 `fieldConfig.defaults.links`，URL 里用 Grafana 占位符取运行时上下文：`${__field.labels.endpoint}` 取当前序列的标签值，`${__from}/${__to}` 取当前时间窗，`$endpoint`（已选变量）直接展开。目标页用同名变量接收——下钻的本质是"把当前上下文序列化进 URL，让目标页反序列化回查询条件"。

## Pitfalls & Q&A

### Q1：链接跳过去目标页变量是空的？

占位符写错是最常见原因：`${__field.labels.endpoint}` 在 fieldConfig 层可用；`${__value}` 只在行级/值级链接（每行一个值）可用。另外目标页变量名必须与 URL 参数名严格一致（`var-endpoint` ↔ 变量 `endpoint`），大小写敏感。

### Q2：全选（All）时下钻传了什么？

变量值为 `$__all`，URL 里 `var-endpoint=$endpoint` 展开成 `var-endpoint=$__all`——目标页变量也是 includeAll 的话正常回落到"全部"。若想只对具体标签值展示链接，用 data link 的条件（Grafana 11 的 link 支持按字段值隐藏）——本实验保持恒展示，教学最小化。

### Q3：为什么 instance 层还要带 endpoint 变量？

instance 标签在多服务环境不唯一（两套服务可能有同名实例名）；带上 endpoint 把实例过滤锁死在当前服务上下文里。下钻链的每一层都应该只收窄、不放宽——漏斗语义。
