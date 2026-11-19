# 11 · StatefulSet 三坑：有序与不可变的代价

> StatefulSet 用"有序"与"稳定身份"换来了状态可靠性，但这两个特性本身就是故障的温床：volumeClaimTemplates 创建后不可变（API 会直接拒绝改动）、序号 N-1 不 Ready 时 N 永不登场（卡位死锁）、partition 灰度开关让滚动只推进一半。本项目在 victim-db 真身上注入三个真实陷阱，用 API 拒绝原文、卡位现场与灰度对照讲清每一条。读完本篇，你将知道 StatefulSet 的变更为什么"看起来改了却没生效"，以及修复时哪些动作必须手动补刀。

## Background

没有这些认知时，StatefulSet 的变更故障最让人抓狂：改了模板看不到效果（被 API 拒绝了但没细看错误）、扩副本永远差一个（前序卡位）、滚动更新走一半停住（partition 忘了归零）——三种"没生效"各有不同的机理，靠重启碰运气全都无效。

更深的坑在修复侧：STS 控制器对 not-Ready 副本的替换会死锁（它等副本 Ready 才动手替换，而副本永远 Ready 不了），连"修好了模板"都需要手动删 Pod 强制落地。本项目把这三个坑连同修复陷阱一起演练。

## What

StatefulSet 的三个特性构成三坑的根基：稳定的网络身份与存储（volumeClaimTemplates）、有序部署（序号 N-1 Ready 前 N 不创建）、分区滚动（updateStrategy.partition）。每个特性在变更场景下都会变成"看似失效"的故障源。

一句话心智模型：**StatefulSet 是一支排队进场的话剧演员——序号是出场顺序，volumeClaimTemplates 是入场的定制服装（量身定做后不改版），partition 是导演喊的"彩排到第几号"**。

服装不改版意味着老演员穿着旧装也能演完（数据不丢），卡位意味着前一个演砸后场必空，彩排意味着后面的演员先换新装。但和话剧不同的是，卡位的演员可以被"手动扶下场再上台"——这是排障时的关键补刀动作。

三坑真机实录（victim-db 真身下场，全程数据可验证）：

| 坑 | 注入 | 现场指纹 |
|:---|:---|:---|
| ① TEMPLATE | patch volumeClaimTemplates 的 SC | **API 直接拒绝**：`updates to statefulset spec for fields other than 'replicas', 'ordinals', 'template', … are forbidden`（拒绝原文逐字列出可变字段清单） |
| ② STUCK | db-0 readiness 改必败路径 | db-0 `0/1 Running` 持续不 Ready；**修复后仍卡死**——STS 等 not-Ready 副本自己 Ready 才替换它，必须手动删 Pod |
| ③ PARTITION | partition=1 + 镜像改 v2 | `db-0: victim-db:lab`（序号 <1 停留旧版）与 `db-1: victim-db:v2`（序号 ≥1 已灰度）**同屏共存** |

## When to Use

典型场景：改了 StatefulSet 的存储配置却"没生效"（先看 API 是否拒绝，再看 PVC 是否跟随）；扩副本永远差一个（前序卡位，看 0/1 的那个）；滚动更新走一半停住（partition 忘了归零——最容易被遗忘的灰度开关）。

何时不用：Deployment 的类似现象（没有 volumeClaimTemplates 与序号语义，病因完全不同，回 04/07 分诊）；PVC 本身的 Pending（那是项目 10 的卷绑定链路，STS 卡位是它的下游症状）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 重启碰运气 | 三坑全都不吃这套 | 从不 |
| 机理分诊（本项目） | API 拒绝原文/卡位现场/灰度对照各有实锤 | STS 变更异常一律先走这条 |
| 删 STS 重建 | 大手术（本项目 ① 的修复就是它），保数据靠 orphan 级联 | volumeClaimTemplates 真要改时 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（inject 会强制门禁）
- 本地已有 victim-db:lab 与 victim-db:v2 镜像（后者由 `docker tag victim-db:lab victim-db:v2 && kind load docker-image victim-db:v2 --name k8s-learn` 准备，PARTITION 灰度对照用）

① TEMPLATE 全程实录（patch volumeClaimTemplates 的 SC，看 API 怎么回应）：

```bash
cd troubleshoot/11_sts_traps
./sts.sh inject TEMPLATE
```

真实输出——API 亲自给出教科书答案，拒绝原文逐字列出可变字段：

```text
The StatefulSet "victim-db" is invalid: spec: Forbidden: updates to statefulset spec for fields other than 'replicas', 'ordinals', 'template', 'updateStrategy', 'revisionHistoryLimit', 'persistentVolumeClaimRetentionPolicy' and 'minReadySeconds' are forbidden
```

