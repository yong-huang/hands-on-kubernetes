# 09 · NetworkPolicy 误拦截：看不见的墙

> "服务不通"里最诡异的一类：Endpoints 正常、Pod 全绿、日志无异常，链路就是断的——墙立在网络的"策略层"，三视图里看不见它。
>
> 本项目在 victim 靶场的 web→api 链路上注入三种真实的策略误拦截（deny-all 脚手架残留、白名单标签写错、egress 漏放 DNS），并用带标签/不带标签的双向拨号探针验证策略的实际边界。
>
> 读完本篇，你将能把"看不见的墙"从玄学变成一张策略清单上的具体条目。

## Background

遇到这种全绿断链，没见过策略墙的人只能在三视图之外乱猜：重启应用、重启 CoreDNS，甚至删光所有策略碰运气——症状消失但防线尽失。

网络策略类故障的痛苦在于**可观测性断崖**：应用层日志无异常、Endpoints 正常、探针全绿——三视图加起来也找不到断点，因为 NetworkPolicy 的拦截发生在内核包过滤层，被拦的包连"被拒绝的回执"都未必有（多数实现直接丢弃，客户端只能感知超时）。

常见的引入方式都是"无意的"：从文档抄来的 deny-all 脚手架忘了删、白名单标签手滑多打一个字母、只想限制 Pod 访问数据库却忘了 DNS 也走网络。本项目把三种无意全部复现，让每一堵墙都变成有名字、有出处的策略条目。

## What

NetworkPolicy 是白名单叠加语义的策略对象：podSelector 圈出"墙内的 Pod"，policyTypes 声明管哪个方向（Ingress/Egress），规则列表声明放行谁——**任何一条策略选中一个 Pod，未被显式放行的方向就全部默认拒绝**。没有策略选中 = 没有墙。

一句话心智模型：**每条 NetworkPolicy 是一张"名单+门"的告示——圈中的 Pod 从此只走名单上的门，其余的门全部焊死；多张告示的名单会合并，但"焊死的门"只会更多**。但和现实告示不同的是，墙是双向分面的：Ingress 挡入向、Egress 挡出向，同一个 Pod 可以被两堵独立的墙围住。

三型指纹（真机实录，注入均落在 web→api 链路，共享集群可逆）：

| 型 | 注入 | 现象组合（ep/Pod 全绿是共同背景） | 独有指纹 |
|:---|:---|:---|:---|
| ① DENYALL | deny-all 脚手架残留 | curl `000 超时`×3 | 无任何额外线索——全绿现场本身即最大线索 |
| ② MISLABEL | ingress 白名单标签写错 | curl `000 超时`；双向拨号探针：带 web 标签 FAIL、不带也 FAIL | 修复后带标签 OK/不带 FAIL 的边界翻转 |
| ③ EGRESSDNS | egress 白名单漏放 DNS | api Pod `0/1` 重启循环 + 日志 `no such host` + **无策略探针解析 OK** | "探针正常但受害者解析失败"= 病在受害者的 egress |

## When to Use

典型场景：三视图全绿但链路断（①② 类的墙）；单个 Pod 的解析突然失败而探针 Pod 一切正常（③ egress 侧的墙——与项目 08 形成"DNS 症状、策略根因"的交叉案例）；换集群/换 CNI 后"原来能通现在不通"（策略执行层换了，规则没变语义变了）。

何时不用：Endpoints 已经异常（那是项目 07 的 Service 层病，先查名册再查墙）；Pod 在 CrashLoop（项目 02 分诊）；节点级内存压力引发的驱逐（项目 06）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 删光策略了事 | 症状消失但防线尽失 | 从不（应急除外，需限期重建） |
| 边界探针 + 策略清单对照（本项目） | 定位到具体条目，修策略不删策略 | 策略故障一律先走这条 |
| CNI 厂商的可视化工具 | 图形化展示策略效果 | 大规模策略治理的长期方案 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（可用 `../01_victim_target/baseline.sh` 自查，全绿再开工）
- 本机需要 Go 工具链、Docker 与 kind CLI（dialprobe 探针镜像需本地构建并 kind load）
- **kindnet 探活**：ensure 第一步会自动验证本环境的 CNI（Container Network Interface，集群网络与策略的执行插件）真实执行 NetworkPolicy（kind v0.20+ 默认 kindnet 已支持；未通过的集群需要换 Calico/Cilium 类 CNI）

