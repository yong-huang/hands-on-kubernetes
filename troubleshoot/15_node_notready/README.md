# 15 · Node NotReady：断租约的判定时钟与自愈边界

> 节点 NotReady 是集群最响的警报，但它不是"节点死了"的宣判，而是**租约断了**的判定：kubelet 每 10 秒续一次 node lease，40 秒（node-monitor-grace-period）没续上，node-controller 就把节点打成 NotReady 并挂 unreachable 污点。本项目在一次性 chaos-node 集群上 systemctl stop kubelet，实测这条判定时钟的每一跳，再观察恢复侧的全自动收敛。读完本篇，你将知道 NotReady 的判定链路、污点的驱逐容忍、以及"进程死 vs 网络分区"的自愈差异。

## Background

节点失联的处理现场常见两种极端：一是"节点 NotReady 了赶紧删节点重加"（把自愈型故障当硬件故障处理，白白丢一个节点的容量窗口）；二是对着 NotReady 干等（如果是真的机器死了，等多久都不会回来）。

分清"租约断了"与"机器死了"是关键：租约断只需要 kubelet 回来续上，一切自动收敛；机器死需要人工介入。本项目在受控环境停掉 kubelet 进程（进程死=自愈型），实测判定时钟与自愈全链路。

## What

node lease 是 kubelet 与控制面之间的心跳：kubelet 每 10s 更新 kube-node-lease 命名空间里的 Lease 对象；

node-controller 发现 40s 没续（node-monitor-grace-period 默认值）就更新节点状态 Ready=False（reason=NodeStatusUnknown）并打 `node.kubernetes.io/unreachable` 污点。

该污点自带 tolerationSeconds=300：5 分钟后其上 Pod 会被 node-controller 从节点视角删除（软驱逐，Deployment 会到别的节点重建）。

一句话心智模型：**node lease 是节点的"打卡机"——10 秒打一次卡，40 秒没打卡 HR（node-controller）就在你工位贴"失联"告示（NotReady+污点），5 分钟后你的活儿被转给同事（Pod 重建到别处）**。

但和打卡不同的是，你回来打个卡一切恢复——工位、活儿、状态全自动回来，不需要任何人道晚安示。恢复实测 6 秒 Ready、Pod 收敛，全自动。

判定时钟实录（chaos-node 单节点，kubelet systemctl stop）：

| 时点 | 现象 |
|:---|:---|
| t=0 | `systemctl stop kubelet`（lease 续租停止） |
| ~40s | node-controller 的 grace-period 到期 |
| ~51s | Ready=False（reason=NodeStatusUnknown）+ unreachable 污点挂上 |
| 恢复后 ~6s | kubelet 续租 → Ready=True → Pod 收敛 |

## When to Use

典型场景：节点告警 NotReady 后判断"等自愈还是介入"（先查 kubelet 进程与 lease 时间戳）；演练节点维护流程（维护前 cordoning、维护后 Pod 收敛确认）；给新同事讲清"NotReady 不等于丢数据"（Pod 状态语义）。

何时不用：演练真正的硬件故障（断电/磁盘坏，自愈不适用）；观察 Pod 被驱逐到其他节点（需要多节点 chaos 集群，单节点只能看到污点与状态语义）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 直接删节点容器 | 全死（apiserver 也没了），观察不到判定链 | 只测"彻底失联"的恢复 |
| systemctl stop kubelet（本项目） | apiserver 活着，判定时钟完整可观测 | 节点故障演练首选 |
| 网络分区（iptables 阻断 lease 端口） | 进程活但心跳断——与进程死的恢复语义不同 | 区分两种失联的进阶演练 |

## Quick Start

前置条件：

- kind v0.32+、docker；共享集群零参与（chaos-node 一次性集群，clean 自动归还 context）
- 本地已有 victim-web:lab 镜像（01 产出）

```bash
cd troubleshoot/15_node_notready
./notready.sh ensure            # 建单节点集群 + 部署 victim-lite
./notready.sh inject            # systemctl stop kubelet, 等 NotReady（最长 120s）
./notready.sh state             # 节点条件 / 污点 / Pod 状态
```

