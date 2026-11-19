# 06 · 驱逐现场与 QoS 排序：节点没内存了，谁先死

> 节点内存耗尽时，kubelet 不是乱杀，而是按驱逐排序逐出——排序依据是"用量是否超过 requests、超支多少"，QoS（Quality of Service，服务质量等级）只是这种组合的速记标签。本项目在共享集群零参与的 chaos-mem 单节点集群上以阈值仿真制造"旱灾"，复现 MemoryPressure → 逐出 BestEffort 金丝雀 → 撤压后自动恢复的完整链路。读完本篇，你将能回答"节点没内存了谁先死、为什么、以及怎么让自己不被排在前面"。

## Background

节点内存耗尽的处置最怕两件事：一是不知谁会被杀（凭感觉给关键 Pod 加 QoS，加了才发现没用对地方），二是把整个宿主机拖死（真灌内存到耗尽，VM 卡死谁都救不了）。

kubelet 其实内置了完整的旱灾预案：驱逐管理器持续监测节点可用内存，跌破硬阈值（默认 `memory.available<100Mi`）即按排序逐出（超支者在前），并在节点上打 MemoryPressure 污点阻止新 Pod 进来。

压力解除后，节点条件与被驱逐的业务在轮询周期内自动恢复。缺的只是把这条链路安全地演一遍的方法。

## What

驱逐（eviction）是 kubelet 在节点资源紧张时主动终止 Pod 的行为，与 05 的 cgroup OOM（只杀超限的那一个容器）不同：驱逐是节点级批量动作，按排序杀一批。

排序的核心规则：**先按"用量是否超过 requests"二分**——超支的排名单前面，配额内的排末尾（仍会被遍历到，只是排在最后）；同为超支，按优先级（priority）降序、再按超支量降序。QoS 不是排序器的输入，它只是 requests/limits 组合的速记标签。

一句话心智模型：**requests 是_pod_的口粮配额，驱逐时配额内的人受保护，超配的按超支程度排队受罚**——BestEffort 零配额天然全员超支，必死无疑。但和配额制不同的是，Guaranteed 与"配额内 Burstable"享受同等的保护效果，不是按等级机械排队。

本项目的三演员（chaos-mem 单节点集群，不动节点容量，用阈值仿真制造旱灾）：

| 演员 | QoS | 剧中命运 |
|:---|:---|:---|
| 金丝雀 canary | BestEffort（无 requests/limits） | 旱灾一至即被驱逐，压力不解除则重建即再驱逐 |
| victim-web | Burstable（requests 32Mi，用量低于它） | 配额内受保护，全程存活 |
| memhog | Guaranteed 1900Mi | 本篇 Quick Start 不部署；作为"额度内受保护"的对照理解（同镜像在金丝雀手里是 BestEffort——QoS 由 resources 声明决定，与镜像无关） |

## When to Use

典型场景：验证"关键组件要不要配 Guaranteed"时看真实驱逐会杀谁；节点打维护补丁/发生内存泄漏后，预判哪些业务先遭殃；给业务方解释"为什么你的 Pod 没有 requests 就活不过旱灾"。

何时不用：想演练单容器 OOM（用项目 05，驱逐杀的不是一个容器而是一批）；想演练故障定位流程（本项目核心是"看懂排序"，定位成分较低）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 真灌内存到耗尽 | 链路真实但 VM/宿主机有整机卡死风险 | 独占大内存机器 |
| 阈值仿真（本项目） | 驱逐链路全真，零内存风险 | 共享环境/笔记本 |
| stress-ng 全力压测 | 连内核 OOM killer 都会参与 | 专用的故障演练集群 |

## Quick Start

前置条件：

- kind v0.32+、docker、Go 工具链（memhog 需本地构建）
- 本地已有 victim-api:lab 与 victim-web:lab 镜像（来自 01，`docker images | grep victim` 可自查）
- 会创建并删除一次性 kind 集群（chaos-mem，用完即删）

```bash
cd troubleshoot/06_eviction_qos
./evict.sh ensure              # 建单节点集群 + 部署 victim-lite(Burstable web + BestEffort 金丝雀)
./evict.sh inject PRESSURE     # 抬高驱逐硬阈值制造"旱灾"(最长阻塞 5 分钟)
./evict.sh logs                # 第一现场: 驱逐事件原文
```

第一现场的真实输出（注意 kubelet 把排序理由直接写进了事件原文）：

```text
LAST SEEN   TYPE      REASON    OBJECT                       MESSAGE
5s          Warning   Evicted   pod/canary-94f97889d-9n8p9   The node was low on resource: memory. Threshold quantity: 16320875724800m, available: 15799204Ki. Container canary was using 105260Ki, request is 0, has larger consumption of memory.
```

（列宽有调整；`LAST SEEN` 列是节选时补齐的表头，其余为原文）

`request is 0, has larger consumption of memory` 就是判决词：金丝雀零配额，内存全算超支。同窗口内 victim-web（Burstable，用量 6Mi < requests 32Mi）全程 Running——**驱逐排序的保护真实生效**。

撤灾验收（②③）：

```bash
./evict.sh aftermath           # 恢复阈值: MemoryPressure 自动回 False, 金丝雀重建 Ready
./evict.sh verify              # 三条验收断言汇总
```

## How It Works

### 驱逐排序：配额内的 Pod 排在名单末尾

