# 24 · 长期存储 remote_write：双写一致 + 队列健康

## Background

长期存储的标准入口是 remote_write——抓取与存储解耦，样本带原始时间戳推给远端。本实验用双 Prometheus 验证它的三个核心性质：**队列健康**（持续流入、零失败）、**双写一致**（同一序列主/远端值对齐——remote_write 保留原始时间戳与值）、**retention 可审计**。

⚠️ 方案降级实录：原计划 VictoriaMetrics 作远端——镜像三轮拉取全部失败（registry 网络僵死）。改用第二台 Prometheus 开 `--web.enable-remote-write-receiver` 作接收端——**remote_write 语义完全一致**（该接收端是官方实现），只是长期存储能力（降采样/压缩比）不是本实验断言口径。VM 可得后仅改 compose 一行。

## What

栈：synth（恒定计数器源）+ prom-primary（9091，抓取 + remote_write）+ prom-remote（9092，接收端）。

| 断言段 | 查询 | 教学断言 |
|---|---|---|
| queue | `sum(prometheus_remote_storage_samples_in_total)` 前后差分 + failed_total | 15s 内持续流入（728→3096），failed=0 |
| reconcile | 主/远端 `max(synth_remote_counter)` 对齐 | 值差 ≤2 个步进（实测 0） |
| retention | `/api/v1/status/flags` | retention flag 可审计（1d）+ block 切削口径说明 |

## When to Use

典型场景：remote_write 目标改造（换远端/调队列参数）后的回归验证；采集与存储分离的容量规划（队列指标是容量公式的输入）；接收端升级时的双写一致性检查。

何时不用：单机自包含监控（无远端）；需要 exemplar 远传（需另行开启 exemplar remote_write 特性）。

## Quick Start

```bash
./remote_check.sh all    # 全流程: up → queue → reconcile → retention → clean
./remote_check.sh reconcile  # 只跑双写一致
```

成功判据：队列持续流入且 failed=0；双写值差 ≤2 步进；retention flag 可查。

诚实预期：TSDB retention 按 block 生效（每 2h 切削）——教学时窗内观测不到删除行为，断言止于"配置可查 + 机制说明"；VM 版本的降采样/去重语义未覆盖。

## How It Works

remote_write 的数据通路：抓取 → WAL → 队列分片（shard 按负载伸缩）→ HTTP push（snappy 压缩）→ 接收端按**原始时间戳**写入。双写一致的机理就在"原始时间戳保留"：主端与远端查同一序列同一时刻的值，应当完全相等（允许一个抓取+批发送周期的推进差）。

队列健康三指标：`samples_in_total`（流入速率）、`samples_failed_total`（失败——目标不可达/超时限会在此累计并触发重试）、`shards`（并发分片数，desired 与实际数的差是拥塞信号）。

## Pitfalls & Q&A

### Q1：samples_in_total 在 /metrics 里有值，查询 API 却为空？

主 Prometheus **没有自抓取 job**——/metrics 端点的运行时指标只做实时展示，进 TSDB 需要一个 `job_name: prometheus` 的自抓取。所有"查自己队列指标"的门禁/面板都依赖它（lab 27 的 8 项健康同理）。

### Q2：为什么值差允许 ≤2 而不是 0？

双写一致不是双写同时：主端"此刻值"与远端"此刻值"之间隔着一个抓取（5s）+ 批发送（batch_send_deadline 5s）周期，synth 每 5s 自增 1 → 允许 ≤2 步进。要严格 0 差异需按**同一时间戳回查**（query at 过去时刻），那是另一种对拍形态。

### Q3：接收端为什么要显式开 --web.enable-remote-write-receiver？

Prometheus 默认关闭 remote_write 接收（它本职是抓取器）——不开则主端队列持续 4xx 重试，failed_total 涨、samples_in 卡住。生产上 VM/Thanos Receive/Mimir 就是专职接收端，无此开关问题。

### Q4：retention 断言为什么只查 flag？

TSDB 的删除粒度是 block（2h 切削一次），retention 检查发生在 block 压缩时——教学时窗内"删了什么"不可观测。诚实做法是把断言止于配置可审计，把验证方法写进口径（生产验证需等待 block 越过 retention，小时级）。
