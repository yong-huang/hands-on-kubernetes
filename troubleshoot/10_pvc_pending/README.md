# 10 · PVC Pending 四因：卷绑定链路的四种卡点

> 新 Pod 卡在 ContainerCreating，PVC 卡在 Pending——存储故障的起点永远在这对状态上。但 Pending 只是一个"还没绑上"的笼统说法，背后至少有四种不同的病，且其中一种根本不需要修。本项目在 victim 靶场旁挂一块独立的测试 PVC，注入四种真实卡点（默认 SC 注解被摘、SC 名字写错、SC 本体被删、WFC 模式等待消费者），练习用 describe 的 Events 与两条旁证把四种卡点各归各案。读完本篇，你将能从一条 Pending 的 PVC 上读出"该找谁、改什么、或者根本不用动"。

## Background

PVC Pending 的处理现场常见两种徒劳：一是对着一屏 Pending 反复 `kubectl delete pod` 重建（卷没绑上，Pod 永远起不来）；

二是看到 Pending 就找管理员扩容——而四种卡点里只有一种真的和"空间不够"沾边（且在本环境的 local-path provisioner 上连这种都不存在）。

误诊的成本来自卷绑定链路的不可见性：PVC → StorageClass → provisioner → PV，每一跳都有独立的失败方式，但用户只看得到链路起点的 Pending。本项目把四种卡点各造成一次，配齐 Events 原文与旁证对照，让 Pending 从黑盒变成诊断表。

## What

PVC 的 Pending 分两大族：**有 Events 的**（卷绑定链路真的报错了，Events 原文即病因）与**没 Events 的**（控制器根本没处理它——十有八九是 WFC 模式在等消费者，这是设计行为而非故障）。

本项目四因覆盖：三种有 Events 的（注解被摘/名字写错/SC 被删）+ 一种没 Events 的（WFC 假 Pending）。

一句话心智模型：**PVC 绑定是一张"挂号单"的流转——StorageClass 是挂号窗口，provisioner 是窗口后的医生，消费者 Pod 是来就诊的病人**。窗口没开（无默认 SC）、挂错窗口（名字写错）、窗口被撤（SC 被删）都会让单子卡在 Pending；

而 WFC 模式下"先挂号后看病"的排队设计，会让没有病人的单子安静地躺在窗口前——没有报错，也没有人处理。但和挂号不同的是，WFC 的单子不需要催：病人一出现立即办理。

四因指纹（真机实录，测试 PVC 独立于 victim-db 真身）：

| 型 | 注入 | `get pvc` / describe 组合指纹 |
|:---|:---|:---|
| ① MISSDEFAULT | 摘掉 SC 的默认注解 + PVC 不写 storageClassName | Pending 且 **Events: \<none\>**（但默认注解已消失——与 ④ 的区分点） |
| ② WRONGSC | PVC 指向不存在的 SC | Pending + `ProvisioningFailed: storageclass.storage.k8s.io "no-such-sc" not found` |
| ③ SCDELETED | 删除 standard SC 本体 | Pending + `ProvisioningFailed: storageclass.storage.k8s.io "standard" not found`（引号里是**真名**） |
| ④ FAKEPENDING | 只有 PVC 没有消费者 | Pending 且 **Events: \<none\>**（默认注解健在——与 ① 的区分点） |

## When to Use

典型场景：新建 StatefulSet 副本卡 ContainerCreating（卷绑定链路四查）；换集群后 PVC 全部 Pending（目标集群的 SC 体系与来源不同）；删了 StorageClass 想恢复（③ 的真实事故形态）。

何时不用：PVC 已经 Bound 但 Pod 挂载失败（那是 kubelet 挂载层的病，describe pod 看 mount 报错）；容量真的不足导致的扩容诉求（本环境 local-path 不检查容量，扩 PVC 规格即可）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 盲目重建 PVC | 若病在注解/SC 层，重建体还是 Pending | 从不（先把 Events 读明白） |
| Events 分诊（本项目） | 四因各归各案，含"不需修"的识别 | PVC Pending 一律先走这条 |
| describe pvc 全文通读 | 信息最全但无结构 | 分诊表之外的长尾场景 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（本项目的测试 PVC 独立于 victim-db 真身，真身全程不受影响）
- 本环境为 kind + local-path-provisioner（SC 名 standard，volumeBindingMode=WaitForFirstConsumer）

① MISSDEFAULT 全程实录（摘掉默认注解 + PVC 不写 storageClassName）：

```bash
cd troubleshoot/10_pvc_pending
./pvc.sh inject P1
./pvc.sh state                # 第一现场
```

```text
NAME       STATUS   VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
pvc-test   Pending                                      standard       <unset>                 8s
Events:        <none>
--- 消费者 Pod ---
NAME           READY   STATUS    RESTARTS   AGE
pvc-consumer   0/1     Pending   0          8s
```

Pending + **无 Events** + 消费者 Pod 卡 Pending——第一直觉是 ④ 的假 Pending，但旁证翻案：`kubectl get sc standard` 的默认注解已消失（`is-default-class` 不见了）。

这是摘默认注解的指纹：PVC 没写 storageClassName 又没有默认 SC，PV 控制器连事件都懒得发。修复 = 还原默认注解：

```bash
./pvc.sh fix P1
./pvc.sh verify               # pvc-test Bound + 消费者 Running + KV 读写 + baseline 全绿
```

