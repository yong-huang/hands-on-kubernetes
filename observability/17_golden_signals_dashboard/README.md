# 17 · 黄金四信号仪表盘：字典一致性 + 事件时间轴

## Background

黄金四信号（流量/错误/延迟/饱和）是 Google SRE 给"看什么"的答案，但仪表盘治理经常败在两件事上：面板里随手引用未登记的指标（基数失控、口径漂移），以及故障复盘时时间轴上没有人类事件（发布/回滚/扩容），只有曲线没有因果。本实验把两者都做成可断言的工程约束：**面板引用的指标必须全部在字典白名单内（diff=0）**，**事件必须能通过 API 写入面板时间轴**。

## What

最小栈与 lab 16 同构（pyshop + prometheus + traffic + grafana 3000），仪表盘换成四信号版。

| 断言段 | API | 教学断言 |
|---|---|---|
| signals | `GET /api/dashboards/uid/golden-signals` | 4 面板标题含【流量】【错误】【延迟】【饱和】，各带信号语义 description |
| dictionary | 面板 expr 提取 vs `configs/metric_dictionary.yml` | **diff=0**：面板引用指标全部在白名单内 |
| annotation | `POST/GET /api/annotations` | 事件（发布 v1.2.3）写入面板时间轴并按 tag 检索命中 |
| live | `POST /api/ds/query` | 四条信号查询逐条可执行 |

字典格式（与 lab 10 同源）：`metrics: {指标名: {signal: traffic|latency|saturation|exporter}}`——signal 标注让"每个指标为哪个信号服务"可追溯。

## When to Use

典型场景：仪表盘准入评审（新面板引用未登记指标即打回）；SRE 值班页标准布局评审；故障复盘前给时间轴补事件（部署/回滚/扩容）。

何时不用：探索性看图（先 UI 再代码化）；单指标临时验证（lab 16 的方式更快）。

同类方案对比：企业级方案用 Grafana 的 dashboard linter / Terraform 约束；本实验用"提取→白名单 diff"的最小实现，20 行内可移植。

## Quick Start

```bash
./golden_check.sh all          # 全流程: up → signals → dictionary → annotation → live → clean
./golden_check.sh dictionary   # 只跑字典一致性
```

成功判据：五段断言全 ok；字典 diff 输出 `[]`；annotation 按 tag 检索命中刚写入的 id。

诚实预期：饱和面板映射为"支付失败堆积"（教学映射——真实的饱和是队列深度/资源水位）；traffic 未产生失败支付时该面板为空曲线。

## How It Works

字典一致性的实现是三步：提取面板全部 expr → 预处理（剥掉 label 值字符串 `"failed"` 与区间选择器 `[5m]`——它们的 token 不是指标名）→ 减去 PromQL 函数/标签名集合，剩下的裸标识符即"面板引用指标"，与字典求差集。**diff 非空 = 有指标未登记 = 面板打回**，治理口径从口头约定变成 CI 可跑的断言。

annotation 是 Grafana 的通用事件层：任何外部系统（CI/CD、工单、故障平台）POST 一条带时间戳与 tag 的事件，四信号面板的时间轴上就多一条参考线——曲线异常与人类动作（发布）的因果对齐靠它。

## Pitfalls & Q&A

### Q1：字典 diff 报出 `failed`、`m` 这种"指标"？

token 提取的前置清洗没做：`status="failed"` 的 `failed` 是 label 值，`[5m]` 的 `m` 是区间单位——直接分词都会误报。先 `re.sub(r'"[^"]*"', ...)` 剥引号串、`re.sub(r'\[[^\]]*\]', ...)` 剥区间选择器，再提取标识符。白名单检查器的假阳性会让治理规则本身失去公信力。

### Q2：`GET /api/annotations` 解析炸了？

它返回**裸数组**（不是 `{annotations: [...]}` 包装）——与 lab 13 mailpit 的形状差异同款陷阱：Grafana 不同端点的包装风格不统一，解析前按"字典 or 数组"双形态兜底。

### Q3：四信号为什么没有"资源水位"面板？

饱和信号的定义是"资源的拥挤程度"（队列深度、连接池水位、GC 暂停占比），教学栈里最接近的可观测映射是支付失败堆积（积压语义）。生产仪表盘里饱和面板应指向 `queue_depth`/`pool_utilization` 类指标——且按本实验的规矩：先登记进字典，再上面板。

### Q4：annotation 刷新周期？

Grafana 面板默认每 5s 重查 annotations——POST 后 UI 上可能要等下一个刷新周期才出现参考线。API 层（本实验断言的层面）写入即可检索，无刷新语义。
