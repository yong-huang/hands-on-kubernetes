# 16 · 控制面单组件停摆：集群"看起来活着"的静默失效

> `kubectl get pods` 还能用 ≠ 控制面健康。控制面组件（scheduler / controller-manager）以静态 Pod 形态运行，任何一个悄悄停摆，集群都会进入"API 正常、但某些能力静默失效"的状态——没有报错、没有事件、没有告警，只有"该发生的事不发生"。本项目在一次性 chaos-plane 集群上逐个停摆组件（mv 走静态 Pod manifest），实测每个组件的缺席指纹。读完本篇，你将拥有一张"组件缺席 → 静默症状"的对照表，学会从"该发生的事不发生"反推缺席者。

## Background

控制面故障的隐蔽性来自"API server 是唯一显眼组件"：apiserver 挂了所有 kubectl 立刻哑掉（响亮）；scheduler 或 controller-manager 挂了集群表面如常——新 Pod 悄悄 Pending、删掉的副本悄悄不补、节点失联悄悄不被标记。

值班的人只能从"业务方报告异常"倒推。

逆向定位需要一张"组件职责 → 缺席指纹"的对照表：每个控制面组件负责的领域不同，缺席时的静默症状也不同。本项目用静态 Pod 的 mv 手法逐个制造缺席，配齐指纹。

## What

控制面组件（除 apiserver）以静态 Pod 运行：kubelet 直接 watch 节点上的 `/etc/kubernetes/manifests` 目录——yaml 在目录里组件就运行，mv 出去就停摆，mv 回来就恢复（全自动，秒级）。这给了我们最干净的注入手法：文件级开关。

一句话心智模型：**控制面组件是流水线上的无声工位——apiserver 是前台（它不在谁都能看见），scheduler 是排班员（不在则没人安排新客），controller-manager 是巡场保安（不在则没人补货、没人处理离职）**。工位空了不会有人喊，只有下游的活儿悄悄积压。

但和工厂不同的是，工位恢复全自动：文件放回去，kubelet 秒级把组件拉起来。

两种缺席指纹（真机实录）：

| 组件 | mv 的文件 | 缺席指纹 |
|:---|:---|:---|
| ① SCHED | kube-scheduler.yaml | 新 Pod **Pending 且 FailedScheduling 事件数=0**（没人调度它，也没人拒绝它——与项目 04 的"有事件 Pending"形成对照） |
| ② CMGR | kube-controller-manager.yaml | 删 Pod 后 **15s 无人重建**（ReplicaSet 控制器罢工）；节点失联也不会被标记 NotReady |

## When to Use

典型场景：集群"半死不活"——kubectl 能用但该自动发生的事不发生（副本不补、Pod 不调度、证书不轮换）；控制面升级后怀疑某组件没起来（用指纹快速验证而非逐组件看日志）；给团队讲清"apiserver 存活≠集群健康"。

何时不用：apiserver 本身不可达（先修连接/证书，指纹实验无从谈起）；etcd 故障（所有组件共用数据面，症状完全不同）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 看全部控制面 Pod 日志 | 全但慢，无结构 | 无指纹表时的兜底 |
| 缺席指纹分诊（本项目） | 从症状反推缺席者 | 静默失效一律先走这条 |
| kubectl get cs（ComponentStatus） | 已废弃且只报健康检查端点 | 不建议依赖 |

## Quick Start

前置条件：

- kind v0.32+、docker；共享集群零参与（chaos-plane 一次性集群）
- 本地已有 victim-web:lab 镜像（01 产出）

① SCHED 全程实录（mv 走 scheduler，观察静默 Pending）：

```bash
cd troubleshoot/16_plane_down
./plane.sh ensure               # 建集群 + 基线
./plane.sh inject SCHED         # mv 走 kube-scheduler.yaml
./plane.sh state                # 两个指纹实验
```

真实输出（指纹实验 A：新 Pod Pending 且**零事件**）：

```text
NAME   READY   STATUS
<空>   ——      probe-sched 一直 Pending
  FailedScheduling 事件数: 0  (0 = scheduler 缺席指纹)
```

对照实验 B 在 scheduler 在位时**测不准**（删掉的 Pod 重建同样无人调度）——两个指纹必须各自单独测：recover 回 scheduler 后再 `inject CMGR`，指纹实验 B 真实输出：

```text
删除后 web Pod 数: 0 (0 = CMGR 缺席指纹)
No resources found in default namespace.
```

恢复与验收：