实测：还原注解后半分钟内 `pvc-test Bound`、消费者 `1/1 Running`、经 Pod 的 KV 读写验证通过。②③④ 同一流程（`inject P2..P4` → `state` → `fix P2..P4` → `verify`），指纹见表格；卡住看 `hint`。

`clean` 一键还原所有现场变更。

## How It Works

### 分诊决策树：两条旁证 + 一条 Events 原文

```text
PVC Pending
│
├─ 旁证一: kubectl get sc standard 的默认注解还在吗?
│   ├─ 注解消失(被摘) ..................... ① MISSDEFAULT: 还原注解
│   └─ 注解健在 ↓
├─ describe 的 Events
│   ├─ Events: <none> ..................... ④ WFC 假 Pending: 不需要修, 创建消费者即自愈
│   └─ ProvisioningFailed: "X" not found
│       ├─ X ≠ standard ................... ② PVC 指错了 SC 名字: 改 PVC(或建同名 SC)
│       └─ X = standard ................... ③ SC 本体被删: 从备份重建 SC
```

### 三有型 + 一无型的修复对照表

| 指纹 | 修复命令（核心一步） | 谁的责任 |
|:---|:---|:---|
| ① 默认注解消失 | `kubectl annotate sc standard storageclass.kubernetes.io/is-default-class=true --overwrite` | 集群管理员 |
| ② "no-such-sc" not found | 删 PVC → 按 correct SC 重建（PVC 的 storageClassName 不可原地改） | 业务方 |
| ③ "standard" not found | `kubectl apply -f .backup/standard-sc.yaml` | 集群管理员 |
| ④ Events: \<none\> | 创建消费者 Pod 即自愈，无需修 | ——（设计行为） |

② 是唯一需要"删 PVC 重建"的修复——PVC 的 storageClassName 字段不可原地修改（K8s 设计如此：换 SC 等于换存储体系），这是它区别于其他三因的修复语义。

### WFC：假 Pending 的设计原理

WaitForFirstConsumer 是 SC 的 volumeBindingMode：PV 控制器刻意**推迟绑定**直到消费者 Pod 被调度——这样 provisioner 能把卷创建在 Pod 所在节点（拓扑感知），避免"卷在 A 区、Pod 只能跑 B 区"。

代价是 PVC 会以"Pending + 零事件"的安静姿态等待。识别它的两个旁证：SC 的 volumeBindingMode 字段、以及有没有消费者 Pod 在引用这块 PVC。

### YAML 关键字段为什么这么写

```yaml
spec:
  accessModes: [ReadWriteOnce]          # local-path 只支持 RWO, 多写会绑不上
  storageClassName: "standard"          # 不写则用默认 SC——默认注解被摘时这就是空指针
  resources: {requests: {storage: 1Gi}} # local-path 不检查容量, 写多大都给整个盘
```

## Pitfalls & Q&A

- **①④ 同为"无 Events"但病因相反**：① 是默认注解被摘（集群侧病），④ 是 WFC 等消费者（设计行为）——两条旁证（默认注解在不在、消费者 Pod 在不在）各验一条即可分开
- **local-path 不检查容量**：`Insufficient storage` 形态在本环境不会出现，PVC 要 100Ti 也会 Bound——容量治理不能依赖 provisioner 报错
- **SC 删除与恢复的顺序**：③ 修复时 `kubectl apply -f 备份` 即可原地重建 SC，已存在的 Pending PVC 会在 provisioner 回归后自动绑定——不需要删 PVC
- **消费者 Pod 用 scratch 侧镜像时无法 exec**：本项目验证走 db 自带的 8080 KV API（写 /data/kv.json 即写 PVC），而非 `kubectl exec sh`（scratch 无 shell）

Q1：③ 删了 SC 之后，victim-db 真身的 PVC（已 Bound）会受影响吗？

不会——Bound 的 PVC 与 PV 的绑定关系已经落定，删 SC 只影响"尚未绑定的 PVC"的供应。这正是③ 型注入可以安全在共享集群上做的原因：受害者只有测试 PVC 自己。

Q2：② 修复为什么必须删 PVC 重建，而不是 kubectl patch 改 storageClassName？

PVC 的 spec.storageClassName 与 volumeName 一样属于创建后不可变的字段——创建后不可改是 K8s 的设计：换 SC 等于换存储体系，原地改会让已挂载语义失效。

patch 会被 API 拒绝，拒绝消息本身就是"不可变"的官方解释；试过的读者还可以顺手观察这条消息，它是官方给的学习材料。

Q3：WFC 模式下 Pod 先于 PVC 创建会怎样？

Pod 的调度器会为它"预留"拓扑位置但卡在 VolumeBinding 等待——PVC 在 Pod 被调度的瞬间完成绑定（这就是 WFC 的设计目标：卷跟着 Pod 落地）。

所以"先建 PVC 后建 Pod"与"Pod 引用 PVC"两种顺序都能走通，只是卡点位置不同。

Q4：怎么防止 ① ③ 这种"管理员误伤"再次发生？

③ 的教训是删 SC 前先查引用，列出全集群还在引用哪些 SC：

```bash
kubectl get pvc -A -o jsonpath='{range .items[*]}{.spec.storageClassName}{"\n"}{end}' | sort | uniq -c
```

本项目 verify 后的 clean 即附带这条还原与自检。

防再发动作已内置：verify 通过后的 clean 会顺手做"默认注解还原 + SC 重建 + 测试资源清理"的完整自检。