① DENYALL 全程实录（deny-all 脚手架残留，全断）：

```bash
cd troubleshoot/09_netpol_wall
./netpol.sh ensure             # 构建探针镜像 + 探活 kindnet(失败则本环境做不了本项目)
./netpol.sh inject DENYALL     # 注入
./netpol.sh state              # 第一现场: 策略清单 + ep/Pod 全绿对照 + 客户端实测
./netpol.sh probe              # 双向验证: 同镜像双探针, 带/不带标签对照
```

第一现场的真实输出（节选；netpol 清单段与 ep 段略）：

```text
=====> [state] 第一现场: netpol 清单 + ep/Pod 全绿对照 + 客户端实测
NAME                         READY   STATUS    RESTARTS       AGE
victim-api-d8fb494b5-jvlnx   1/1     Running   13 (31m ago)   61m
  curl#1: 000(Operation timed out after 5002 milliseconds with 0 bytes received)
  curl#2: 000(Operation timed out after 5002 milliseconds with 0 bytes received)
  curl#3: ……（略）
```

RESTARTS 13 是此前实验残留的计数，本型注入不引发重启——这正是"全绿"的一部分。

双向探针的真实输出（deny-all 期间，连"放行标签"也一并被拒——这就是 deny-all 的全部含义）：

```text
  [probe-allow label=app=victim-web] [0] dial victim-api:80: FAIL dial tcp 10.96.197.74:80: i/o timeout
  [probe-deny label=probe=temp] [0] dial victim-api:80: FAIL dial tcp 10.96.197.74:80: i/o timeout
```

修复 = 把"表达错误的策略"换成"表达正确意图的策略"——修复后探针边界翻转：带 web 标签 OK、不带 FAIL：

```bash
kubectl -n victim apply -f manifests/fixed-allow.yaml
kubectl -n victim delete netpol broken-deny-all   # 名字来自 state 里 get netpol 的 NAME 列
```

实测输出：

```text
  [probe-allow label=app=victim-web] [2] dial victim-api:80: OK
  [probe-deny label=probe=temp] [0] dial victim-api:80: FAIL dial tcp 10.96.197.74:80: i/o timeout
```

然后 `./netpol.sh verify`（baseline——01 项目 victim 靶场的体检脚本，10 项断言（A01–A10：db/api/web 就绪、cron 新鲜度、PVC、endpoints、全链路计数）全绿 + NetworkPolicy 仍在——修复≠删光）。

收尾 `./netpol.sh clean`（一键删策略+恢复全绿）。② ③ 同一流程（`inject MISLABEL|EGRESSDNS`），指纹见表格；卡住看 `hint`。

## How It Works

### 分诊决策树：从 Endpoints/Pod 现场到具体条目

```text
web→api 不通（curl 经 port-forward 观察）
│
├─ get netpol 清单为空 ........................... 不是策略病, 回 07/08 分诊
├─ 清单有策略: 逐条读三要素
│   ├─ podSelector 圈中了 victim-api? ............ 圈中了才与本案有关
│   ├─ policyTypes 含 Ingress 且 ingress 拒一切? . ① deny-all 残留
│   ├─ ingress.from 的标签逐字比对 Pod labels .... ② 白名单标签写错
│   └─ policyTypes 含 Egress 且 to 漏了 53 端口 .. ③ egress 漏放 DNS
│
└─ 双向探针验证边界: 带"应被放行标签"的探针通不通
    ├─ 不通 => 策略没放行它(名单残缺) .......... 修正放行规则
    └─ 通 => 边界在别处, 继续读下一条策略
```

### 三型指纹与修复对照表

