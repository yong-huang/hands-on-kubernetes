# 13 · RBAC 403 全链路：三种权限病与一张三要素链

> "Forbidden" 是排查链路上最清晰的故障信号之一——403 原文里的 User 名直接告诉你"以谁的身份被拒"，而权限判定本身是可静态推演的：SA（谁）→ RoleBinding（接谁）→ Role（做什么、在哪里），三环缺一即断。本项目给巡检角色注入三种真实权限病（Role 缺动词、RoleBinding 接错人、Role 建错命名空间），用 `kubectl auth can-i` 与 API 原文把病各归各案。读完本篇，你将能从一条 403 消息里读出"断了哪一环、补哪一环"。

## Background

403 的处理现场常见两种徒劳：一是"再跑一次试试"（权限判定是纯静态的，重试一万次结果不变）；二是把 Role 权限全开成 `*`（症状消失但权限模型报废，安全审计直接红牌）。

误诊的根源是把 403 当黑盒。它其实是白盒：原文里的 User 字段、请求的 verb/resource/namespace，与 RBAC 三要素链逐环对照，缺哪一环一目了然。

本项目把三种断环各造一次，配齐 can-i 与 API 原文两路证据。

## What

RBAC 的判定链是三环：ServiceAccount 回答"谁在请求"，RoleBinding 把某个 Role 接到某个 SA 上（subjects ↔ roleRef 两处都可能接错）。

Role 用 rules 数组声明"对哪个 apiGroup 的哪个 resource 允许哪个 verb"，且 Role 是命名空间作用域（建错 ns 等于没有）。

一句话心智模型：**RBAC 三要素链是"代言链"——SA 是演员，RoleBinding 是经纪合同（合同上写演员名与签约剧目），Role 是剧目清单（在哪个舞台演什么戏）**。合同演员名写错=没人代言；剧目清单少了动作=戏演不了；清单建错舞台=白写。

但和演艺合同不同的是，判定是纯静态的：`kubectl auth can-i` 随时可以离线推演，不用真的去 API 蹦一下。

三病指纹（真机实录，inspector SA 全程代言）：

| 病 | 注入 | `auth can-i` | API 403 原文（摘录） |
|:---|:---|:---|:---|
| ① NOVERB | Role verbs list→get | `no` | `pods is forbidden: User "system:serviceaccount:victim:inspector" cannot list resource "pods" ...` |
| ② WRONGSA | RoleBinding subjects 名字写错 | `no` | 同上（身份对、绑没接上——要看 RoleBinding 而不是 Role） |
| ③ WRONGNS | victim 的 Role 被删（作用域丢失） | `no - RBAC: role.rbac.authorization.k8s.io "pod-reader" not found` | 同 ① 形态 |
| ☆ 额外 | 空 token（无身份） | —— | `User "system:anonymous" cannot list ...`（User 名暴露"匿名被拒"） |

## When to Use

典型场景：巡检 cronjob 突然全报 Forbidden（有人改了 Role/RoleBinding）；新服务接 SA 后 403（三环逐查）；跨 namespace 操作被拒（Role 是 ns 作用域，跨 ns 要 ClusterRole）。

何时不用：Pod 启动失败的 401（token 过期/投影未挂载，是认证层不是授权层）；网络层连不上 API server（403 都收不到，先查连通性）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 全开 `verbs: ["*"]` | 症状消失、权限模型报废 | 从不（应急 30 分钟内要还债） |
| 三要素链分诊（本项目） | 定位断环，最小修复 | 403 一律先走这条 |
| kubectl-who-can 类工具 | 反查"谁能做什么" | 大集群权限盘点 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康
- 无镜像构建需求（探针 Pod 复用 victim-api 镜像做"SA 代言人"，实际验证靠 auth can-i 与带 token 的 API 调用）

① NOVERB 全程实录（Role 缺 list 动词）：

```bash
cd troubleshoot/13_rbac_403
./rbac.sh ensure               # 建 inspector SA + Role(list pods) + RoleBinding
./rbac.sh inject NOVERB        # Role 的 list 改成 get
./rbac.sh can-i                # 第一现场
```

真实输出——can-i 一票否决，API 原文指认身份与缺失动词：

```text
=====> [can-i] 第一现场: auth can-i --as=system:serviceaccount:victim:inspector
no
--- 403 原文(模拟探针调用) ---
pods is forbidden: User "system:serviceaccount:victim:inspector" cannot list resource "pods" in API group "" in the namespace "victim"
```

修复 = 补回 list 动词：