```bash
./plane.sh recover              # mv 回 manifest -> 组件秒级回来
./plane.sh verify               # 静态 Pod Running + 基线收敛
./plane.sh clean                # 删集群 + context 归还
```

## How It Works

### 分诊决策树：从"该发生的事不发生"到缺席组件

```text
集群静默失效（kubectl 可用，无报错）
│
├─ 新 Pod 一直 Pending?
│   ├─ describe 有 FailedScheduling 事件 ... 不是组件病, 回项目 04
│   └─ describe 零事件 ..................... ① scheduler 缺席
├─ 删掉的 Pod/副本不回来?
│   └─ ReplicaSet desired > actual 且不收敛  ② controller-manager 缺席
├─ 节点失联但不被标记 NotReady?
│   └─ node lifecycle 控制器罢工 ........... ② controller-manager 缺席
└─ 全部正常但证书/令牌不轮换?
    └─ 同属 controller-manager 的子控制器 ... ② 变体
```

### 两组件缺席指纹与修复对照表

| 指纹（该发生的事不发生） | 缺席组件 | 修复（静态 Pod 全自动） |
|:---|:---|:---|
| 新 Pod Pending + FailedScheduling=0 | ① scheduler | mv 回 kube-scheduler.yaml，秒级恢复 |
| 删 Pod 不重建 + node 失联不标记 | ② controller-manager | mv 回 kube-controller-manager.yaml |

静态 Pod 的宿主是 kubelet——它 watch manifests 目录，文件在组件在、文件走组件停。这就是"修复=把文件放回去"的全部原理，也是 kubeadm 集群控制面自愈的机制。

### 实录里的交叉污染教训

本项目实录中犯过一个真错误：scheduler 缺席时同时测指纹 B——删掉的 victim-web 重建 Pod 一样无人调度，两个指纹交叉，B 测不准。**缺席指纹必须单变量测试**：每轮只停一个组件，recover 后再停下一个。

### 静态 Pod 为什么是理想的注入开关

```bash
mv /etc/kubernetes/manifests/kube-scheduler.yaml /tmp/    # 停：kubelet 秒删组件
mv /tmp/kube-scheduler.yaml /etc/kubernetes/manifests/    # 起：kubelet 秒拉组件
```

kubeadm 集群的控制面组件没有 DaemonSet/Deployment（鸡生蛋问题：控制面先于调度器存在），kubelet 对 manifests 目录的文件级 watch 就是它们的"生命周期管理"——这也解释了为什么文件操作能精确控制组件存活。

## Pitfalls & Q&A

- **指纹必须单变量测**：多组件同时缺席时指纹交叉（实录教训），每轮只停一个、recover 后再测下一个
- **mv 的路径要绝对**：在节点容器里操作，相对路径会把文件 mv 丢（manifests 目录外 kubelet 不认）
- **recover 后业务要手动收敛**：CMGR 缺席期间被删的副本，恢复后由 ReplicaSet 控制器自动补齐——但跨 namespace 的测试资源要确认建在正确的 ns（实录教训：recover 里 apply 30_web.yaml 是 victim ns 的清单，chaos 集群基线在 default）
- **别在共享集群上玩 mv**：manifests 目录是节点级共享的——线约定组件级破坏只用一次性 chaos 集群

Q1：静态 Pod 为什么不用 Deployment 管？

鸡生蛋：Deployment 由 controller-manager（控制面组件）管理，控制面组件自己必须先于它存在。kubelet 的 manifests watch 是唯一不依赖控制面的"自举"机制——静态 Pod 因此成为 kubeadm 集群控制面的标准形态。

Q2：scheduler 缺席时 Pod 会不会永远 Pending？

会，直到 scheduler 回来——而且恢复瞬间积压的 Pod 会被批量调度（观察 recover 后的 kube-scheduler 日志能看到积压消化）。这也是诊断线索：恢复后突然一波调度洪峰，说明之前积压了。

Q3：怎么主动发现组件缺席而不是等业务报障？

监控各静态 Pod 的 Running 状态 + 组件自身 metrics（如 scheduler 的 schedule_attempts 总数停滞即缺席）。业务报障是滞后的被动信号。

Q4：controller-manager 停摆时节点 NotReady 会怎样？

不会被标记——node lifecycle 控制器（CMGR 的子控制器）罢工，lease 断了也没人更新节点状态。这也是② 的隐藏指纹：结合项目 15，"节点该 NotReady 却没 NotReady"本身就是 CMGR 缺席的证据。
