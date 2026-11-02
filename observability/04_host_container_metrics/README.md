# 04 · 宿主与容器指标：两本账的来源与对齐

> 容器环境的资源观测有两本账：宿主层的 node-exporter 读的是 Linux VM 的 `/proc` 与 `/sys`；容器层的每容器 CPU/内存则要另找来源。本实验把两本账接进同一个 Prometheus，并用"同挂载点对照"与"docker stats 交叉验证"证明两边的数都对得上。OrbStack 环境专用注意：node-exporter 采的是 Linux VM，不是 macOS 宿主。

## Background

cAdvisor 是最常见的容器指标来源，但其独立镜像托管在 gcr.io——本机实测 HTTP 000 被墙拉不到。替代方案不需要任何新镜像：`docker stats` 的输出是权威的容器资源瞬时值，解析它写进 node-exporter 的 textfile 目录，容器指标就以同样的文本协议入库。

本实验同时建立一套**对照纪律**：指标采上来不算数，抽样与真实来源（VM 内的 `/proc`、`df`、`docker stats`）对得上才算数。三次对照全部真机实测。

## What

数据流两本账：账本一（宿主层）由 node-exporter 直读 VM 内核接口产生；账本二（容器层）由解析脚本从 `docker stats` 取数、写成 textfile 交给 node-exporter 代为暴露。两本账最终在 Prometheus 同屏可查。

![宿主与容器双账本架构图](images/host_container_ledger.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages，推送部署后可用）](https://yong-huang.github.io/hands-on-kubernetes/observability/04_host_container_metrics/images/host_container_ledger.html)
> （或本地打开 [`images/host_container_ledger.html`](images/host_container_ledger.html)）。

图中下方绕行的那条线就是账本二的路径：pyshop-api 的 stats 快照 → 解析脚本 → textfile 目录 → node-exporter 5 秒重读。对照节点在最右。

## When to Use

| 需求 | 方案 | 本实验验证 |
|:--|:--|:--|
| VM 层 load/内存/磁盘 | node-exporter 直采 | 三类抽样与 `/proc` 实际值对照 |
| 每容器 CPU/内存（docker 环境） | docker stats 解析→textfile | 与 `docker stats` 交叉验证误差 ≤10% |
| 每容器指标（K8s 环境） | kubelet 内置 cAdvisor | 实验 21（本机 K8s 侧补齐） |

何时不用本方案：已有 K8s 集群时容器指标应直接用 kubelet/cAdvisor（本方案是 docker-compose 环境的替代）；对容器精度有更高要求时考虑 eBPF 类采集器。

## Quick Start

前置：实验 01 已构建 pyshop-api 镜像；宿主 8000/9091 空闲。

```bash
./hostmetrics.sh all   # 起栈 → 宿主抽样对照 → stats 导出 → 交叉验证 → 无残留 → 入库断言 → 清场
```

宿主层三类抽样对照（输出节选）：

```text
--- ① 系统负载 node_load1 vs /proc/loadavg ---
node-exporter: 0.82 | /proc/loadavg: 0.82
    [ok] 差异 ≤0.3（滑动平均 + 抓取时延的合理容差）
--- ③ 磁盘可用 node_filesystem_avail_bytes vs df（同一挂载点）---
node-exporter: 24328888320 | df: 24328888320
    [ok] 相对差异 ≤5%（实测为逐字节相等）
```

容器层交叉验证与无残留（输出节选）：

```text
[内存] .prom: 35557212 B | docker stats: 35557212 B
    [ok] 误差 ≤10%
已写入 textfile/container_stats.prom（18 条序列）
    [ok] 已停容器不再出现（列表驱动生效）
docker_container_mem_used_bytes{name="node-exporter"} = 18087936
    [ok] 手写指标经 Prometheus 可查
```

诚实预期：CPU 的两采样点对照不设 10% 硬线（CPU 天然波动），只做量级校验；`all` 以清场结束。

## How It Works

### 宿主层对照纪律：同一来源才可比

node-exporter 挂载了 VM 的 `/proc`，`node_memory_MemAvailable_bytes` 与 VM 内 `awk '/MemAvailable/' /proc/meminfo` 读的是同一个内核变量。对照实测踩了三个坑：

① `/proc/meminfo` 单位是 kB，要先换算；② `node_load1` 是 1 分钟滑动平均，且 Prometheus 里是抓取周期前的样本，容差取绝对 0.3。

③ 磁盘对照必须**同一挂载点**——实测发现容器 overlay 层的 df（8.4GB）与 VM 数据盘序列（24.3GB）是两本账，对齐 `/var/lib/docker` 后逐字节相等。

### stats 导出的列表驱动写法

```bash
docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
```

以当前运行容器列表为准循环生成序列，写到 textfile 时**全量重写**——停掉的容器在下一次导出中自然消失。textfile 目录不会自动过期条目（与实验 05 的 pushgateway 同一个语义），"列表驱动重写"是唯一正确的清场方式。

### 单位换算是隐形失分点

`docker stats` 的 MemUsage 形如 `12.5MiB / 1.942GiB`，二进制单位（MiB/GiB）与十进制（MB/GB）混用会引入最多 7% 的假误差。解析脚本统一换算成字节后再比较，对照才是真的。

## Pitfalls & Q&A

### Q1：node-exporter 的数据是 macOS 的吗？

不是。OrbStack 的容器跑在一个 Linux VM 里，node-exporter 挂载的 `/proc` 是该 VM 的。监控目标是什么环境，就要在什么环境里跑采集器——这条边界在 macOS 开发机上是常见误解。

### Q2：为什么磁盘对照一开始差了 3 倍？

对照了不同挂载点：容器 overlay 层的 `df /host/root`（8.4GB，容器可写层的账）与 VM 数据盘 `/dev/vdb1`（24.3GB，真正的账）不是同一本。修正为同挂载点对照后逐字节相等。教训：磁盘对照先 `lsblk`/序列列表看清楚设备与挂载点，再比数字。

### Q3：stats 导出的 15 秒刷新怎么实现？

`hostmetrics.sh stats-export` 是单次快照导出；生产用法是 cron 或 systemd timer 每 15 秒调一次。刷新间隔决定了 textfile 指标的"新鲜度上限"——它没有时间戳，抓取端永远把它当最新值。

### Q4：textfile 写一半被抓走怎么办？

写一半的文件会被 node-exporter 读到残缺指标。标准写法是原子替换：写临时文件后 `mv` 覆盖（同目录 mv 是原子的）。本实验的 demo 文件内容短、风险低，生产脚本必须养成这个习惯。

### Q5：Prometheus 里查到的容器内存与 docker stats 差了一截？

两个原因叠加：采样时刻不同（textfile 是 15 秒前的快照）+ 单位换算错。先确认解析脚本用二进制单位换算，再确认两边读数的时间差不超过一个刷新周期。
