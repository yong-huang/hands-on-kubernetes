# 08 · DNS 故障双面：Pod 侧误配 与 CoreDNS 侧破坏

> "api 连不上 db"这类故障有两面：一面是 Pod 自己的 DNS 配置坏了（dnsConfig 指向死服务器），一面是集群 DNS 服务本身坏了（Corefile 被改、CoreDNS 没了）。两面症状相似，但指纹原文完全不同——Go 解析器的错误原文就是分诊依据。
>
> 本项目注入三种真实 DNS 破坏（Pod 侧死 nameserver、Corefile 集群域改名、CoreDNS 副本清零），练习从解析器错误原文反推病灶在哪一侧。
>
> 读完本篇，你将拥有一张"错误原文 → 病灶侧别"的分诊表。

## Background

DNS 故障最容易被误诊：看到 `lookup xxx: no such host` 就去查 Service 名字拼没拼错，看到超时就重启 CoreDNS——两类病各开各的药，往往都没开对。

误诊的根源是不知道"解析请求被送到了谁手里、对方说了什么"。DNS 排障的第一现场在**解析器的错误原文**里：原文里带着服务器的 IP 与失败形态（no such host / timeout / refused），这就是把 Pod 侧误配与 CoreDNS 侧破坏劈开的那把刀。

## What

集群 DNS 的链路是两段的：Pod 按自己 resolv.conf（Pod 内的 DNS 客户端配置文件，其中 nameserver 行就是 DNS 服务器地址）发查询（默认指向 kube-dns 的 ClusterIP 10.96.0.10）。

kube-dns 这个 Service 沿用历史命名，后端就是 CoreDNS；CoreDNS 按 Corefile 的 zone 规则（每个配置段声明 CoreDNS 负责哪个域名后缀的解析，如 cluster.local）应答。

任何一段坏掉，`net.LookupHost` 的错误原文都会带着"发给谁、对方怎么说"的完整信息。

一句话心智模型：**错误原文是"退回的查询信封"——信封上的收件地址暴露了谁在处理，退回理由暴露了它怎么处理**。地址是 10.96.0.10（正常）却回 no such host = CoreDNS 侧；地址压根不是 10.96.0.10 或连应答都没有 = Pod 侧误配/CoreDNS 缺席。

但和信封不同的是，同一病灶可能给出多种理由（转发超时与拒绝交替出现），要以"出现了哪一族"来判断而非单封。

三型指纹（本机真机实录，探针双查询的原始错误原文）：

| 型 | 注入 | 错误原文（摘录） | 形态 |
|:---|:---|:---|:---|
| ① PODNS Pod 侧 | api 部署加 dnsConfig 指向死 IP | `lookup victim-db on 10.96.0.99:53: i/o timeout` | 超时（服务器 IP 可疑） |
| ② COREFILE CoreDNS 侧 | 集群域 cluster.local→cluster.faked | `lookup victim-db on 10.96.0.10:53: no such host` | NXDOMAIN（DNS 的"域名不存在"应答码，服务器正常） |
| ③ SCALE0 CoreDNS 缺席 | coredns 副本清零 | `lookup victim-db on 10.96.0.10:53: read: connection refused` | 拒绝（服务器正常） |

① 与 ②③ 的分界一眼可见：**错误里的服务器 IP 是不是 10.96.0.10**。②③ 同侧，靠第三态区分：应答了不存在（配置坏了）还是压根没人应答（服务没了）。

## When to Use

典型场景：Pod 大面积解析失败而部分 Pod 正常（Pod 侧差异）；全集群解析失败但 `get endpoints -n kube-system kube-dns` 有地址（CoreDNS 进程死了或配置坏了）；升级/改 Corefile 后解析开始出怪错（配置变更的第一嫌疑人）。

何时不用：只是单个 Pod 解析偶发失败且重试自愈（可能是并发 DNS 高峰丢包，观察即可）；网络策略拦截 53 端口的场景（那是项目 09 的 NetworkPolicy 病，错误形态同样是超时，但 describe netpol 可见）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 重启 CoreDNS | 症状可能消失，Corefile 病因留存 | 应急恢复（后接排障） |
| 错误原文分诊（本项目） | 三态指纹定侧别，定点修 | DNS 故障一律先走这条 |
| dig/@server 逐级探测 | 更细粒度但需要带工具的镜像 | 深挖单条解析路径 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（可用 `../01_victim_target/baseline.sh` 自查；inject 会强制门禁）
- 本机需要 Go 工具链与 Docker（ensure 构建 dnsprobe 探针镜像）

```bash
cd troubleshoot/08_dns_split
./dns.sh ensure             # 构建 dnsprobe + 备份 Corefile + 探针上线（双查询＝对短名 victim-db 与完整域名 victim-db.victim.svc.cluster.local 各解析一次，均 OK）
./dns.sh inject PODNS       # 注入 ①：Pod 侧死 nameserver
./dns.sh logs               # 第一现场
```

① 的真实输出（探针与 victim-api 同款 dnsConfig，错误原文带死 IP）：

```text
[0] 短名(victim-db): FAIL lookup victim-db on 10.96.0.99:53: read udp 10.244.1.164:58647->10.96.0.99:53: i/o timeout
[0] FQDN(victim-db.victim.svc.cluster.local): FAIL lookup victim-db.victim.svc.cluster.local on 10.96.0.99:53: read udp 10.244.1.164:46129->10.96.0.99:53: i/o timeout
```

同时 victim-api 的业务侧视角（真实日志，readiness 失败 → 0/1）：

```text
2026/11/16 15:27:12 waiting for db at victim-db (attempt 1): Get "http://victim-db/healthz": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
```

