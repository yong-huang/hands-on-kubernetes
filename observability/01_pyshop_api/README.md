# 01 · pyshop-api：给业务装上四种指标仪表

> 本实验交付贯穿整个系列 30 个实验的被测对象（SUT，System Under Test——被监控的真实应用）：pyshop-api，一个约 210 行的 Python FastAPI 应用（Python 生态的主流 Web 框架）。它的任务只有一个：把 Prometheus 的四种指标类型各自落在业务上天然的观测点，让后续实验"有数据可观测"。

## Background

没有指标的应用只能靠登录机器看日志判断健康度：服务是否在处理请求、处理了多久、错误有多少，全都无法在进程外回答。

指标（metric）就是一个带名字、按时间反复采样的测量值——"每分钟处理了多少请求"就是一个典型指标。Prometheus 是采集并存储这类测量值的监控系统，方案是让应用自己暴露一份文本格式的指标快照，由监控端周期性读取（Pull 模型——监控端主动来拉，而不是应用往监控端推）。

Python 侧的官方客户端 prometheus_client 把暴露指标简化为三步：定义指标对象、在业务代码里更新它、挂一个 `/metrics` 端点输出全部时序。本实验只做打点工作，让数据先存在。

## What

pyshop-api 模拟一个小商店后端：下单、支付、后台任务三个业务动作，外加一个延迟注入端点供后续实验做分位数（quantile，把样本从小到大排序后处于某百分比位置的值，如 p95）验证。

四种指标类型各对应一种数据形状，心智模型一句话：**Counter 数次数、Gauge 看当下、Histogram 事后分组、Summary 进程内预结算**。

