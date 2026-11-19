# 17 · metrics-server 挂与 HPA 失灵：观测断供的连锁反应

> HPA 的 TARGETS 列变成 `<unknown>`、`kubectl top` 报 `Metrics API not available`、压测下副本数纹丝不动——三件事同源：metrics-server（集群指标的中转站）没了。本项目在共享集群上缩掉 metrics-server，实测观测断供的连锁反应，并验证恢复后 HPA 重新扩容的全链路。读完本篇，你将掌握 metrics 链路（kubelet cAdvisor → metrics-server → metrics API → top/HPA）的逐跳定位法，以及 HPA 在断供时的保守行为语义。

## Background

HPA"不扩容"的处理现场常见两种误诊：一是把 `<unknown>` 当成"HPA 坏了"去删 HPA 重建（对象没病，是它取不到数据）；二是把"压测不扩容"归咎于压测强度（强度再大，取不到指标就不会动）。

误诊的根源是不知道 metrics 链路有四跳：kubelet cAdvisor（节点指标源头）→ metrics-server（聚合 Pod）→ metrics API（kubectl top 与 HPA 的数据源）→ top/HPA。任何一跳断，下游全部失灵且症状相似——逐跳定位才不会盲修。

## What

metrics-server 是把各节点 kubelet 的 cAdvisor 指标聚合成 metrics API 的中转 Pod。

HPA 每个 sync 周期（默认 15s）调 metrics API 取目标指标——取不到时 TARGETS 显示 `<unknown>`，并采取保守行为：**不扩也不缩**（宁可不动也不乱动）。

一句话心智模型：**metrics-server 是 HPA 的"仪表盘数据源"——线断了仪表盘指针停摆（unknown），但车（Pod）还能开，只是自动巡航（HPA）失去输入**。

但和仪表盘不同的是，断供期间 HPA 明确显示 `<unknown>` 而不是"上次的读数"——宁可暴露无知也不给假数据，这是它的安全设计。

三断言指纹（真机实录，缩 metrics-server 到 0 副本后）：

| 断言 | 命令 | 真实输出 |
|:---|:---|:---|
| ① top 报错 | `kubectl top pods -n victim` | `error: Metrics API not available` |
| ② HPA unknown | `kubectl get hpa` | `TARGETS cpu: <unknown>/70%  REPLICAS 1` |
| ③ 扩容停滞 | 压测 + `get deploy` | 副本数恒为 1（恢复后压测实测扩到 2） |

## When to Use

典型场景：压测时 HPA 不扩容（先看 TARGETS 是不是 unknown，再顺链路上溯）；`kubectl top` 突然全体报错（metrics-server Pod 层先查）；HPA 行为"时好时坏"（metrics-server 间歇性 OOM/重启）。

何时不用：Pod 在 CrashLoop（02 分诊）；节点内存压力驱逐（06，metrics-server 也可能被驱逐但那是症状不是本题）；Custom Metrics HPA（走的是 Prometheus Adapter，链路不同）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 删 HPA 重建 | 对象无病，重建无效 | 从不 |
| 四跳链路定位（本项目） | 从 top 报错逐跳上溯到断点 | 观测断供一律先走这条 |
| Prometheus Adapter HPA | 自定义指标，链路更长 | 有了本课基础后进阶 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（inject 会强制门禁）
- metrics-server 已安装（labs/09 产出，`kubectl -n kube-system get deploy metrics-server` 自查）

① METRICS0 全程实录（缩 metrics-server 到 0，三断言齐现）：

```bash
cd troubleshoot/17_metrics_hpa
./metrics.sh ensure            # HPA 部署 + metrics 链路自检(TARGETS 应为数值)
./metrics.sh inject            # metrics-server 缩到 0
./metrics.sh state             # 三断言现场
```

真实输出（断言②③，① 见指纹表）：

```text
NAME             REFERENCE               TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
victim-api-hpa   Deployment/victim-api   cpu: <unknown>/70%   1  4  1  38s
```

修复 = `kubectl -n kube-system scale deploy/metrics-server --replicas=1`——链路逐跳恢复，verify 内置"等 TARGETS 出现数值 + 压测触发扩容"两段断言（实测恢复后压测把副本从 1 扩到 2）。

