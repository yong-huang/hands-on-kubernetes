# 04 · Pending 三重奏：调度器的三句拒绝词

> Pod 卡 Pending 且有 FailedScheduling 事件时，调度器已经把拒绝理由**写在事件原文里**——"0/3 nodes are available"冒号后面的逗号分隔列表就是病因。本项目在 victim 靶场上注入三种真实调度故障（资源开价超集群总量、全节点打污点、亲和指向幽灵节点），练习把三句拒绝词各归各案并完成定点修复。
>
> 读完本篇，你将能从一句 `0/3 nodes are available` 里读出"要太多、节点嫌你、还是你挑错了地方"。

## Background

Pending 类故障最常被当成"集群满了"处理：用户找管理员扩容，管理员看一眼节点明明空着——双方都凭印象说话。 FailedScheduling 事件其实记录了每个节点被拒的确切原因，但没人教过怎么逐条读。

真正的问题是三种病因修法完全不同：资源开价过高要改 requests、污点不容忍要么改 Pod 要么撤污点、亲和写错要改选择器——修错方向的代价是白折腾一轮还要回滚。指纹表的必要性由此而来。

## What

Pending 是 Pod 已被 API 接受、但调度器找不到可运行节点的状态

与 ImagePull/CrashLoop 不同，它发生在容器创建之前更早的调度环节——所以 restartCount 同样恒 0，且 Events 里一定有一条 `FailedScheduling`（除非连调度器都没跑起来，那是项目 16 的剧情）。

一句话心智模型：**FailedScheduling 事件是调度器的拒信，原文即病因**——它逐节点列出被拒理由，不用猜。但和普通拒信不同的是，它是持续更新的：每次调度重试都会追加新条目，读的时候认准最新时间戳那条。

三型指纹（v1.36 实录，注入均落在共享集群 victim 命名空间，完全可逆）：

| 型 | 注入 | FailedScheduling 原文（摘录） | 责任方 |
|:---|:---|:---|:---|
| RES 资源开价 | requests/limits cpu 同抬 50 核 | `2 Insufficient cpu` | 要的比集群有的多 |
| TAINT 污点 | 全节点打 `lab.pending=yes:NoSchedule` | `3 node(s) had untolerated taint(s)` | 节点不收留没带豁免的 Pod |
| AFFINITY 亲和 | nodeAffinity 指向幽灵节点（不存在的节点名 ghost-node） | `3 node(s) didn't satisfy plugin(s) [NodeAffinity]` | Pod 自己挑错了地方 |

## When to Use

典型场景：扩容后新副本 Pending（先读拒绝原文再决定找谁）；换节点池/打了维护污点后业务起不来；复制别处的 Deployment 过来起不来（里面的亲和/污点豁免是别人环境的）。

何时不用：Pod 已 Running 但业务不通（那是网络/应用问题）；Pending 且**没有** FailedScheduling 事件（可能是 10 的假 Pending——卷等待调度，见项目 10；或调度器本身停摆，见项目 16）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 找管理员扩容 | 只有 Insufficient 才是对的药方 | 拒绝原文确实说了资源不足 |
| 指纹分诊（本项目） | 读拒绝原文 → 定点修 | Pending + FailedScheduling 一律先走这条 |
| 减 replicas 先止血 | 快速但治标 | 故障影响线上时的过渡动作 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（`../01_victim_target/baseline.sh` 全绿；inject 会强制门禁）
- 本项目全部注入都是 kubectl patch/taint 级软故障，clean 完全可逆

① RES 全程实录（资源开价 50 核，全集群 allocatable 合计约 18 核）：

```bash
./pending.sh inject RES          # 门禁全绿后注入，等新副本 Pending
./pending.sh logs                # 第一现场
```

```text
Warning  FailedScheduling  0s  default-scheduler  0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient cpu. no new claims to deallocate, preemption: 0/3 nodes are available: 3 Preemption is not helpful for scheduling.
```

逐条读：2 个 worker 节点都是 `Insufficient cpu`（50 核谁也给不起）；control-plane 的 1 条是它自带的控制面污点。结论唯一：requests 开价超过集群物理总量——修复 = 回到合理开价：

```bash
kubectl -n victim apply -f ../01_victim_target/manifests/20_api.yaml
./pending.sh verify              # rollout 完成 + baseline 十项全绿
```

② ③ 同一流程（`./pending.sh inject TAINT|AFFINITY` → `logs`，卡住看 `hint`）。② 注意注入脚本会删除存量 Pod——污点不赶老 Pod，删了触发重建才暴露；③ 修复后若见"僵尸 Pending Pod"残留，见 Pitfalls 第四条。