![pyshop-api 指标落点架构图](images/pyshop_metrics.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages）](https://yong-huang.github.io/hands-on-kubernetes/observability/01_pyshop_api/images/pyshop_metrics.html)
> （或本地打开 [`images/pyshop_metrics.html`](images/pyshop_metrics.html)）。

图中左侧是流量入口，中间件（对所有请求统一执行的一段框架代码）对所有请求记两笔：次数进 Counter、耗时进 Histogram。右侧三个业务端点各带一种专属指标，最终全部从 `/metrics` 文本端点暴露。

## When to Use

| 场景 | 用哪种指标 | 例子 |
|:--|:--|:--|
| 统计"发生过多少次" | Counter | 请求数、错误数、订单数 |
| 观测"此刻是多少" | Gauge | 队列深度、连接数、内存占用 |
| 事后按区间分析耗时分布 | Histogram | 接口延迟、任务耗时 |
| 进程内已知分位数、跨实例不需聚合 | Summary | 网关处理时长 |

何时不用 Prometheus 打点：一次性脚本的结果（用 pushgateway——批任务把指标推送给它的中转站，实验 05）；依赖外部系统状态的探测（用 blackbox-exporter——从外部探测服务可达性的组件，实验 03）。打点只适合"本进程能自己知道的数据"。

## Quick Start

前置：Python 3.13（本机已装）、hey 压测工具（`brew install hey`）。所有命令在 `observability/01_pyshop_api/` 目录执行。

```bash
./pyshop.sh all     # 装依赖 → 冒烟 → 起服务 → 制造流量 → 断言 → 清场
```

冒烟（smoke test——只验证最基本功能的快速测试）阶段 7 个测试全过：

```text
7 passed, 1 warning in 0.78s
```

压测与注入阶段，四类流量各自打出吞吐率（Requests/sec 为每秒请求数；输出节选）：

```text
orders  POST x100:   Requests/sec:	3410.1614
payments POST x10:   Requests/sec:	7.6189
slow    GET  x10 :   Requests/sec:	1.9936
jobs    POST x10 :   Requests/sec:	1915.3075
```

验收断言（对照 `docs/observability.md` 清单的验收标准；输出节选）：

```text
[1] /orders 请求计数增量: 0 -> 100 (delta=100)
    [ok] 增量与 hey -n 100 一致
[2] Histogram bucket 序列存在 [ok]
[2] Histogram sum 序列存在 [ok]
[2] Histogram count 序列存在 [ok]
[3] Summary _count 序列存在 [ok]（quantile 序列只有 Go 客户端有，见实验 07）
[4] pyshop_jobs_queue_depth 当前值: 0
    [ok]
=====> [verify] 全部断言通过 [ok]
```

诚实预期：断言 4 打印为 0——脚本在注入后等了 3 秒让任务跑完，队列深度回落是预期行为；想看到非零值，先 `./pyshop.sh serve` 起服务，手动 `curl -X POST localhost:8000/jobs` 后立刻查 `/metrics`。

## How It Works

### 中间件统一打点：为什么不在每个接口里写

请求次数与耗时属于"每个接口都需要"的横切关注点，写在 FastAPI 中间件里一次覆盖全部路由。每个请求结束时：耗时进 Histogram、计数进 Counter，标签取请求路径与方法。

```python
elapsed = time.perf_counter() - start
REQUEST_DURATION.labels(endpoint=endpoint).observe(elapsed)
HTTP_REQUESTS.labels(method=request.method, endpoint=endpoint, status=status).inc()
```

### Histogram 的桶：覆盖正常分布并留出慢请求空间

桶（bucket）是 Histogram 预设的耗时区间，每个样本按耗时落进对应区间计数——`_bucket` 序列记录"落在各区间的累计次数"。

本实验的桶边界 `(0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0)` 上限刻意放到 30 秒：`/slow?delay=` 的合法范围到 30 秒，慢请求必须落进最后一个桶才算被观测到。

桶粒度决定了实验 07 里 `histogram_quantile`（PromQL——Prometheus 查询语言——的分位数函数）的插值误差上限。

### Summary 的 Python 客户端限制：只有 count 和 sum

与 Go 客户端不同，prometheus_client 的 Summary **不支持 quantiles 参数**（构造函数签名里没有这个参数，传入直接 `TypeError`）。Python 应用要分位数序列只能用 Histogram。这条差异会在实验 07 展开成完整对照。

### 标签纪律：从第一行代码控制序列数量

标签（label）是时序的维度，基数（cardinality）指一个标签可取的不同值的个数——基数越大，产生的时序序列越多。

endpoint / method / status 都是固定小集合；把用户 ID 这类高基数值放进标签会让序列数随用户数线性爆炸（实验 22 与 26 会用真实数据演示）。这里从第一天就不埋这类隐患。

## Pitfalls & Q&A

### Q1：用了 hey 压测但 Counter 没涨？

按顺序排查三个原因：

- `hey` 默认发 GET，POST 要 `-m POST`（`-X` 是 curl 的参数，hey 不认）
- 指标序列在第一次请求前不存在，压测前的"基线值"要用 0 兜底
- exposition（客户端在 `/metrics` 暴露的文本格式）输出的是浮点（`100.0`），bash 算术比较前先去小数

### Q2：`pyshop_http_requests_total` 的标签顺序为什么是 endpoint 在 method 前？

prometheus_client 的文本输出按标签名字母序排列，与代码里定义的顺序无关。写 PromQL 或做文本匹配时必须按真实顺序。测试 `test_http_counter_middleware_counts_every_request` 就是这条知识的活文档。

### Q3：为什么 /orders 业务失败返回 200 而不是 400？

业务终态（rejected）也是有效事件，用 `pyshop_orders_total{status="rejected"}` 计数而不是抛 4xx。这样错误率是一条 PromQL 查询（实验 06），而 HTTP 状态码只反映传输层健康。两类失败分开观测，互不污染。

### Q4：上次 Ctrl-C 打断后 8000 端口还被占用？

`all` 流程被 Ctrl-C 打断时，清场步骤没有执行，uvicorn（运行 FastAPI 应用的服务器进程）还在。执行 `./pyshop.sh clean`——它会按 PID 文件与端口号两条路径兜底清理进程。

### Q5：怎么确认四种类型真的都能被外部消费？

需服务运行中（跑完 `all` 后先 `./pyshop.sh serve`）：`curl localhost:8000/metrics | grep '^pyshop_'`。

看到 `_total` 结尾的 Counter、`_bucket` 结尾的 Histogram 序列族、`_count`/`_sum` 的 Summary、无后缀的 Gauge 各至少一条，即完成四类型齐全验收。
