# 07 · Service 不通五连：web→api 链路的五种断法

> "服务不通"是排障工单里最高频的一句话，但一句话背后至少藏着五种不同的病——而且 kubelet 与镜像仓库这次都帮不上忙（没有崩溃、没有退出码，注入只是改字段，链路是静默断掉的）。
>
> 本项目在 victim 靶场的 web→api 链路上注入五种真实断法（选择器改错、targetPort 改错、探针必败、副本清零、服务端口改错），练习用 Endpoints/Pod/Service 三视图组合指纹把病各归各案。读完本篇，你将能把"不通"拆成一张可路由的诊断表。

## Background

没有分诊表时，"服务不通"的处理全靠重试与换姿势：删 Pod、重启 Deployment、改 YAML 再 apply——五选一地碰。运气好症状消失，但病因没动，下一个环境复发；运气不好，五个字段改了四个，真正错的那一个还被"顺手修好"掩盖了。

分诊的物理基础是链路的分段可观测性：client → Service 的 port → targetPort → Pod 容器端口，每一跳都有独立的可观测证据——Endpoints 对象记录"哪些 Pod 被选中、在哪个端口"，Pod 列表记录"谁活着、是否 Ready"。

Service 不通时，这三视图的**组合**比任何单一视图都能更精确地定位断点。

## What

本项目把 victim-api 的 Service/Deployment 各注入一次单字段破坏，五种病的现场组合互不相同。判读的第一把尺子：**客户端经 web 访问 /api/counter 时，先分"立刻失败"还是"超时"**——立刻失败说明某段被快速拒绝（①②③④），超时说明入口约定断了（⑤）。

具体归型以指纹表与决策树的 ep/Pod 现场为准。

一句话心智模型：**Endpoints 是 Service 的"点名册"——名字写错（selector）、点名标准改了（readiness）、人不在（副本清零）都会让点名册变空；而端口错配是另一种病：名册完好，但电话号码拨错了**。

但和点名册不同的是，它每秒钟都在重写——注入后的最初几秒是"规则同步窗口"，看到的可能是旧账。

三视图组合指纹表（全部为 chaos 前真机实录）：

| 型 | 注入 | `get ep victim-api` | api Pod | 客户端经 web |
|:---|:---|:---|:---|:---|
| ① SELECTOR | svc 选择器 app 值改错 | `<none>` | `1/1 Running` | 502 |
| ② TARGETPORT | targetPort 8080→9999 | `podIP:9999`（有地址但端口错） | `1/1 Running` | 502 |
| ③ READYNESS | readiness path→/nope | `<none>` | `0/1 Running`（readiness 探针必败所致） | 502 |
| ④ SCALE0 | replicas=0 | `<none>` | 无 Pod | 502 |
| ⑤ SVCPORT | svc port 80→81 | 三个 ep 全部正常 | 全部 `1/1 Running` | **000 超时（唯一"现场全绿但断"的一型）** |

## When to Use

典型场景：发布后业务突然不通（多半是 ② targetPort 或 ③ 探针随发布改坏了）；换镜像仓库/改部署模板后 404 或拒绝（① 选择器与标签失配）；整个命名空间集体超时而 Endpoints 全绿（⑤ 端口约定断了——最隐蔽的一型）。

何时不用：客户端直连 Pod IP 也超时（可能是项目 08 的 DNS 或项目 09 的网络策略，先确认名字解析这层）；Pod 在 CrashLoop（先做项目 02 分诊——活着才有"不通"可言）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 盲目重启 Deployment | 症状可能消失，病因留存 | 从不 |
| 三视图组合分诊（本项目） | 五种病各归各案，定点修 | Service 断链一律先走这条 |
| 端到端拨测（黑盒监控） | 只知道"断了"，不知道"哪断了" | 长期值守补充，不做定位主力 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn；victim 靶场（项目 01 部署的练习环境，位于 ../01_victim_target，含 web/api/db）健康——若 inject 提示 "baseline 不绿，拒绝注入"，先完成项目 01 使其全绿
- 本地无特殊镜像需求（全部注入只是改字段，不构建镜像）

① SELECTOR 全程实录（selector 的 app 值改错一个字母）：

```bash
cd troubleshoot/07_svc_blackhole
./svc.sh inject E1
./svc.sh state          # 第一现场
```

```text
--- kubectl get ep (连通性第一现场) ---
NAME         ENDPOINTS   AGE
victim-api   <none>      34h
……（中略：victim-web/victim-db 两条 ep 与 pods 段，均正常）
--- svc 关键字段 (selector / port->targetPort) ---
selector={"app":"victim-apix"}  port=80 -> targetPort=8080
```

`ep <none>` + Pod 明明 `1/1 Running`——名册空了但人还在，问题必然出在"点名标准"上：svc 的 selector 与 Pod 的 label 逐字比对，`victim-apix` 对 `victim-api`，一个字母之差。

修复 = 把 selector 改回真值（二选一）——手工归位：

```bash
kubectl -n victim patch svc/victim-api --type=json \
  -p='[{"op":"replace","path":"/spec/selector/app","value":"victim-api"}]'
```

或一键回写真值（原理见 Pitfalls）：`./svc.sh clean`。然后验收：

```bash
./svc.sh verify          # baseline 十项全绿（verify 只验收、不代修）
```

②-⑤ 同一流程（`inject E2..E5` → `state` → `client`），各型的指纹差异见 How It Works 对照表。卡住看 `hint`；盲诊自测用 `inject QUIZ`（随机注入不报类型）+ `reveal`（对答案）。

## How It Works