| 指纹组合 | 病因 | 修复（改策略，不删策略） | 验收证据 |
|:---|:---|:---|:---|
| 全绿 + 000 超时 + 双探针双 FAIL | ① deny-all 残留 | 换成 fixed-allow（放行 web→api:8080） | allow 探针翻 OK、deny 探针仍 FAIL |
| 全绿 + 000 + 双探针双 FAIL（修复后边界翻转） | ② 白名单标签写错 | 修正 from 标签 | 同上 |
| api 0/1 + 日志 no such host + 无策略探针解析 OK | ③ egress 漏放 DNS | egress 补放 kube-dns:53 或删 egress 限制 | api Ready、探针解析 OK |

### 边界探针：用"同镜像不同标签"证明策略边界

dialprobe 是一个只会拨 TCP 的静态二进制——同一镜像跑两个 Pod，一个带 `app=victim-web`（策略放行的标签）、一个带 `probe=temp`（未放行）：能通与不能通的差异**就是策略的实际边界**，与策略 YAML 里"想表达什么"无关。

修复验收的证据正是这组对照的翻转：修复前双 FAIL（①）或边界错误（②），修复后 allow=OK、deny=FAIL。

### YAML 关键字段为什么这么写

```yaml
policyTypes: [Ingress]            # 只写 Ingress = 不管出向(egress 无策略=全放行)
ingress:
- from:
  - podSelector:
      matchLabels: {app: victim-web}   # 标签逐字比对——多一个字母就是一堵只放行"幽灵"的墙
  ports:
  - {protocol: TCP, port: 8080}   # 不写 ports = 放行该来源的所有端口(过宽)
```

## Pitfalls & Q&A

- **探活先行**：kindnet（kind 集群默认自带的 CNI——Container Network Interface，集群网络与策略的执行插件）对 NetworkPolicy 的支持随 kind 版本变化，先跑 ensure 的 deny-all 探活再开工——不执行策略的集群上整个项目"什么都不会发生"
- **重启循环是持续症状**：③ 注入后 victim-api 一启动就解析失败（waitForDB 拨 victim-db 报 no such host）、无监听即被 liveness 杀掉重启——Deployment 会不断重建 Pod，每次落地都复现同一失败，症状稳定而非偶发
- **deny-all 的正确写法**：`policyTypes: [Ingress]` 之下，`ingress: []`（空数组）与"干脆不写 ingress 字段"效果相同——都是拒绝所有入向；把"拒绝"翻转成"放行"的是一条空规则 `ingress: [- {}]`（=放行一切来源与端口）——一字之差、语义相反，抄脚手架时最容易翻车的地方
- **Egress 策略的隐藏代价**：一旦 egress 策略选中 Pod，出向全默认拒绝——DNS（53 端口）不显式放行，Pod 立刻"解析失联"，症状与 DNS 故障一模一样

Q1：为什么 ③ 里探针解析 OK 而 victim-api 解析失败——同一个集群同一个 DNS？
egress 策略只圈中了 `app=victim-api` 的 Pod——探针 Pod 不在墙内，它的 DNS 正常；victim-api 的 DNS 查询被自己的 egress 策略拦截。

**墙只围被选中的 Pod**，这就是侧别判断的依据。

Q2：ingress 白名单会不会把 DNS 应答也挡掉？
不会——api 发起的 DNS 查询是 api→kube-dns 方向的出向流，DNS 应答是该流的回程，多数 CNI 按"已建立流"放行回程。所以 ② 型注入后 victim-api 的日志没有出现解析失败。

但若 CNI 实现不同或有双向策略，就会出现"DNS 症状、策略根因"的交叉——本项目 ③ 就是它的出向版。

Q3：修复后为什么坚持"策略仍在"才算验收？
删光策略 = 拆掉防线换来的绿灯，下次有人再把 deny-all 贴回来就没有任何防线可依。验收的绿灯必须来自"表达正确意图的策略"——这才是生产可交付的修复。

Q4：怎么防止下次再把 deny-all 脚手架贴回来？
策略评审 + 边界探针纳入 CI：每次 apply NetworkPolicy 后自动跑一组带标签探针的连通性断言（本项目 probe 子命令即为此设计），断言不过则回滚策略。

把"看不见的墙"变成"发布流水线上看得见的红灯"。