第一现场（节点条件与污点，真机实录）：

```text
Ready reason: NodeStatusUnknown | since 2026-11-19T15:59:39Z
taints: [('node.kubernetes.io/unreachable', None)]
```

kubelet 侧的最后输出（进程死亡现场，journalctl 原文）：

```text
kubelet[757]: I1119 15:58:48.523140 757 tlsconfig.go:258] "Shutting down DynamicServingCertificateController"
systemd[1]: kubelet.service: Deactivated successfully.
```

恢复与验收：

```bash
./notready.sh recover           # systemctl start kubelet -> Ready（实测 6s）
./notready.sh verify            # 三断言汇总（NotReady 曾发生/污点/收敛）
./notready.sh clean             # 删集群 + context 归还共享集群
```

## How It Works

### 判定时钟：lease → grace-period → 污点

```text
kubelet 每 10s 续 kube-node-lease 的 Lease 对象
│
├─ 40s（node-monitor-grace-period）没续上
│   └─ node-controller: Ready=False (NodeStatusUnknown)
│   └─ 打 node.kubernetes.io/unreachable 污点（tolerationSeconds=300）
│
└─ 5 分钟后：其上 Pod 被 node-controller 从节点视角删除（软驱逐）
    └─ Deployment 重建 → 调度到健康节点（多节点集群可见）
```

### 污点的两面：驱逐开关 vs 免疫令牌

`tolerations: [{operator: Exists}]` 的 Pod 会**扛住** unreachable 污点——victim-lite 的 Pod 全程 Running 没被驱逐，正是因为它容忍一切污点。

这是双刃剑：容忍让 Pod 在故障期间"坚守岗位"（单节点集群没有别处可去），但也让它失去了"被疏散到健康节点"的保护。生产负载的 tolerations 要精确到具体污点与合理的 tolerationSeconds，而不是无脑 Exists。

### YAML 关键字段为什么这么写

```yaml
tolerations: [{operator: Exists}]   # 演示用: 容忍一切污点(含 unreachable)——生产慎用
readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 5}
```

## Pitfalls & Q&A

- **判定有时钟不是即时的**：grace-period 40s + 状态传播延迟，NotReady 在停 kubelet 后约 50-90s 才显形——轮询窗口要给足（本项目 120s）
- **单节点 chaos 的观测边界**：Pod 驱逐到其他节点、podReplacementStrategy 的行为需要多节点集群；单节点能看到污点、条件、状态语义与恢复链
- **tolerations: Exists 是双刃剑**：它让 Pod 扛住 unreachable 污点不被疏散——演示环境方便，生产是隐患
- **clean 必须归还 context**：chaos 集群删除后 context 悬空，下一个脚本会全盘失败（11 号项目的地基事故教训，已内置归还）

Q1：为什么 Ready 的 reason 是 NodeStatusUnknown 而不是别的？

node-controller 失联期间无法确认节点真实状态，只能"未知"——它与 NodeStatusNeverUpdated（节点从未上报过）是两种不同的 reason，含义分别是"曾健康后失联"与"从未健康"。reason 是判断故障类型的线索。

Q2：NotReady 期间 Pod 一直在 Running，这算正常吗？

算——Pod 状态是节点视角的本地事实，kubelet 死了没人更新它。控制面视角 Pod 变 Unknown（kubelet 无法上报），节点视角仍显示 Running。这就是"Pod 状态的多视角语义"：别把 API 里看到的 Running 当作进程真活着。

Q3：租约断了但 kubelet 进程活着（网络分区）会怎样？

判定链相同（40s 没 lease 就 NotReady），但恢复语义不同：分区解除后 lease 立即续上、自愈同样全自动——但 kubelet 在失联期间的本地决策（如 NodeLease 失效后的 pod 收缩）可能与控制面产生冲突。

区分"进程死"与"网络分区"要用不同的注入手法（本项目 vs iptables 分区）。

Q4：生产上怎么监控"lease 快断了"？

监控 kube-node-lease 里 Lease 对象的 renewTime 新鲜度（比 node condition 更早的信号）；或者对 node-monitor-grace-period 事件打 alert——NotReady 是终态告警，lease 停滞是先行指标。
