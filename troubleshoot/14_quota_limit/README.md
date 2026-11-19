# 14 · Quota 与 LimitRange 拒绝：准入层的两种时序

> "扩容失败"有两层完全不同的拒绝：准入层（对象创建时直接 403，Pod 对象根本不存在）与调度层（对象存在但一直 Pending，项目 04 的地盘）。两层报错形态、排查入口、责任方全不同——混在一起看是排障事倍功半的头号原因。本项目在独立的 quota-lab 命名空间注入三种准入拒绝（cpu 超维、LimitRange 最小值校验、对象数上限），配齐拒绝原文与 describe quota 的 Used/Hard 对照表。读完本篇，你将能把"创建失败"按拒绝原文精确归因，并理解 LimitRange 默认值注入与配额校验的先后顺序。

## Background

配额类故障最常见的处理是把 ResourceQuota 删掉或把值调大十倍——症状消失，但配额保护的语义（防单团队吃光集群）也一并消失，下一次集群挤爆时没有任何防线。

误诊的原因是不知道拒绝的时序分层：准入拒绝发生在"对象创建的那一刻"（API 直接返回 403，错误文本随响应给出），调度拒绝发生在"对象已创建之后"（FailedScheduling 事件）。两者入口完全不同——前者看响应文本与 quota 表格，后者看事件（项目 04）。本项目只打准入层。

## What

准入层有两道关卡：ResourceQuota 按"已用 vs 上限"逐维度记账拒绝（requests.cpu、pods 数、对象数等），LimitRange 做"单容器的最小值/默认值"校验与注入。

顺序是 LimitRange 先（无 limits 的容器先被注入默认值）后 quota（注入后的值再过配额账）。

一句话心智模型：**ResourceQuota 是部门的预算表（Used/Hard 逐行对照，超行即拒），LimitRange 是单笔报销的报销单格式要求（低于下限直接打回）**。但和报销不同的是，预算表是实时的——删掉占坑的 Pod 立刻释放额度，不用等月底。

两道关卡连判时，报错长着后一道的脸（LimitRange 注入后过 quota 被拒时，报的是 quota 的错）。

三种准入拒绝指纹（真机实录，独立 quota-lab 命名空间）：

| 型 | 注入 | 拒绝原文（摘录） |
|:---|:---|:---|
| ① CPUQ | quota-eater 占满 requests.cpu=500m 后再建 100m Pod | `exceeded quota: lab-quota, requested: requests.cpu=100m, used: requests.cpu=500m, limited: requests.cpu=500m` |
| ② MINVIOL | 容器 cpu=10m 低于 LimitRange 的 min=25m | `minimum cpu usage per Container is 25m, but request is 10m` |
| ③ OBJCOUNT | pods 数已到 2 后建第 3 个 | `exceeded quota: lab-quota, requested: pods=1, used: pods=2, limited: pods=2` |

## When to Use

典型场景：团队 Pod 突然建不出来（先看响应是 403 还是 Pending——准入还是调度）；接手新 namespace 发现"有些 Pod 起得来有些起不来"（LimitRange 的 min/default 在背后偷偷注入）；扩容脚本批量失败且错误一致（配额维度超限）。

何时不用：Pod 已存在但 Pending（调度层，回项目 04）；Pod 建成后 OOM/驱逐（资源使用问题，05/06 的地盘）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 删 quota / 调大十倍 | 症状消失、防线报废 | 从不（紧急扩值也要限期复评） |
| 拒绝原文归因（本项目） | 超哪个维度、缺哪条格式一目了然 | 创建失败一律先走这条 |
| describe quota 全表通读 | 信息全但无结构 | 分诊后的补充核对 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（inject 会强制门禁）
- 本地已有 dialprobe:lab 镜像（09 产出；`docker images | grep dialprobe` 自查）

① CPUQ 全程实录（占满 cpu 维度后再建 Pod）：

```bash
cd troubleshoot/14_quota_limit
./quota.sh ensure              # 建 quota-lab + 三种配额
./quota.sh inject CPUQ         # quota-eater 占满 500m, 再建 100m Pod
./quota.sh state               # 第一现场: 拒绝原文 + Used/Hard 对照
```

真实输出（拒绝原文把账算给你看）：

```text
Error from server (Forbidden): pods "victim-cpu" is forbidden: exceeded quota: lab-quota, requested: requests.cpu=100m, used: requests.cpu=500m, limited: requests.cpu=500m
Resource      Used  Hard
--------      ----  ----
pods          1     2
requests.cpu  500m  500m
```

② ③ 同一流程（`inject NOLIMITS|OBJCOUNT`），② 的原文是 LimitRange 的 min 校验（`minimum cpu usage per Container is 25m, but request is 10m`——注意它没有 quota 字样）。

