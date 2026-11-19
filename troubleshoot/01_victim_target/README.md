# 01 · victim 靶场：一条可被打断的链路与一张体检单

> 排障练习需要两个前置品：一个**故意可坏**的多组件应用，和一张**说真话**的体检单——坏了能看见，修好了有判据。
>
> 本项目搭建 victim 靶场（web + api + db + cronjob，含 PVC）与 baseline.sh 十项断言，它是后续 17 个故障项目的唯一载体与唯一治愈判据。读完本篇，你将掌握"注入（fault injection，人为往靶场制造故障，如删掉 api、改错配置）前先全绿"的纪律，以及每条断言失败时该从哪里下手。

## Background

没有靶场的排障练习有两个断点：故障不可复现（今天修的明天场景就没了），修复无判据（Pod 起来了就算修好？业务通了才算？全靠感觉）。练手的人往往在"我修好了吗"上自我感觉良好。

测试领域早有答案：被测系统（SUT）+ 断言套件。排障练习同理：victim 靶场是"病人"，baseline.sh 是"体检单"。病人身上所有后续伤口（17 个注入故障）都打在这条固定的链路上，体检单在注入前、修复后各跑一次——前全绿证明病人原本健康，后全绿证明伤口确已愈合。

## What

victim 靶场是一条四段链路：cronjob 每分钟写一次计数，数据经 web（入口反代）→ api（业务）→ db（KV 存储）落盘 PVC。任何一环出问题，链路都会在可观测的位置现形。

一句话心智模型：**victim 是病人，baseline 是体检单**——十项断言分别探"编排放置对不对、服务发现通不通、链路业务是否真通"三层。但和医院体检单不同的是，它只报"哪不正常"，不报"为什么"——定位原因仍是你的活，这正是排障练习本身。

