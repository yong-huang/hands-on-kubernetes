# 02 · Prometheus 抓取工程：file_sd 动态发现与 relabel 标签注入

> Prometheus（实验 07 起深度使用的时序数据库与监控系统）通过抓取（scrape，周期性读取目标暴露的 `/metrics`）获得数据。本实验配置这条抓取管线：静态目标、file_sd 动态发现、relabel 标签注入与 promtool 校验门禁，并用一次"运行中加副本"演示动态发现的生效速度。docker-compose 两容器，全本机。pyshop-api（实验 01 交付的被测应用）在此作为被抓对象装进容器。

## Background

抓取端配置写错的最典型后果不是报错，而是**安静地没数据**：目标地址拼错、标签没对上、超时比周期还长，Prometheus 都照常运行，只是 targets 页面（列出所有被抓取目标的 UI 页）里一片红。target 即一个被监控的服务端点，这里指 pyshop-api 的 `/metrics`。

promtool 是 Prometheus 镜像自带的配置校验器，语法错误在提交前拦截。但它只管语法——"抓不抓得到、标签对不对、动态目标多久生效"这些语义问题要靠本实验的验收脚本逐条断言。

## What

一条抓取管线的完整链路：配置文件声明目标与标签 → promtool 校验 → Prometheus 加载 → 周期 Pull 目标的 `/metrics` → 时序写入 TSDB（时间序列数据库，按时间戳存储每条指标序列的样本）→ 查询 API 可按标签过滤。

![Prometheus 抓取管线图](images/scrape_pipeline.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/02_prometheus_scraping/images/scrape_pipeline.html)
> （或本地打开 [`images/scrape_pipeline.html`](images/scrape_pipeline.html)）。

图中左列是配置与校验，中列是被抓目标（静态 + file_sd 动态两路），右侧 Prometheus 与两类验收断言。两条发现路径的差别见下方 How It Works。

## When to Use

| 发现方式 | 适用场景 | 本仓库对应实验 |
|:--|:--|:--|
| static_config | 目标固定、数量少 | 本实验静态槽位 |
| file_sd | 目标由脚本/编排动态产生 | 本实验动态演示 |
| kubernetes_sd / 服务发现集成 | 目标在 K8s 里自动出现 | 实验 20（kube-prometheus-stack） |

何时不用 Pull：短生命周期批任务的指标在抓取前就消失了，用 pushgateway 推送（实验 05）。

## Quick Start

前置：实验 01 已跑通（Dockerfile 在 `../01_pyshop_api/app/`，本实验直接复用构建）；docker 已启动；宿主机 8000 与 9091 端口空闲（实验 01 的 serve 还在跑则先 `../01_pyshop_api/pyshop.sh clean`）。

```bash
./prometheus.sh all   # promtool 校验 → compose 起栈 → 注流量 → 动态发现 → 断言 → 清场
```

promtool 门禁（语法错误在启动前拦截；输出节选）：

```text
SUCCESS: /w/prometheus.yml is valid prometheus config file syntax
```

动态发现演示——运行中把 pyshop-api-2 写进 file_sd 监听的 targets 文件并拉起容器（输出节选）：

```text
pyshop-api-2 已 up，耗时 6s（抓取周期 5s，≤2 周期即 ≤10s 内完成）
```

验收断言（对照系列学习清单的验收标准；输出节选）：

```text
[1] targets 健康: 3 3（up/总数）
    [ok] 全 up
[2] pyshop_orders_total{env="local"} 结果序列数: 1
    [ok] relabel 标签进入时序
[3] env=dynamic 目标数: 1
    [ok] file_sd 槽位标签生效
=====> [verify] 全部断言通过 [ok]
```

`all` 以清场结束（容器与网络删除、端口不再响应）。想保留现场观察：`./prometheus.sh up` 起一个不清场的栈，浏览器打开 `http://localhost:9091/targets`（UI 地址；**不是 9090**，原因见 Q1），排障后 `./prometheus.sh clean`。

抓取上来之后看什么？打开 `http://localhost:9091/graph`，把下表查询直接粘进执行框——每条都在本实验数据上实测过。先制造一点数据（两单，其中一单被拒）：

```bash
curl -X POST -d '{"amount": 10}' -H "Content-Type: application/json" localhost:8000/orders
curl -X POST -d '{"amount": -1}' -H "Content-Type: application/json" localhost:8000/orders   # 制造一单被拒
```

| 查询（粘进 /graph 执行框） | 回答的问题 | 实测结果 |
|:--|:--|:--|
| `pyshop_http_requests_total` | 到目前为止每个接口处理了多少请求 | 5 条序列，orders=105 |
| `rate(pyshop_http_requests_total[1m])` | 最近 1 分钟的每秒请求速率 | 0.2 次/秒 |
| `sum by (endpoint) (rate(pyshop_http_requests_total[1m]))` | 按接口聚合的速率（跨实例加总） | 3 条序列 |
| `pyshop_orders_total` | 下单结果分布 | ok=65 / rejected=1 两条序列 |
| `up{job="file-sd-demo"}` | 动态目标此刻是否在线 | 1=在线，0=掉线 |
| `pyshop_request_duration_seconds_bucket{le="+Inf"}` | 耗时直方图的桶分布 | 累计到最大桶的样本数 |