## How It Works

### 读拒信的方法：逗号分隔列表逐条消歧

```text
0/3 nodes are available: 1 node(s) had untolerated taint(s), 2 Insufficient cpu.
        │                        │                        │
        └ 全部节点被拒            └ 每个节点一条拒绝理由     └ 计数: 1 条污点拒绝 + 2 条资源拒绝
```

三型指纹判别只看逗号分隔列表里的短语；同窗口可能出现旧事件的残留行（事件是累积的），认最新时间戳。

### 三型指纹与修复对照表

| 拒绝原文短语 | 病因层 | 责任方 | 修复 |
|:---|:---|:---|:---|
| `Insufficient cpu/memory` | 资源账 | 要的比集群有的多 | 调低 requests，或真扩容 |
| `had untolerated taint(s)` | 节点准入 | 节点不收留没带豁免的 Pod | Pod 加 toleration，或撤污点 |
| `didn't satisfy plugin(s) [NodeAffinity]` | 亲和技术性错误 | Pod 挑的条件全不满足 | 修正/删除亲和声明 |

`0/3` 的分母是全节点数：分母里的每个数字都有对应理由——`1 条污点 + 2 条资源`意味着污点只在部分节点存在，修的时候别只盯着一种短语。

### 验收③的答案：requests 虚高与内存泄漏是两种不同的病

RES 型的"资源不足"是**声明层面**的（开价 50 核，实际一分没花）；05 项目的内存泄漏是**使用层面**的（limit 被真实耗尽触发 OOMKilled）。前者调度器在数字上就能拒绝（事件指纹），后者进程先活着再被杀（Last State 指纹）。

同属"资源"二字，指纹、责任方、修法三者全不同——这就是分诊的价值。

### 资源字段的一对捆绑规则

requests 与 limits 是成对申报的（准入校验 requests ≤ limits）。开高价必须两者同抬，否则 API 直接拒绝——这个拒绝发生在创建时（Invalid value），调度环节都到不了，是本类故障的"预科班"题。

## Pitfalls & Q&A

- **patch 加的字段，apply 管不到**：本项目 clean 曾栽在这里——用 json patch 加了亲和，事后 apply manifest 不会删除这个字段（apply 只更新自己认识的字段），幽灵亲和残留导致"修完还是 Pending"。修法：clean 显式 json patch 移除注入字段，再 apply 真值
- **污点不赶存量 Pod**：NoSchedule 只拦新调度；线上打污点后业务"看起来没事"，等 Pod 意外重启才集体 Pending——故障延迟暴露的经典场景
- **事件是累积的**：同窗口会混着上一次故障的旧事件，认最新时间戳；三条不同指纹交替出现时，逐条对应各自的注入
- **僵尸 Pending Pod**：调度不出去的 Pod 会一直挂着，拖住 rollout status 的完成判定——确认指纹已记录后可先删它再走修复

Q1：三型的修复分别应该由谁来做？

RES 是业务方改声明（开价回归合理）；TAINT 是集群管理员与业务方协商（污点是谁打的、为什么没同步 toleration）；AFFINITY 是业务方的模板错误（别人环境的 nodeSelector 复制过来忘了改）。分诊完成后的第一步是找对责任方。

Q2：`0/3 nodes are available` 里的 `1 node(s) had untolerated taint(s)` 说的是 control-plane 自带的污点吗？


是——控制面节点默认带 `node-role.kubernetes.io/control-plane` 污点，它不计入本次故障（业务 Pod 本来就不该上控制面）。



但它会占用"分母 3"中的一个名额。读逗号分隔列表时要区分"环境固有拒绝"与"本次故障拒绝"。

Q3：怎么区分"requests 虚高"和"节点真的满了"？

`kubectl describe nodes` 看 Allocated resources 与 requests 的差额：开价虚高时节点实际用量远低于 allocatable，差额全被声明占走。修 requests 而不是扩容——扩容治不了声明病。

Q4：三种注入后 baseline 都变红了吗？

只有 TAINT 变红（存量 Pod 被删，victim-api 下线，A02/A07/A10 立即三红；污点留超过 3 分钟，A04 定时探针也会跟上变红）。RES 与 AFFINITY 的新副本卡 Pending 但旧副本继续服务，baseline 依旧全绿——**症状被滚动更新保留的旧副本掩盖了**。

这提醒我们：baseline 管业务健康，调度类故障要靠 `kubectl get pods` 与事件巡检补位，两者互补不可替代。
