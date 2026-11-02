# 06 · PromQL 选择器与向量匹配：十道查询题的判分现场

> PromQL（Prometheus 查询语言）的一切查询都建立在两类值上：即时向量（instant vector——某个时刻的一组序列）与范围向量（range vector——一段时间内的样本窗）。本实验用十道查询题把选择器、标签匹配、rate/increase 函数、sum 聚合与 group_left 一对多连接全部过一遍，每道题都有自动判分。数据源是实验 01 的 pyshop-api 加一张手写的端点基准值表。

## Background

监控数据的查询语言和 SQL 最大的不同是"一切皆向量运算"：一次查询的产物不是表格，而是一组带标签的时间线样本，运算符在向量之间按标签匹配对齐。

标签匹配对不齐是新手查询报空结果的第一大原因。vector matching 提供了 on / ignoring / group_left / group_right 四种控制，其中 group_left（多对一）最常用也最容易写错。

本实验把这些知识点做成十道可自动判分的查询题——判分脚本就是验收，做错哪题补哪块。

## What

数据源两路：pyshop-api 的 5 条请求计数序列（按 endpoint×method×status 展开），与一张手写的端点基准值表（textfile 指标 `pyshop_endpoint_slo`，每个 endpoint 一条）。查询引擎在中间对两路做选择、聚合与连接。

![PromQL 十连测架构图](images/promql_quiz.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/06_promql_vector_matching/images/promql_quiz.html)
> （或本地打开 [`images/promql_quiz.html`](images/promql_quiz.html)）。

## When to Use

| 语法 | 回答的问题 | 对应题号 |
|:--|:--|:--|
| `名字{标签=值}` | 哪些序列存在、值是多少 | Q1-Q4 |
| `rate(名字[1m])` | 每秒变化速度（Counter 专用） | Q5 |
| `increase(名字[2m])` | 窗口内增量 | Q6 |
| `sum(...) / sum by (...)` | 全局与分组的聚合 | Q7-Q8 |
| `A / on(label) group_left B` | 多序列与一序列的按标签连接 | Q9-Q10 |

何时不用本实验的玩法：探索式临时查询用 Grafana Explore 更顺手（实验 16）；本实验的价值在"查询 + 断言"的自动化判分。

## Quick Start

前置：hey（`brew install hey`）；宿主 8000/9091 空闲。

```bash
./promql.sh all   # 起栈 + 基准表 → 两轮流量 → 十题判分 → 清场
```

判分现场（输出节选，11 项断言：Q8 拆主/子两断言）：

```text
[1] Q1 即时选择器（orders/slow/jobs/healthz/metrics 各 1 条） → 5 条序列（期望 5）
    [ok]
[6] increase 与 rate×120 的偏差序列数: 0（期望 0 = 恒等成立）
    [ok]
[8b] 分组数值（期望 5 = orders/slow/jobs/healthz/metrics）: 5
    [ok]
[9] Q9 group_left 一对多 join（请求序列 ÷ 端点基准） → 3 条序列
    [ok]
=====> [quiz] 结果: 11 项断言全部通过（10 题，Q8 含子断言）
```

诚实预期：Q9 只返回 3 条序列——基准值表只登记了 orders/slow/jobs 三个端点，/healthz 与 /metrics 的请求序列在 join 时因右侧无基准被丢弃（这正是 on() 的语义）。想看 4 条结果，往基准表补一行 /healthz 的基准值再重跑 quiz。

## How It Works

### increase 与 rate 的恒等关系

Prometheus 的定义保证：`increase(c[T]) ≡ rate(c[T]) × T（秒）`。

判分脚本用反向查询验证——`increase(...) - rate(...)*120 > 0.001` 的序列数必须为 0。恒等的代价是两者都带外推误差：窗口两端没有采样点时按窗口边界外推。

### group_left 一对多连接：谁在左谁在右

`pyshop_http_requests_total / on(endpoint) group_left pyshop_endpoint_slo`——左侧每个 endpoint 有多条序列（不同 method×status），右侧每个 endpoint 只有一条基准值。

group_left 的意思是"左侧多、右侧一"，结果保留左侧的全部标签维度。写反成 group_right 会得到空结果（右侧不是多的一方）。

### 基准值表为什么走 textfile

端点基准值（比如"orders 正常速率约 20/s"）是人工维护的参考数据，不是应用产生的。textfile collector 让它以最廉价的方式进入指标体系——一个 echo 就够了，且天然获得 endpoint 标签参与 join。

## Pitfalls & Q&A

### Q1：`count(...)` 查出来为什么只有 1 条序列？

count 是聚合函数：`count(sum by (endpoint)(...))` 返回**1 条**"值=分组数"的序列。想断言分组数，断言的是这条序列的**值**（判分脚本 Q8b），不是序列条数。

### Q2：查询结果为空，到底是没数据还是语法错？

先跑一个最宽松的同名选择器（不带标签过滤）确认序列存在，再加过滤条件逐层收紧。空结果最常见的三个原因：序列从未被创建（实验 02 的 rejected 教训）、标签值拼写不符、窗口内样本不足两个。

### Q3：`increase` 的值为什么带小数？

Counter 增量本身是整数，但 rate/increase 会在窗口两端做外推——样本间隔与窗口边界不对齐时按比例折算。断言时用容差（脚本 Q6 的阈值 0.001 对恒等式足够）。

### Q4：bash 判分脚本的变量后面跟了中文标点就报 unbound variable？

bash 会把非 ASCII 字节并入变量名：`$bad，` 里的全角逗号让 bash 找一个叫 `bad，` 的变量。规范是所有插值写 `${bad}`——花括号明确终止变量名。本系列脚本已全部按此书写。

### Q5：group_left 与 group_right 怎么记？

口诀：group_哪边，哪边是多的一方。`请求序列 / on(endpoint) group_left 基准表`——请求序列是多的一方，写 group_left。写反的典型症状是查询返回空或报错"many-to-many matching not allowed"。