### 分诊决策树：从 Endpoints/Pod 现场到具体字段

```text
web→api 不通（curl 经 port-forward 观察）
│
├─ get ep victim-api 为 <none>
│   ├─ api Pod 1/1 Running ................ ① selector 失配（人在名册外）
│   ├─ api Pod 0/1 Running ................ ③ readiness 必败（活着但不接客）
│   └─ api Pod 不存在 ..................... ④ 副本清零（没人可点名）
├─ get ep 有地址但端口 ≠ 8080 ............. ② targetPort 错（名册完好号码错）
└─ ep/Pod 全绿仍不通（000 超时）........... ⑤ svc port 改错（入口约定断了）
```

### 五型指纹与修复对照表

| 指纹组合 | 病因 | 修复（一处字段） | 修复后 |
|:---|:---|:---|:---|
| ep `<none>` + Pod `1/1` | ① svc selector 与 Pod label 失配 | selector 的值归位 | ep 出现地址、baseline 全绿 |
| ep 有地址但 `:9999` | ② targetPort 指向不存在的容器端口 | targetPort 归位 8080 | 拨号成功、计数递增 |
| ep `<none>` + Pod `0/1 Running` | ③ readiness 探针必败 | probe path 归位 /healthz | Pod 1/1、ep 恢复 |
| ep `<none>` + 无 api Pod | ④ 副本被清零 | replicas 归位 1 | 新 Pod Ready |
| 全绿但客户端超时 | ⑤ svc port 被改、客户端还在打旧端口 | svc port 归位 80 | 全链路 200 |

### 症状为什么会延迟显现：web→api 的长连接复用

本项目实录中撞见一个真实特性：web→api 之间由连接池（Go http.Transport 默认复用已建立的 TCP 连接，空闲 90 秒才关闭）维护的长连接，在 endpoints 清空后**仍能继续工作约 90 秒**——注入后的头几秒客户端甚至返回 200，旧连接在"伪装健康"。

本项目 client 子命令因此固定先重启 web 冲掉连接池，再观察新建连接的真实症状。生产排查同理：看到"时好时坏"，先想连接池。

### 五型在一字段上的分岔

| 注入字段 | svc port | targetPort | selector | readiness | replicas |
|:---|:---|:---|:---|:---|:---|
| E1 | 80 ✓ | 8080 ✓ | ✗ apix | /healthz ✓ | 1 ✓ |
| E2 | 80 ✓ | ✗ 9999 | ✓ | /healthz ✓ | 1 ✓ |
| E3 | 80 ✓ | 8080 ✓ | ✓ | ✗ /nope | 1 ✓ |
| E4 | 80 ✓ | 8080 ✓ | ✓ | /healthz ✓ | ✗ 0 |
| E5 | ✗ 81 | 8080 ✓ | ✓ | /healthz ✓ | 1 ✓ |

每行只有一个 ✗——这就是"最小修复只改一处"的物证。

## Pitfalls & Q&A

- **注入后的最初几秒是同步窗口**：endpoint 控制器与转发规则各需数秒，刚注入就 curl 可能从旧路径漏过去拿到 200——等待十几秒再看，或重试两次
- **keep-alive 伪装健康**：web→api 的长连接在 endpoints 清空后仍工作约 90 秒，"时好时坏"的体感多半来自它；client 子命令已固定重启 web 冲池
- **patch 过的 list/选择器字段，apply 管不到**（项目 04 同族陷阱）：本项目 clean 因此先用 json patch 把 svc 的 selector/port/targetPort 与 deploy 的滚动策略字段（maxUnavailable/maxSurge）逐字段打回真值，再 apply manifest
- **`get ep` 的 v1 Endpoints 已废弃**（1.33+ 提示用 EndpointSlice）：排查方法不变，`kubectl get endpointslice -n victim` 可看到等价的分片视图

Q1：为什么 ①-⑤ 的客户端报错不是"明确指出哪个字段错了"的应用层报错？

ClusterIP（Service 在集群内的虚拟 IP，客户端实际拨号的地址）没有可用后端时，kube-proxy（每个节点上维护 Service 转发规则的组件）的 iptables（Linux 内核包过滤防火墙）规则把包丢弃或拒绝，客户端只能感知"连不上"；

语义化的错误（502）来自 web 反向代理的转述。

**越接近客户端的错误码越模糊，越靠近现场的事件原文越精确**——这正是"到现场去"的理由。

Q2：② 的 Endpoints 里为什么还能看到地址？

Endpoints 记录的是"selector 选中的 Pod + targetPort 解析结果"。

targetPort 是数字时 endpoint controller 直接采信，并不会先验证容器是否真的监听那个端口——名册上写了个错的电话号码，拨过去才听见"空号"（connection refused）。

Q3：⑤ 为什么所有现场全绿？它断在哪一层？

svc port 80→81 后，客户端仍按约定打 :80——但 ClusterIP 上 80 端口的 iptables 规则已随 patch 消失，包被静默丢弃。

ep/Pod 记录的是"后端侧"的事实，而断裂发生在"入口约定"上——这正是它成为五型中最隐蔽一型的原因：必须主动对照 svc 的 port 与客户端的拨号端口才能发现。

Q4：① 的 selector 改错后，为什么 Pod 完全不受影响？

selector 是 Service 视角的"点名标准"，改它不影响 Pod 的任何运行时状态——Pod 照常运行、探针照常通过，只是不再被点名列入 Endpoints。

反向同理：给 Pod 换 label 也不影响运行。Service 与 Pod 之间唯一的纽带就是这套标签，断了就是"查无此人"。