```bash
kubectl -n victim patch role pod-reader --type=json \
  -p='[{"op":"replace","path":"/rules/0/verbs","value":["list"]}]'
./rbac.sh verify      # can-i=yes + baseline 全绿
```② ③ 同一流程（`inject WRONGSA|WRONGNS`），② 修 RoleBinding 的 subjects、③ 重建 victim 的 Role；卡住看 `hint`。`clean` 删除全部 RBAC 测试对象。

## How It Works

### 分诊决策树：从 403 原文到断环定位

```text
403 Forbidden
│
├─ 读原文的 User 字段（以谁的身份被拒）
│   ├─ system:anonymous ................. token 没带上/无效 → 查认证层(SA token)
│   └─ system:serviceaccount:<ns>:<name> .. 身份有效 → 授权层三环
│
└─ 三环静态推演（can-i --as=<SA> 快速复现）
    ├─ Role 里有没有这个 verb+resource? ... 没有 → ① 补 verbs
    ├─ RoleBinding 的 subjects 有这个 SA? . 没有 → ② 改 subjects 名字
    └─ RoleBinding 的 roleRef 指向的 Role 存在且在正确 ns? 否 → ③ 重建 Role
```

### 三病指纹与修复对照表

| 指纹（can-i / 原文 / 配置侧） | 断环 | 修复（核心一步） |
|:---|:---|:---|
| Role verbs 只有 get + 403 写 cannot list | ① Role 缺动词 | patch role 的 verbs 补 list |
| can-i=no 但 Role 看着没错 | ② Binding 没接上 | 对照 RoleBinding subjects 的 SA 名逐字改回 |
| can-i 报 `role "pod-reader" not found` | ③ Role 作用域丢失 | 在正确 namespace 重建 Role |

### 403 原文里的四要素

403 原文一句话包含四要素：身份（User）、动词（cannot list）、资源（resource pods）、作用域（namespace）：

```text
pods is forbidden: User "X" cannot list resource "pods" in API group "" in the namespace "victim"
```排查时把它拆成这四块，与三要素链逐环对照：身份对不对（认证层）、动词在不在 Role 里（①）、Binding 接没接上（②）、Role 在不在正确的 ns（③）。

### YAML 关键字段为什么这么写

```yaml
subjects:
- kind: ServiceAccount
  name: inspector            # ② 的注入点: 拼错一个字母, 代言链断在中间
  namespace: victim          # SA 所在 ns——RoleBinding 引用 SA 是跨 ns 查找的
roleRef:
  kind: Role
  name: pod-reader           # ③ 的注入点: 指向的 Role 必须与 Binding 同 ns
```

## Pitfalls & Q&A

- **can-i 与 API 调用可能给不同精度的答案**：can-i 的 no 是纯静态判定；带原文的 403 还有身份信息——两路证据合用，别只信一路
- **RoleBinding 悬空不报错**：roleRef 指向不存在的 Role 时，Binding 对象照样创建成功（describe 会显示缺 Role），流量侧表现为"绑定在但权限无"——静态对象存在≠链路通
- **SA 名字全局无校验**：subjects 里写错 SA 名不会创建失败（引用是字符串），只会在生效时"无人代言"——又一处静默故障
- **anonymous 403 是独立指纹**：`User "system:anonymous"` 说明请求根本没带有效 token——先修认证（SA token/挂载），别在 RBAC 里打转

Q1：can-i 的 --as 会不会被 RBAC 本身限制？

--as（impersonation）是管理员权限的另一个维度（默认 cluster-admin 可用）；练习环境里你的 kubeconfig 就是 admin，直接可用。生产排查时需要 impersonate 权限或让应用方自己跑。

Q2：③ 为什么不直接把 RoleBinding 的 roleRef 改成 default 的 Role？

roleRef 不可变（创建后不能改）——改 RoleBinding 的"指向"必须删了重建。这与项目 10 Q2 的 storageClassName 不可变是同一设计哲学：引用关系的变更等价于语义变更，K8s 选择让你显式重建。

Q3：为什么 NOVERB 与 WRONGSA 的 403 原文一模一样？

因为它们都表现为"该用户没有 list 权限"——API 层不区分"Role 少了动词"与"Binding 没接上"（对调用者这二者等价）。分诊必须看配置侧：Role 的 rules 与 RoleBinding 的 subjects 逐字比对，原文给不出环位。

Q4：生产上怎么防"巡检角色突然 403"？

GitOps 管 RBAC（Role/RoleBinding 走声明式仓库，变更可审计可回滚）+ can-i 探针纳入监控（巡检 Job 启动前先 can-i 自检，无权限直接报警而不是等 403 刷屏）。
