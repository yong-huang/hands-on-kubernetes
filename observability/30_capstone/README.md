# 30 · 🏁 终极串联：六场景演练 MTTD 报告 + 全系列一键交付

## Background

系列的收官有两条交付线：**横向**——一个编排器把全部实验串成单命令可跑的回归套件；**纵向**——一条真实告警链路上，把六类典型故障逐一注入，量出每类的 MTTD 并落盘报告。本实验交付这两条线：`capstone.sh`（六场景演练）与 `run_all.sh`（全系列编排器）。

## What

栈：synth mega-emitter（ratio/missing/delay/series 四开关）+ prometheus（sample_limit 兜底）+ alertmanager + webhook mock（带 received_at 计时）。

六场景演练（每场景独立 alertname，互不污染）：

| # | 场景 | 注入 | 检出告警 | 实测 |
|---|---|---|---|---|
| 1 | 宕机 | 停容器 | SynthTargetDown | 18.1s |
| 2 | 劣化 | ratio→0.9 | SynthErrorRatioHigh | 14.3s |
| 3 | 消失 | 停指标输出 | SynthMetricMissing（absent） | 14.7s |
| 4 | 慢抓取 | /metrics 睡 2.5s | SynthScrapeSlow | 14.2s |
| 5 | 基数炸弹 | series 5000→拒抓 | SynthTargetDown（同形态） | 14.6s |
| 6 | 风暴降噪 | API 注 5 条同名 | mock 合并 1 批 | MTTN 2.1s |

一键编排器 `run_all.sh`（仓库 observability 根）：自动发现 30 个实验的入口脚本、串行执行、逐个落日志、汇总 PASS/FAIL——`--list` 校验发现、编号参数子集运行、任一失败总退出码 1。

## When to Use

典型场景：可观测性平台大版本改造后的全量回归；新环境交付（一条命令验证整条链路）；MTTD 基线建档（六场景数字随基础设施变更追踪）。

何时不用：单点排障（各实验的独立 runner 更快）；首次接触某支柱（先跑对应单实验再回来串联）。

同类方案对比：CI 体系的 job 矩阵（run_all.sh 是它的单机版）；chaos 平台的实验编排（本实验六场景是其告警回路的验证子集）。

## Quick Start

```bash
./capstone.sh all       # 六场景演练 + MTTD 报告（约 5 分钟）
./run_all.sh --list     # 全系列清单（30 实验）
./run_all.sh 28         # 子集运行（编号过滤）
```

成功判据：六场景全部检出（MTTD 均值 ≈15s、风暴 MTTN ≈2s），报告落盘 `data/capstone_report.json`；run_all --list 发现 30 实验，子集运行 PASS。

诚实预期：MTTD 包含 for: 10s（教学加速值）——生产 for 1~5m 时 MTTD 等比放大；慢抓取场景的注入会让该 target 的所有抓取持续 2.5s（在 3s 超时内），是"成功但慢"而非"失败"。

## How It Works

六场景共用一条链路：mega-emitter 的 `/control` 开关是所有"数据面"故障的单一来源（劣化/消失/慢抓取/炸弹四态切换），宕机走容器生命周期，风暴走 API 注入——注入手段按故障类型分流（lab 15/22/26 的方法论合集）。计时锚点延续 lab 15：t0=注入完成、t1=AM startsAt（检出）；风暴场景计量的是**通知合并时延**（5 条注入 → 1 批 mock 落地），与 MTTD 是两个口径，报告里分列。

run_all.sh 的发现机制：顶层唯一可执行 .sh 即实验入口——这个约定让新实验零注册成本进编排器。

## Pitfalls & Q&A

### Q1：场景之间为什么要 sleep 20？

上一场景的告警需要走完 resolve 周期（条件恢复 → AM 收 resolved → 状态清理），且不同场景用不同 alertname 避免了 repeat 记忆污染——sleep 是给"恢复"留时间，不是给"检出"留时间。循环编排里"恢复窗口"与"注入窗口"同等重要。

### Q2：场景 5 与场景 1 的检出告警同名？

是设计：基数炸弹被 sample_limit 拒抓后，形态就是 target down（lab 26 预案一的产物）——好的兜底机制把新故障类型降级为已知形态，MTTD 口径也保持统一。

### Q3：风暴场景为什么不走规则触发？

5 个实例的告警若走规则需要 5 个真实 target——API 注入直接构造"同组 5 条告警"的精确形态，计量的是**AM 的合并时延**（group_wait 语义）而非检出时延。演练里区分 MTTD 与 MTTN 两个口径，报告分列。

### Q4：run_all.sh 怎么发现实验？

顶层唯一可执行 `.sh` 即入口（一个目录一个 runner 的约定）。新实验写完 runner 即自动进编排器——约定优于配置。
