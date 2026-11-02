# 08 · 子查询与高级函数：四个函数各自的确定性验证

> predict_linear（线性外推）、offset（历史窗口偏移）、@ modifier（绝对时刻取值）、absent()（序列消失哨兵）；可摘除目标走 file_sd（基于文件的服务发现——Prometheus 监听清单文件的变化自动增删目标）——四个高级函数共享一个验收难点：怎么证明"查询结果是对的"而不是碰巧像。本实验给每个函数都设计了确定性输入：恒速磁盘模拟器、已知单数的突发流量、可摘除的 file_sd 目标。全栈 docker-compose 四容器。

## Background

基础查询（rate/sum）回答"现在怎么样"；高级函数回答"将来会怎样（predict_linear）、跟过去比如何（offset/@）、某个序列还在吗（absent）"。这三个问题恰恰是告警规则的主力语法——磁盘要满前告警、环比突增告警、目标消失告警。

验证它们的难点在构造**可控输入**：预测需要已知斜率、环比需要已知的历史值、absent 需要一个真能消失的目标。

本实验用恒速模拟器与 file_sd 摘除逐一解决。

## What

四个函数四个验证台，全部挂在一个 Prometheus 上：恒速磁盘模拟器喂 predict_linear；突发 100 单喂 offset 与 @；file_sd 的 blackbox 目标喂 absent。

![高级函数验证架构图](images/advanced_functions.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/08_subquery_advanced/images/advanced_functions.html)
> （或本地打开 [`images/advanced_functions.html`](images/advanced_functions.html)）。

左列三个输入源（模拟器、突发、可摘除目标），中间 Prometheus，右列四个函数各自的断言结果——每条断言都标注了实测数值。

## When to Use

| 函数 | 场景 | 本实验断言 |
|:--|:--|:--|
| predict_linear(v[t], 秒) | 磁盘要满、队列将积压的提前告警 | 误差 ≤10% |
| offset | 环比（跟 1 小时前比） | 突发后正增长可复算 |
| @ modifier | 一条查询里取多个时刻做对比 | 双时刻差值 ≈100 单 |
| absent() | 目标/序列消失哨兵（比 up=0 更敏感） | ≤2 评估周期返回 1 |

何时不用：predict_linear 对非线性增长（缓存清理、流量突降）会失真——它只会线性外推；absent 只能表达"整个序列没了"，"有值但异常"要用别的告警。

## Quick Start

前置：实验 01 镜像已构建；hey 已安装；宿主 8000/9091 空闲。全程约 4 分钟（predict 需要 2 分钟采样窗）。

```bash
./subquery.sh all   # 起栈+启动模拟器 → predict → offset/@ → absent → 清场
```

断言现场（输出节选）：

```text
[ok] 恒速场景下 predict_linear 是精确外推
increase[1m] 现值: 218.18 | offset 2m 前值: 0
    [ok] offset 环比正增长，可手工复算（突发 100 单）
@ modifier 单查询双时刻差值: 100（≥80 即突发全部入库，含可能的重试轮）
    [ok] @ modifier 双时刻拼接成立
    [ok] 12s 后 absent()==1（评估周期 5s，≤2 周期即 ≤10s+刷新 5s）
```

诚实预期：predict 的被预测对象是脚本自己写的恒速直线——真实磁盘的增速有台阶与尖刺，误差会显著大于本实验的 ≈0%；absent 的 12 秒由 file_sd 刷新（5s）+ 评估周期（5s）+ 抓取周期叠加而来。

## How It Works

### predict_linear：恒速输入下是精确外推

模拟器每 5 秒写一次 `pyshop_disk_usage_bytes = 10GB + 20MB/s × (now−T0)`。

predict_linear 在 [2m] 窗口内做最小二乘拟合并外推 600 秒——恒速输入下拟合斜率精确等于 20MB/s，预测值与公式外推值误差趋近 0。断言取"斜率公式算出的期望值"与查询值对比。

### absent 与静态目标的根本冲突

absent() 的语义是"这个选择器当前一条序列都匹配不到"。

静态配置的目标停掉后，Prometheus 仍持有目标定义，`up` 序列只会变成 0 而**不会消失**——absent 永远等不到。所以实验把 blackbox 挂在 file_sd 上：撤掉清单文件后目标从发现层移除，序列被标记 stale（过期失效，查询不再返回它），absent 才返回 1。

### @ modifier：一条查询里的时间旅行

`sum(pyshop_orders_total @ T2) - sum(pyshop_orders_total @ T0)`——T0/T1 是脚本记录的 epoch 秒。一条查询同时取两个绝对时刻的计数器值并做差，差值恰好等于两次取值之间发生的订单数（实测 ≈100）。

## Pitfalls & Q&A

### Q1：突发流量打了 100 单，increase 查出来却是 0？

OrbStack 的端口转发偶发抖动会吃掉整批 hey 请求。脚本的做法是"校验-重试闭环"：打完先查 `sum(pyshop_orders_total)` 的增量是否 ≥80，不足就重打一轮（最多三轮）。

### Q2：absent 对静态目标真的永远无效吗？

无效。up 序列会长期存在（值为 0）。要让 absent 语义成立，目标必须从发现层移除——file_sd 撤文件、kubernetes_sd 中 Pod 消失，都会让序列进入 stale 状态。

### Q3：absent 返回 1 的延迟由什么决定？

三级叠加：file_sd 刷新（5s，可配）+ 目标序列标记 stale + 一个评估周期（5s）。实测 12 秒。把它写进告警规则的 `for` 时要预留这个延迟。

### Q4：predict_linear 在真实磁盘上还准吗？

线性段内准。磁盘增长常带台阶（日志轮转、大文件删除）——台阶后旧斜率失效。生产用法是短窗口（10-30m）+ 只预测短未来（1-4h），并配 absent 式的"预测值越过阈值"告警。

### Q5：@ modifier 能用相对时间吗？

能。`@ start()` 与 `@ end()` 表示查询区间的两端，常与 subquery 组合。本实验用绝对 epoch 秒（脚本变量）更直观——两条路径等价。
