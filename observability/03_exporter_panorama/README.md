# 03 · Exporter 全景：六路抓取的翻译官布局

> 本实验把四类 exporter 一次编入抓取网，并验证 textfile collector——会 echo 就能贡献指标的自定义通道。docker-compose 八容器，全本机，零云依赖。

## Background

Prometheus 只会读 `/metrics`，而 PostgreSQL 不会自己说 B-tree 膨胀了多少、操作系统不会自己报告 load average。

exporter（翻译官）填补这一层：它懂目标系统的内部接口，把状态翻译成 exposition 文本（Prometheus 约定的纯文本指标格式，一行一条 `名称{标签} 值`）供抓取。

另一类观测问题是"服务自己说健康但外面访问不到"——这类可达性要用黑盒探针从外部验证。blackbox-exporter 接受"去探测这个 URL"的指令，把探测结果（成功与否、耗时）变成指标。

## What

六路抓取拓扑：一路业务指标（实验 01 的 pyshop-api）+ 四路翻译官 + 一路自监控，全部汇入 Prometheus。每种 exporter 的接入差异只在端口与配置，抓取模式完全一致。

![Exporter 全景架构图](images/exporter_panorama.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/03_exporter_panorama/images/exporter_panorama.html)
> （或本地打开 [`images/exporter_panorama.html`](images/exporter_panorama.html)）。

图中左列三类来源（业务、宿主、探针），prometheus 居中抓取，右侧 targets（每个被 Prometheus 抓取的端点）断言。blackbox 与 pyshop 之间的探测关系标注在探针器 sublabel 中，机制详见下方 How It Works。

## When to Use

| 需求 | 用哪个 | 关键产物 |
|:--|:--|:--|
| 操作系统层指标（load/内存/磁盘） | node-exporter | `node_*` 序列 |
| 服务外部可达性 | blackbox-exporter | `probe_success` / `probe_duration_seconds` |
| PostgreSQL 内部状态 | postgres-exporter | `pg_*` 序列 |
| Redis 内部状态 | redis_exporter | `redis_*` 序列 |
| 脚本自定义业务指标（无 SDK 场景） | node-exporter 的 textfile collector | 任意自命名 gauge |

何时不需要 exporter：应用能自己挂 SDK 时直接打点（实验 01）——多一层翻译官就多一层部署与版本维护成本。

## Quick Start

前置：实验 01 已构建过 pyshop-api 镜像；`redis:7-alpine` 与 `postgres:16-alpine` 本机已有；宿主 9091 空闲（9090 被 Clash 占用，见实验 02 Q1）。

```bash
./exporter.sh all   # promtool 校验 → 起全家桶 → textfile 演示 → 断言 → 清场
```

textfile 演示——手写一个 `.prom` 文件投进 node-exporter 的监听目录（输出节选）：

```text
=====> [textfile] 手写 .prom 文件 → node-exporter 自动吸收 → 变成时序
已写入 configs/textfile/pyshop_shop_demo.prom，等一个抓取周期
```

验收断言（对照系列学习清单；输出节选）：

```text
[1] targets 健康: 6 6（up/总数）
    [ok] 全 up
[2] probe_success==1 序列数: 1
    [ok] 探针成功
[3] pg_ 指标序列数: 511
    [ok] ≥10 条
[4] textfile 自定义指标可查询: 1
    [ok] 手写 .prom 已成时序
=====> [verify] 全部断言通过 [ok]
```

诚实预期：pg 序列数（511）随 postgres 版本与自监控范围变化，数量级稳定在数百；`all` 以清场结束，排障时用 `./exporter.sh up` 保留现场。

## How It Works

### textfile collector：零 SDK 门槛的自定义通道

node-exporter 加 `--collector.textfile.directory` 参数后，会周期性读取目录里的 `*.prom` 文件并合并进自己的 `/metrics`。任何能写文件的脚本（cron、备份任务、硬件巡检）都获得了同等的指标输出能力：

```text
# TYPE pyshop_shop_demo_value gauge
pyshop_shop_demo_value{source="handwritten"} 42
```
（节选；文件首行还有一行 `# HELP` 说明注释）

写法纪律：文件原子替换（先写临时文件再 mv），避免抓取读到半截。

指标过期要靠脚本自己删条目——目录里的旧文件不会自动消失（与实验 05 的 pushgateway 同一个坑）。

### blackbox 的三段 relabel：一次抓取，探的是别人

blackbox 任务的标准配置里有三段 relabel：把抓取地址参数化成被探测 URL、把 `instance` 标签改写为被探测地址（时序归属（每条序列——一条条带标签的时间线——记在谁名下）正确）、最后把真正的抓取目标改写为探针器本体。

于是 `probe_success{instance="http://pyshop-api:8000/healthz"}` 语义完整——每条探针时序都自带"我探的是谁"。

### 翻译官的部署形态：sidecar 还是独立部署

本实验把 postgres-exporter 与数据库放同一个 compose 网络，靠容器 DNS 寻址。生产里翻译官通常紧邻目标部署（同一 Pod 或同机），凭据通过环境变量或挂载配置注入——本实验用 `DATA_SOURCE_NAME` 直连演示，真实环境应改用 secret 注入。

## Pitfalls & Q&A

### Q1：八个容器里谁最常"看着活着其实没接入"？

postgres-exporter：它连不上数据库时自身照常运行，只是 `/metrics` 里没有 `pg_` 序列。验收必须查序列数量而不是容器状态——断言 3 的 `≥10 条` 就是干这个的。

### Q2：blackbox 探测失败，怎么区分"服务挂了"和"探针器配错了"？

`probe_success=0` 时看同一目标的 `probe_duration_seconds` 是否存在与 blackbox 自身日志。

两类故障的区分：探针器配错（比如 module 名不存在）时连 `probe_success` 都不会产出；服务挂了则 `probe_success=0` 且 `probe_http_status_code` 有值。

### Q3：textfile 里的旧指标为什么不消失？

textfile collector 只读文件当前内容，不做时间语义——文件里写了什么就暴露什么。任务侧的纪律是"每次全量重写文件"，停掉的检查项自然从下次重写中消失（实验 04 的列表驱动就是这种写法）。

### Q4：六个 job 的抓取周期都要 5 秒吗？

演示环境调快便于观察；生产的默认 30s-60s 更合理。周期越短对被观测方压力越大（blackbox 探针尤其如此，每次抓取都是一次真实 HTTP 请求），按指标变化速度分级配置。

### Q5：怎么新增一个被探测目标？

blackbox 任务支持 file_sd：把探测目标清单放进一个被监听的目录文件，动态增删（机制与实验 02 的 file_sd 相同）。本实验用 static_configs 保持简单，扩展姿势与实验 02 完全一致。