![victim 靶场架构](images/victim_target.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages）](https://yong-huang.github.io/hands-on-kubernetes/troubleshoot/01_victim_target/images/victim_target.html)（或本地打开 [`images/victim_target.html`](images/victim_target.html)）。

## When to Use

典型场景：本清单项目 2-18 的全部故障注入与修复验收；学习任何"改了配置之后到底好没好"的验证需求；给别的实验当"多组件可观测对象"复用。

何时不用：学单个对象（Deployment/StatefulSet 语法）——labs/ 系列有专门的入门实验，靶场的价值在"多组件链路"，单对象用它过重。

同类方案对比：

| 载体 | 差异 | 什么时候选它 |
|---|---|---|
| 单 Pod 演示 | 一坏全坏，无链路概念 | 对象语法学习 |
| victim 靶场（本项目） | 四段链路 + 十断言体检单 | 排障演练（本清单全部项目） |
| mini-mart（mart/） | 十个微服务，功能完整 | 功能开发学习 |

## Quick Start

前置条件：

- kubectl 当前 context 指向 k8s-learn 集群（见 [labs/01](../../labs/01_setup_env/README.md)）
- 本机有 docker 与 Go 1.26+
- 若 Docker 重启过，kind 容器可能已停止：`docker start k8s-learn-control-plane k8s-learn-worker k8s-learn-worker2`

```bash
cd troubleshoot/01_victim_target
./victim.sh build     # 本地构建四镜像并装入 kind
./victim.sh deploy    # 分层部署，等 cron 首跑
./baseline.sh         # 体检
```

baseline 全绿的真实输出（注入任何故障前，它必须是这个样子）：

```text
[✓] A01 victim-db-0 Ready
[✓] A02 victim-api available 1/1
[✓] A03 victim-web available 1/1
[✓] A04 victim-fetch cron 3 分钟内有成功记录
[✓] A05 PVC data-victim-db-0 Bound
[✓] A06 endpoint victim-web 非空 (1)
[✓] A07 endpoint victim-api 非空 (1)
[✓] A08 endpoint victim-db 非空 (1)
[✓] A09 web 入口页可访问
[✓] A10 全链路 web→api→db 计数递增 (10 -> 11)

baseline: 10 ✓ / 0 ✗
```

**断言有效性验证**（本项目最重要的 3 分钟）：删掉 api，看体检单是否"说真话"——

```bash
kubectl -n victim delete deploy victim-api && ./baseline.sh
```

真实输出：恰好 A02 / A07 / A10 三条变红（api 的编排、endpoint、链路），其余七条保持绿色，每条红下面都跟着排查入口命令：

```text
[✗] A02 victim-api available 1/1
     └─ 排查入口: kubectl -n victim describe deploy victim-api; kubectl -n victim get events --sort-by=.lastTimestamp | tail -5
[✗] A07 endpoint victim-api 非空
     └─ 排查入口: kubectl -n victim get ep victim-api; kubectl -n victim get pod -l app=victim-api --show-labels
[✗] A10 全链路 web→api→db 计数递增
     └─ 排查入口: curl -s http://127.0.0.1:18099/api/counter 看返回（非数字=某一层报错）；再逐层: kubectl -n victim logs deploy/victim-api --tail=20

baseline: 7 ✓ / 3 ✗
```

若删除后超过 3 分钟才复跑，A04 也会变红（cron 的成功记录不再新鲜），属预期。

能精准指名 = 体检单可信。恢复：`kubectl apply -f manifests/20_api.yaml`，等 victim-api Ready 后再跑 baseline 应回到 10 ✓。日常拆场：`./victim.sh clean`。

## How It Works

### 十条断言各探哪段链路

| 断言 | 探什么 | 失败时最可能的故障域 | 第一现场命令 |
|:---|:---|:---|:---|
| A01 db-0 Ready | db Pod 自身 | 启动崩溃、PVC 挂载失败 | `describe pod victim-db-0` |
| A02 api available | api 编排层 | 崩溃循环、探针失败、配额拒绝 | `describe deploy` + `get events` |
| A03 web available | web 编排层 | 同上 | `describe deploy` |
| A04 cron 新鲜度 | **集群内**全链路定时探针 | 链路任一环断、cron 自身 | `get job,pod -l app=victim-fetch` + logs |
| A05 PVC Bound | 卷绑定链路 | StorageClass、容量、绑定模式 | `describe pvc`（看 Events） |
| A06-A08 endpoint | svc→pod 选择器链 | selector 失配、readiness 全 0 | `get ep` + `--show-labels` |
| A09 首页 | web 单点存活 | web 崩溃、端口错 | `logs deploy/victim-web` |
| A10 计数递增 | web→api→db 全链路写 | 任意一环（用 A09 对照缩小范围） | `curl /api/counter` + `logs deploy/victim-api` |

表内 kubectl 命令均为 `kubectl -n victim ...` 的缩写，照敲时补全前缀。

### 排查路径：用断言组合缩小包围圈

单条红看"最可能的域"，**组合红才是指纹**——这是后续 17 个项目的通用排查路径，现在就在靶场上养成：

- A09 ✓ 而 A10 ✗：web 自身健康，断点在 api 或 db（对照 A07：endpoint 空是"没就绪"，非空还断是业务层报错）
- A06-A08 全 ✓ 而 A04 ✗：service 发现正常，链路断在业务逻辑（去 fetch job 的 logs 看真实报错）
- A01 ✗ 且 A05 ✗：先修卷（db 没数据盘不会 Ready）；A01 ✗ 而 A05 ✓：db 自身崩溃（describe 看容器退出码）
- 修复永远遵循：一次只改一处 → 复跑 baseline → 复注原故障（证明修复与故障是因果关系，不是碰巧好了）

### 修复验收的完整闭环（后续项目的固定节奏）

本项目已经完整走过一遍：全绿（健康基线）→ 删 api（注入）→ 三红（故障确认）→ apply 20_api.yaml（修复）→ 全绿（治愈确认）。后续每个故障项目都是同一节奏，只是"伤口"换成真实故障、修复换你来做。

### 病人体内的故障接缝（为后续项目预留）

api 源码内置了环境变量接缝，后续项目用 `kubectl patch` 修改 manifests 中的环境变量来打开，无需改镜像：

- `PANIC_ON_START`：启动即崩
- `EXIT_AFTER_SEC`：定时退出
- `LEAK_MB_PER_REQ`：每请求泄漏
- `DB_ADDR`：指错依赖即死锁

把它们当作"病人已知的既往病史入口"。

## Pitfalls & Q&A

- **注入前不跑 baseline**：无法证明"病人原本健康"，修完说不清是修好了还是本来就好——纪律高于技术
- **本地端口撞车**：port-forward 选了 18099 这种冷门口（18080 曾被宿主机其他进程占用，断言全红却没一处指向真相）
- **fetch 首跑要等**：CronJob 每分钟触发，deploy 后 150 秒内无成功记录属正常等待，不是故障
- **四镜像全本地构建**：镜像源的 busybox/alpine 镜像层文件（blob，registry 里保存镜像每一层的二进制对象）下载残缺，会导致 kind load 失败（device-plugin 线实测教训），FROM scratch + 静态二进制是本仓库已验证路径

Q1：为什么 fetch/db 等组件全是无 shell 的静态 Go 二进制？
三个原因：镜像源拉不动 busybox；scratch 镜像体积小加载快；更重要的是——**无 shell 是真实生产形态**。

distroless（不含 shell 与调试工具的精简基础镜像）的"黑盒"排障正是 labs/26 的主题，靶场从第一天就按真实形态搭建。

Q2：A10 断言通过 port-forward 从本机发起，视角会不会失真？
会，且已知：port-forward 是单连接隧道，绕过了 ClusterIP/iptables 层——即 Service 的虚拟 IP 与节点上的包转发规则，port-forward 不经过它们。

集群内视角由 A04（fetch 在 Pod 网络里真实走 svc 域名）补齐。

两条视角互相印证，后续网络类项目（7-9）会在靶场外加 netshoot（预装抓包与网络排查工具的调试容器）双向验证。

Q3：为什么 counter 用"读改写"而不是 db 自增？
读改写让 /counter 的每次调用都真实穿越 web→api→db 三跳并落盘——断言探的是完整业务路径，不是任何一层自己的 mock。

Q4：靶场的 counter 数据在 clean 后会丢吗？
会，ns 整删连带 PVC。排障练习的语境下这是特性：每场练习从干净病人开始，计数从 0 涨；"数据不丢"类断言留给项目 11（StatefulSet）在**同一场练习内**做重启对比。