对照实验紧随其后：改"允许的字段"（template.image）滚动立即生效，而 db-0 的 PVC 与数据纹丝不动——**存储语义：volumeClaimTemplates 不可变，PVC 不跟随，这正是"数据绑定卷"的稳定性**。

② ③ 同一流程（`inject STUCK|PARTITION` → 观察 → `fix` → `verify`）。② 修复后若仍卡死是**预期现象**（STS 等 not-Ready 副本自己 Ready，fix 已内置删 Pod 补刀）；

③ 的灰度对照是本实验最直观的画面：`db-0: victim-db:lab` 与 `db-1: victim-db:v2` 同屏。

## How It Works

### 分诊决策树：三种"没生效"的机理对照

```text
StatefulSet 变更异常
│
├─ patch 被拒(The StatefulSet ... is invalid: spec: Forbidden ...) .. ① 不可变字段
│     拒绝原文即可变字段清单; 真要改存储 → 删 STS(--cascade=orphan)重建
├─ patch 成功但副本不 Ready / 扩容不动 .. ② 有序卡位
│     看 not-Ready 的前序副本; 修复模板后手动删 Pod 强制落地
└─ patch 成功但滚动只走一半 ............. ③ partition 灰度
      对照各序号镜像; partition 归零让灰度推进到全量
```

### 三坑指纹与修复对照表

| 指纹 | 机理 | 修复（含补刀动作） |
|:---|:---|:---|
| `spec: Forbidden: updates ... are forbidden` | ① volumeClaimTemplates 在不可变清单里 | 删 STS（`--cascade=orphan` 保留 Pod/PVC）→ 修正模板 → 重建接管 |
| 前序 `0/1 Running` 不 Ready、后续副本不出现 | ② 有序部署卡位 | 修探针 + **手动删 not-Ready Pod**（控制器不会替换它） |
| 低序号旧镜像、高序号新镜像同屏 | ③ partition 灰度未归零 | partition 归零 + 回写 manifest 真值 |

### 修复侧的死锁：为什么"改对了还要删 Pod"

STS 控制器替换 Pod 的前提是新 Pod 能 Ready（有序保证）。② 的副本探针必败 → 控制器等它 Ready → 它永远等不到 → 即使模板已修好，旧的坏 Pod 也原地不动。

**手动删 Pod 是等效 OnDelete 的标准补刀**——本项目 fix STUCK 内置这一步，修复后 rollout 才能走完。这与 06 的驱逐、04 的僵尸 Pending 同源：控制器不动手时，运维补刀。

### 数据连续性：三坑演练的验收底线

本项目全程用 victim-db 真身演练，kv 计数器（/data/kv.json 持久化在 PVC）贯穿始终：注入前后计数只增不减、① 的修复走 orphan 级联后数据原样接管。**PVC 不跟随模板变化**在这里从"陷阱"变成"保障"——这正是 StatefulSet 存储语义的一体两面。

## Pitfalls & Q&A

- **API 拒绝不等于白干**：拒绝原文列出全部可变字段，是官方给出的"变更能力地图"——比任何文档都准
- **修好模板 ≠ 修复完成**：STS 对 not-Ready 副本不替换（等它 Ready，永远等不到），必须手动删 Pod 补刀
- **partition 是灰度开关**：忘了归零，滚动永远停在半程；灰度期间低序号高序号镜像共存是正常画面
- **删 STS 的正确姿势**：`--cascade=orphan` 让 Pod/PVC 存活、重建后接管——直接 delete 会把 PVC 一起带走（数据没了）

Q1：① 的 API 拒绝与"改了没生效"是一回事吗？

不是。拒绝发生在 API 校验层（对象根本没变）；"改了没生效"通常指对象变了但行为没变——在 STS 的语境里那就是 ② 卡位或 ③ partition。先分清"被拒绝"与"被接受但不动"，方向才不会错。

Q2：volumeClaimTemplates 真要改 SC 怎么办？

唯一正路是项目 10 的 Q2 结论：PVC 的 SC 不可原地改 → 删 PVC 重建（或新建一套 STS + 新 PVC 迁移数据）。本项目演示的是"确认它不可变"（API 拒绝原文），迁移手术本身是数据工程，超出排障范畴。

Q3：② 里删 Pod 会不会丢数据？

不会——PVC 与 Pod 解耦，Pod 删除后 PVC 原地保留，新 Pod 挂回同一 PVC。数据连续性由 kv 计数器实测验证（bump 后只增不减）。

Q4：partition 灰度在生产怎么用？

金丝雀式滚动：partition=N 时先让高序号副本吃新版本，观察无恙再逐步调低 partition 到 0 全量推进。它比 Deployment 的 maxSurge/maxUnavailable 更适合有状态应用——序号即天然的"从后往前"灰度顺序。