故障只落在被误配的 Pod 上，探针 Pod 照常 OK——**这就是"双面"分诊的活证据**。② ③ 同一流程（`inject COREFILE|SCALE0`），指纹见表格。

修复以 PODNS 为例（撤 dnsConfig 二件套）：

```bash
kubectl -n victim patch deploy/victim-api --type=json \
  -p='[{"op":"remove","path":"/spec/template/spec/dnsPolicy"},{"op":"remove","path":"/spec/template/spec/dnsConfig"}]'
```

②③ 的修复同理是各自的单字段（Corefile 回写由备份完成、coredns scale 回 2）；教学修完也可以 `./dns.sh clean` 一键还原三类故障。

然后 `./dns.sh verify`（探针双查询 OK + 60s 稳定 + baseline——01 项目 victim 靶场的体检脚本，10 项断言全绿即靶场健康——全绿）。

## How It Works

### 三态指纹分诊表：错误原文 → 病灶侧别

| 错误原文要素 | 病灶侧 | 修复方向 |
|:---|:---|:---|
| 服务器 IP ≠ 10.96.0.10（如 10.96.0.99）+ timeout | Pod 侧：dnsConfig/resolv.conf 被误配 | 撤 Pod 的 dnsConfig 覆盖 |
| 服务器 = 10.96.0.10 + `no such host` | CoreDNS 侧：Corefile 的 zone 规则坏了 | 还原 Corefile（ensure 有备份） |
| 服务器 = 10.96.0.10 + `connection refused`/无应答 | CoreDNS 侧：服务缺席 | scale 回副本数 |

排查路径三步：dnsprobe 的错误原文定侧别 → 侧内定位具体字段（Pod spec 的 dnsConfig / CoreDNS 的 Corefile 与副本数）→ 修复后用探针"双查询 OK"验收。

### Corefile 的热加载与延迟

CoreDNS 的 `reload` 插件默认每 30 秒检查一次 Corefile 变更，且 ConfigMap → 节点文件的传播由 kubelet 同步（最长约 60 秒）。

因此"改了 Corefile 之后"的故障显形最长要等一分多钟——本项目 inject 用临时探针轮询直到看到 FAIL，保证证据必然存在。修复后的生效同样有这个延迟，verify 内置了同样的等待容忍。

### dnsPolicy 与 dnsConfig：Pod 侧误配的入口

Pod 默认 dnsPolicy=ClusterFirst（继承节点 resolv.conf 指向 CoreDNS）。

一旦显式设置 `dnsPolicy: None` + `dnsConfig.nameservers`，Pod 的解析就完全脱离 CoreDNS 体系——nameserver 写错就是全域失联。

排查 Pod 侧 DNS 问题时，`kubectl get pod -o jsonpath='{.spec.dnsPolicy}{" "}{.spec.dnsConfig}'` 是第一现场。

### YAML 关键字段为什么这么写

```yaml
dnsPolicy: None                       # 脱离集群 DNS 体系（否则 dnsConfig 只能"追加"不能"替换"）
dnsConfig:
  nameservers: ["10.96.0.99"]        # 注入点：一个不存在的 IP, 所有查询 i/o timeout
```

## Pitfalls & Q&A

- **注入后的传播与 reload 延迟**：ConfigMap → 节点文件（kubelet 同步，最长 60s）→ CoreDNS reload（最长 30s）——注入与修复都要容忍这个双段延迟，本项目用临时探针轮询"直到看到 FAIL/OK"来消除不确定性
- **恢复的备份也可能已被污染**：本项目实录——第一次 clean 的回写失败后，ensure 重新备份时把"已损坏的 Corefile"备份成了"原版"，后续所有恢复都在恢复损坏状态。防线：ensure 的备份一旦存在不再覆盖（断链备份防污染）
- **kubectl run --overrides 的字段层级**：dnsPolicy/dnsConfig 是 Pod 级字段，写进 containers[0] 会被静默忽略——overrides 的 JSON 层级错了不报错，只会"没生效"
- **错误形态会混排**：Corefile 型实测中短名与 FQDN 分别给出 no such host 与 timeout 两种形态（reload 过渡期；短名要靠搜索域逐个后缀补全重试，FQDN（完整域名）直查不需要——两路差异也是指纹的一部分）——以"出现了哪一族"判断，别被单条样本带偏

Q1：为什么 ① 探针 Pod 与 victim-api 一个 OK 一个挂，就能断定是 Pod 侧？
两者同集群、同节点、同 images 仓库可达性，唯一差异是 dnsConfig——对照实验排除了 CoreDNS 侧全部嫌疑。这就是分诊的精髓：找同环境的健康对照组。

Q2：Corefile 改坏后 CoreDNS 自己日志里有线索吗？
有——reload 成功时日志出现 `Reloading`；zone 改名后本集群域名的查询会以 NXDOMAIN 应答并在日志中出现对应条目。

但日志定位的是"CoreDNS 做了什么"，而非"谁改的"——后者要靠变更审计或 diff 备份（本项目 ensure 的备份即为此设计）。

Q3：nslookup 的 SERVFAIL 形态在本项目里对应什么？
SERVFAIL 通常意味着 DNS 服务器应答了"解析失败"（上游转发故障、区域数据异常）。本项目三型恰好没造出这一形态——前向转发链（CoreDNS → 节点 resolv.conf → 上游）的故障会以它出现，留作你复测时顺手观察的扩展形态。

Q4：为什么修复后还要等一分多钟 baseline 才全绿？
三段延迟叠加：Corefile 还原 → CoreDNS reload（最长 30s）→ api Pod 从 crashloop 退避中恢复（上轮失败的退避最长 5 分钟）。验证脚本已内置这些等待与容忍，若仍红，按指纹表重新分诊——修复也可能修错方向。