修复 = 释放占坑 Pod / 调整容器规格到 min 以上 / 评估后合理调大 quota 值，`./quota.sh verify`（新 Pod 创建成功 + quota 保留 + baseline 全绿）。`clean` 删测试 ns 全还原。

## How It Works

### 分诊决策树：从"创建失败"到超限维度

```text
Pod 创建失败（kubectl create/apply 的响应即第一现场）
│
├─ Error from server (Forbidden): exceeded quota ...
│   └─ 读原文的 requested/used/limited 三元组 + 字段名
│       ├─ requests.cpu=... → ① cpu 维度超限: 释放占坑 Pod 或调值
│       └─ pods=...         → ③ 对象数超限: 同上
├─ Error from server (Forbidden): minimum cpu usage ...
│   └─ ② LimitRange 的 min 校验: 提高容器规格(而不是调低 min)
├─ Pod 创建成功但一直 Pending ........ 不是本题, 回项目 04
└─ Pod Running 但 OOMKilled ......... 资源使用问题, 回项目 05
```

### 三型指纹与修复对照表

| 拒绝原文要素 | 关卡 | 责任方 | 修复 |
|:---|:---|:---|:---|
| `exceeded quota ... requests.cpu=100m, used=500m` | ① ResourceQuota cpu 维度 | 占坑者/配额规划 | 删占坑 Pod 或评估调大 quota |
| `minimum cpu usage per Container is 25m, but request is 10m` | ② LimitRange min 校验 | 业务方（规格写太抠） | 容器规格提到 min 以上 |
| `exceeded quota ... pods=1, used: pods=2` | ③ ResourceQuota 对象数 | 容量规划 | 清理僵尸 Pod 或调 pods 上限 |

`exceeded quota` 原文自带三元组（requested/used/limited）——拒绝理由的完整算术，逐字读懂就够，不需要猜。

### 准入 vs 调度：一张时序对照表

| | 准入拒绝（本题） | 调度拒绝（项目 04） |
|:---|:---|:---|
| 时点 | API 创建响应即 403 | 对象创建成功后卡 Pending |
| Pod 对象 | **不存在** | 存在 |
| 第一现场 | kubectl 的响应文本 | FailedScheduling 事件 |
| 责任方 | 配额/策略管理员 | 资源规划（或声明虚高） |

### YAML 关键字段为什么这么写

```yaml
# LimitRange: default 是"没写 limits 时的自动注入值"
limits:
- type: Container
  default: {cpu: 100m}          # 没写 limits -> 自动注入(然后才过 quota 账)
  defaultRequest: {cpu: 50m}    # 没写 requests -> 自动注入
  min: {cpu: 25m}               # 显式写的 requests 低于此 -> 创建即 403(② 型)
```

## Pitfalls & Q&A

- **LimitRange 注入在 quota 校验之前**：无 limits 的容器先被注入 default，注入后的值再过 quota 账——所以"容器没写 limits"的报错可能长着 quota 的脸（拒绝原文引用的是注入后的值）
- **quota 的 Used 是实时的**：删掉占坑 Pod 立刻释放额度，重建立即成功——不需要等任何周期
- **多维度 quota 逐维校验**：pods 数与 requests.cpu 同时存在时，先超哪个维度先报哪个（③ 实测中曾先撞 cpu 维度——清理占坑者后才轮到 pods 维度拒绝）
- **别把 verify 的"创建成功"理解成 Running**：准入通过只保证对象存在，Pod 可能仍因调度层原因 Pending——两层故障可以叠加

Q1：为什么 ③ 实测时先报的是 cpu 超维而不是 pods 超维？

准入校验逐维度进行且先到先报——quota-eater 占满 cpu 时，第 3 个 Pod 的 requests.cpu 也超维，cpu 维度先拒绝。清掉占坑者后，pods 维度的拒绝才显形。多维度配额的分诊要逐维排除。

Q2：LimitRange 的 min 校验拒绝与 quota 拒绝在原文上怎么区分？

min 拒绝的措辞是 `minimum cpu usage per Container is 25m, but request is 10m`——带格式语义（minimum/usage），没有 quota 字样与三元组。

看到 "minimum/maximum" 即 LimitRange，看到 "exceeded quota" 即 ResourceQuota。

Q3：default 注入会不会让"没写 limits"的 Pod 意外通过 quota？

会——defaultRequest/default 注入后容器有了资源记账值，quota 校验照常执行。所以"没写 limits"不是绕过 quota 的漏洞；反过来它也可能"注入出超 min 的值"救你一命（default 100m > min 25m）。

Q4：生产上配额值该怎么定？

从实测用量倒推：先无 quota 观察团队的稳态用量（metrics），取稳态峰值 ×1.5 做初始 hard，随业务增长复评。拍脑袋定小值只会制造持续的 403 噪音，把真正的容量问题淹没在配额告警里。