kubelet 逐出候选的排序规则：先按"用量是否超过 requests"二分，超支的排前面；同为超支，按优先级降序、再按超支量降序。用量 ≤ requests 的 Pod 排在名单末尾——只要还有超支 Pod 可逐就轮不到它们，但极端情况下（超支 Pod 逐完压力仍未解除）仍会被逐出。

所以 victim-web 用量 6Mi < requests 32Mi，旱灾中稳如泰山——保护不是靠等级名头，是靠"把开价写实"。

让关键组件在旱灾中幸存的两条正路：要么给它 Guaranteed（所有容器的 CPU 和内存都设置 requests 且等于 limits），要么确保 requests ≥ 它的真实峰值用量。混用两者也行，但 requests 拍脑袋开低 = 主动排队领死。

### 阈值仿真：kubelet 自带的"人造旱灾"旋钮

驱逐硬阈值 `--eviction-hard` 是 kubelet 的启动参数（默认 `memory.available<100Mi`）。本项目把它抬到 15.2Gi——节点可用内存（约 15.0-15.1Gi）立即跌破阈值，驱逐管理器照常走完打污点、排序、逐出的全过程。

**链路 100% 真实，唯独"缺水"是造出来的**：零 VM 内存风险。阈值恢复后，节点条件在轮询周期内自动回 False。

真实大旱的替代注入（独占大内存机器可选）：以 Guaranteed 的大内存消耗器顶到 `memory.available<100Mi`，效果一致但整机有卡死风险——共享 VM 上不要试。

### 旱灾中的重建循环：为什么会出现 22 个 Evicted

压力未解除时，金丝雀的 Deployment 每次重建的新 Pod 因容忍一切污点（operator: Exists）仍会被调度进来，落地即被再次驱逐——实测一轮旱灾产生了 22 个 `Failed/Evicted` 终态 Pod（数量随压力时长与垃圾回收节奏波动，几到几十个均属正常）。

这些 Failed 终态 Pod 由 kubelet 的 Pod 垃圾回收按数量清理，Deployment 只负责重建；

这也是生产上"旱灾结束后 Evicted 尸体堆积"的由来。

### YAML 关键字段为什么这么写

```yaml
# 金丝雀: 一个 resources 字段都没有 => BestEffort => 排序第一名
containers:
- name: canary
  image: memhog:lab            # 持有 5Mi 内存, 制造"超支"事实
  env: [{name: MEMHOLD, value: "5"}]
# victim-web: 有 requests 且用量低于它 => 排在驱逐名单末尾
  resources:
    requests: {memory: 32Mi}   # 开价写实 = 旱灾护身符
```

## Pitfalls & Q&A

- **docker --memory 缩不动 kubelet 的容量观**：cAdvisor 读 /proc/meminfo（宿主 VM 总量），容器级内存上限影响不到它——实测缩容后 allocatable（节点可分配给 Pod 的资源量）仍是 16.4Gi。想变小只能换"kubelet 阈值仿真"这类不依赖容量的手法
- **systemd 的 EnvironmentFile（kubelet 启动参数所在的环境变量文件）不支持续行**：单独追加一行 flag 会被 systemd 整行忽略，kubelet cmdline 里根本没有它——必须把 flag 插进 `KUBELET_KUBEADM_ARGS` 变量的闭合引号之内（本项目 evict.sh 用 `\x22` 十六进制转义写闭合引号），并用回读 cmdline 自检：`docker exec chaos-mem-control-plane sh -c 'cat /proc/$(pgrep kubelet)/cmdline | tr "\0" " " | grep -o "eviction-hard[^ ]*"'`
- **阈值要超过"当前可用量"才生效**：14.5Gi 时实测无反应（可用量稳定在 15.0-15.1Gi），抬到 15.2Gi 后稳定触发——设阈值前先看一眼节点真实可用内存
- **恢复动作要通用匹配**：撤阈值时若 sed 只匹配旧值（如 14.5Gi），而阈值已被改成新值，恢复会静默失效——恢复逻辑必须按"删除任意 --eviction-hard flag"匹配并自检

Q1：Evicted 之后 Pod 会自己回来吗？
Deployment 会重建它，但压力未解除时重建体立刻再被驱逐（本项目实录出 22 个 Evicted），直到压力解除——"自动恢复"的终点是新 Pod Ready，而不是旧尸体复活。

Evicted Pod 是 Failed 终态记录，由 kubelet 的 Pod 垃圾回收按数量清理。

Q2：金丝雀为什么设计成"持有 5Mi 内存"而不是空跑？
驱逐排序需要"超支"事实：BestEffort 的 requests 为 0，任何非零用量都构成 `has larger consumption of memory` 的判词证据——空跑的 Pod 排序分更低，事件里连判词都凑不齐。

Q3：阈值仿真的驱逐和真实旱灾的驱逐，kubelet 行为有差别吗？
没有。驱逐管理器只对比"可用内存 vs 阈值"，不关心阈值是人改的还是内存真的降了——排序、污点、事件、恢复全部同一条代码路径。差别只在仿真可控、可逆、零风险。

Q4：怎么让自己的业务排到最后、不被驱逐？
两条正路二选一：所有容器 CPU+内存都设置 requests 且等于 limits（Guaranteed），或 requests ≥ 真实峰值用量（配额内受保护）。附带一条红线：别用"删掉 requests"省调度资源——那等于从受保护名单主动除名。