`clean` 摘除 HPA 与压测、确保 metrics-server 在位、baseline 全绿。

## How It Works

### 分诊决策树：从 top 报错逐跳上溯

```text
top 报错 / HPA unknown / 扩容停滞
│
├─ kubectl top 是否报错? ........................... ① 是: metrics API 层断
│   └─ 查 metrics-server Pod: kube-system 的副本数与状态
│       ├─ 副本 0 / Pending / CrashLoop ............ 断点在此(scale 0 / 资源不足)
│       └─ Running: 查它的日志(拉取 kubelet 失败?) → 断点在上一跳
├─ top 有数但 HPA unknown ........................... HPA 的指标名/来源配置错
└─ top 有数、HPA 有数但不扩容 ...................... 不是本题: 看 target 与 real 差值
```

### 三断言与修复对照表

| 指纹 | 断点位置 | 修复 | 恢复后的验收证据 |
|:---|:---|:---|:---|
| `Metrics API not available` | metrics-server 层 | scale 回 1 | top 恢复输出表格 |
| `TARGETS cpu: <unknown>` | 同上（HPA 是下游） | 同上 | TARGETS 出现数值（实测 2%） |
| 压测不扩容 | 同上（保守行为） | 同上 | 恢复后压测实测 1→2 扩容 |

### HPA 的保守行为：unknown 时不扩不缩

HPA 的同步循环取不到指标时，跳过本轮决策——既不扩（怕误判过载）也不缩（怕误判空闲）。这个"宁可不动"的设计意味着断供期间的压测再猛副本也不会涨：它不是 HPA 失能，是它诚实地说"没有数据我不决策"。恢复后积压的扩容诉求会在下一个 sync 周期兑现（本项目实测恢复后 ~45s 内 1→2）。

### YAML 关键字段为什么这么写

```yaml
metrics:
- type: Resource
  resource:
    name: cpu
    target: {type: Utilization, averageUtilization: 70}   # 百分比基准: Pod 的 limit 是分母
  # limit 128Mi 的 victim-api: 内存型 HPA 的分母语义要格外小心(cpu 70% 是通例)
```

## Pitfalls & Q&A

- **`<unknown>` 是"取不到"不是"超了"**：TARGETS 显示 unknown 说明指标管道断，与"指标超标但没扩容"是两类问题（后者查 HPA 的 min/max 与 stabilization 窗口）
- **HPA 有稳定化窗口**：扩缩都有平滑机制（默认缩容 5 分钟窗口），恢复后立即压测可能看不到瞬时扩容——本项目 verify 给了 45s 观察窗
- **metrics-server 是集群级单点**：副本 0 = 全集群观测断供，top/HPA/VPA 类全部失灵——生产上它应有 PDB 或至少防误缩
- **clean 别忘了把副本数带回去**：本项目 clean 内置 metrics-server 副本自检（≠1 则 scale 回 1）——注入型实验的"恢复完整责任"

Q1：metrics-server 挂了，Pod 还能跑吗？

能——它只服务观测（top/HPA），不在任何业务链路上。这正是"观测断供"的隐蔽性：业务健康、监控瞎了，值班的人反而失去了发现问题的主要眼睛。

Q2：为什么 HPA 恢复后扩容要等 ~45 秒？

三段叠加：metrics-server 重启后要重新拉取各节点指标（~15s）→ HPA 下一个 sync 周期取到数据（最长 15s）→ HPA 决策到 Deployment 扩容 → 新 Pod 就绪。验证脚本按这个节奏设观察窗。

Q3：cpu 70% 的分母是什么？

Pod 的 CPU limit（resources.limits.cpu）。limit 128Mi 的 victim-api 用的 CPU limit 200m——70% 即 140m。

这也解释了为什么"没设 limits 的 Pod"会让 HPA 失灵（分母不存在，Utilization 无法计算）——给参与 HPA 的容器配 limits 是硬要求。

Q4：生产上怎么防 metrics-server 误缩？

PDB（PodDisruptionBudget minAvailable=1）挡住节点维护类驱逐；RBAC 限制 scale 权限；

监控 metrics API 的可用性（`kubectl top --request-timeout=5s` 探活纳入健康检查）——本项目 inject 的动作在生产上应该被三层防线拦住。