两个关键概念：Counter 是只增计数器，看"变化速度"必须包一层 `rate(...[1m])`；`{status="rejected"}` 是标签过滤器，没产生过拒绝单时该序列不存在（④ 的常见困惑）。系统学 PromQL 在实验 06-09。

诚实预期：首次 `up` 构建镜像约 1-2 分钟；动态演示的 6 秒依赖 `refresh_interval: 5s`（默认 5 分钟，已调快）。

## How It Works

### 抓取语义三要素：interval、timeout、honor_labels

`scrape_interval: 5s` 定义抓取频率；`scrape_timeout: 3s` 定义单次等待上限。

**timeout 必须小于 interval**，否则 promtool 直接拒绝配置。`honor_labels` 决定目标自带标签与 relabel 标签冲突时保留哪边，默认 false（以 Prometheus 侧为准）。

### relabel_configs：抓取前的标签加工流水线

relabel 规则作用于 target 维度，产出的标签写进该目标的所有时序。本实验用它注入 `env=local`（静态目标）与 `env=dynamic`（file_sd 目标），验收断言 2 证明标签真的进了时序——之后所有 PromQL（Prometheus 的查询语言）都能按 `env` 过滤：

```promql
pyshop_orders_total{env="local"}
```

### file_sd 为什么能"不重启加目标"

file_sd 让 Prometheus 监听一个目录，按 `refresh_interval` 扫描其中的 YAML/JSON 清单文件。目标变化只发生在发现层，抓取器热更新目标列表——脚本 `dynamic` 步骤改文件 + 拉容器，两个动作都不碰 Prometheus 进程。

### promtool 门禁：校验器从镜像里来

promtool 不需要本机安装：`docker run --rm --entrypoint promtool prom/prometheus check config ...`。

注意 `--entrypoint` 不能省——`prom/prometheus` 镜像的入口是 prometheus 本体，不覆盖时 promtool 会被当成 prometheus 的参数而报错。

## Pitfalls & Q&A

### Q1：Prometheus 起来了，但 `localhost:9090` 一直 404？

宿主机 9090 端口很可能被代理软件占用：Clash 的 external-controller（代理软件的管理 API）默认监听 `127.0.0.1:9090`，对未知路径返回 Go 风格的 404。

确认方法：`netstat -anv | grep 9090 | grep -i listen` 的最后一列是进程名。

排障线索："容器内 `wget localhost:9090/-/ready`（官方就绪端点）正常、宿主机同路径 404"——转发到了别的服务。本实验因此把宿主端口改为 **9091**（容器内仍是 9090）。

### Q2：promtool 报 WARNING: file does not exist for file_sd？

file_sd 的 glob（`targets/*.yml`）没匹配到文件时校验只警告、运行不失败：首次 `check` 前脚本种空清单占位，动态演示后 `local.yml` 保留现场，警告自然消失。

### Q3：file_sd 改了文件为什么没生效？

三个时间参数一起看：`refresh_interval`（扫描周期，默认 5 分钟，已调 5 秒）+ `scrape_interval`（首抓等一个周期）+ 查询窗口。动态目标从文件变更到可查询，理论下限约 1 个抓取周期，实测 6 秒。

### Q4：拉镜像报 EOF 或超时？

实测记录：docker.io 走镜像加速偶发 EOF 重试即过，`registry.k8s.io`/`quay.io`/`ghcr.io` 直连可达，`gcr.io` 被墙；`prom/prometheus:latest` 本机已缓存，`pyshop-api` 本地构建只需 pypi 可达。

### Q5：targets 页面里的 `http://pyshop-api-2:8000/metrics` 浏览器为什么打不开？

那是 docker 网络的内部 DNS 名，只在容器网络内可解析——macOS 宿主的 DNS 里没有它，浏览器必然打不开。这不是故障：targets 页的 health 列全 up 说明 Prometheus（在网络内）抓取成功，数据流从不经过浏览器。

三个姿势按需选用：

① 打开 `http://localhost:9091/graph` 直接查询 `pyshop_http_requests_total`（最推荐）。② 借同网络容器代为取证（镜像无 wget，用 python urllib）：

```bash
docker exec 02_prometheus_scraping-pyshop-api-1 python -c "import urllib.request;print(urllib.request.urlopen('http://pyshop-api-2:8000/metrics').read()[:200])"
```

③ 浏览器直达：compose 给它加 `"8001:8000"`——演示副本默认不发布，保持"内部目标"形态。

### Q6：怎么确认抓取真的成功而不是配置"看起来对"？

一切以 targets API 为准：`curl localhost:9091/api/v1/targets`（需栈在运行，用 `up` 而非 `all`）里每个目标有 `health: up/down` 字段与 `labels`。

配置工程的验收只有一句硬话——**API 里全 up，且按注入的标签能查到数据**。本实验的断言 1 和 2 就是干这个的。
