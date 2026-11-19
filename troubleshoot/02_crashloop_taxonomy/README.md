# 02 · CrashLoopBackOff 四型分类：同一种症状，四种死因

> CrashLoopBackOff 是 Kubernetes 最常见的故障现象，但它只是"这个容器反复死"的分诊台标签，不是诊断书。
>
> 本项目在 victim 靶场上注入四种真实死因（启动 panic、定时退出、探针误配、依赖死锁），练习用两处第一现场——`logs --previous` 与 describe Events——把症状分流到具体死因并完成修复。读完本篇，你将拥有一套可复用的崩溃分诊动线：先看临终日志，再看杀机事件，组合指纹锁定类型，然后才动手修。

## Background

面对 CrashLoop，最常见的动作是 `kubectl delete pod` 碰运气或者凭感觉改配置——症状可能暂时消失，但死因没动，过一会儿原样复发，而且退避计时器（失败越多，下次重启前等得越久）让重启越拖越长。

问题的根源是把**症状**（反复重启）当成了**病因**。同样是 CrashLoopBackOff：有的是进程自己崩（应用层），有的是被 kubelet 杀（配置层），有的是在等一个不存在的依赖（依赖层）——修法完全不同，但表象一模一样。

分诊思路来自急诊室：先看"临终现场"（上个容器的遗言 = `logs --previous`），再看"监控录像"（kubelet 为什么动手 = Events）。两份证据交叉，四种死因各有独有指纹。

## What

CrashLoopBackOff 是 kubelet 的退避重启循环：容器退出 → 按指数退避（10s、20s、40s……上限 5 分钟）再次拉起 → 再退。

它由 `restartPolicy: Always`（Deployment 的默认值）驱动，`kubectl delete pod` 只会清零退避计时并重新开始循环。

一句话心智模型：**CrashLoopBackOff 是分诊台标签，不是诊断书**——它只说"反复死"，不说"为什么死"。但和医院分诊不同的是，这里的四型死因有机器可读的指纹（退出码、日志行、事件文本），不用猜。

四型与接缝对照（接缝 = 01 预埋在 victim-api 源码里的故障开关：几个环境变量与探针端口，打开即注入，见 [01 的 How It Works](../01_victim_target/README.md#how-it-works)）：

| 型 | 死因层 | 注入接缝 | 一句话指纹 |
|:---|:---|:---|:---|
| ① 启动 panic | 应用层 | env `PANIC_ON_START=1` | 临终日志是完整 panic 栈，exit 2 |
| ② 定时退出 | 应用层 | env `EXIT_AFTER_SEC=10` | 日志一切正常，10s 后一句 exiting，exit 1 |
| ③ 探针误配 | 配置层 | liveness 端口 8080→9999 | 临终日志干净，Events 里 Liveness refused 9999 |
| ④ 依赖死锁 | 依赖层 | env `DB_ADDR=victim-db-typo` | 日志被 waiting for db 刷屏，DNS 报 no such host |

## When to Use

典型场景：Pod 反复重启且想知道"这次是谁杀的"；改了配置/镜像后验证崩溃是否真消失（而不是退避还没转完）；给团队写排障 runbook 时把"CrashLoop"拆成可路由的分支。

何时不用：Pod 只重启过一次就稳定（可能是部署抖动，不是循环）；现象是 Pending 或 ImagePullBackOff（还没活过第一秒，属另外两类故障，见 04/03）；OOMKilled（Last State 的 reason 直接给了答案，不需分诊）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 重启法（delete pod） | 清零退避但不改死因 | 从不 |
| 本次四型分诊 | 两处第一现场 → 锁定死因层 → 定点修 | CrashLoop 一律先走这条 |
| [kubectl debug](../../labs/26_ephemeral_debug/README.md) | 黑盒现场的进阶工具 | 分诊后需要进容器取证时 |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康：`../01_victim_target/baseline.sh` 全绿（本项目的 `inject` 会强制先体检，不绿拒绝注入）
- 已读过 [01 的 Quick Start](../01_victim_target/README.md#quick-start)

三型全流程实录（③ 探针误配——最反直觉的一型：进程完全健康，却被 kubelet 反复处决）：

```bash
./crashloop.sh inject TYPE3    # 注入（先自动跑 baseline 全绿门禁，再等 RESTARTS≥2，最长 120s）
./crashloop.sh logs            # 两处第一现场
```

第一现场 1——临终日志**干净无异常**（这正是 ③ 型的指纹：进程活得好好的）：

```text
2026/11/15 04:38:41 db ready after 1 attempts
2026/11/15 04:38:41 victim-api listening on :8080 (db=victim-db, leakPerReq=0)
```

第一现场 2——Events 里杀机毕现（注意端口号 9999，而 api 只监听 8080）：

```text
Warning  Unhealthy  4s (x6 over 54s)  kubelet  Liveness probe failed: Get "http://10.244.2.56:9999/healthz": dial tcp 10.244.2.56:9999: connect: connection refused
Normal   Killing    4s (x2 over 34s)  kubelet  Container api failed liveness probe, will be restarted
……（中略：Readiness 对 :8080 的偶发 refused，属重启瞬间抖动，见 Q3）
```

排查结论：进程健康 + 被杀原因是指定端口无人监听 → 探针配置错误，不是应用问题。修复 = 把探针端口改回 8080（消灭"不该存在的那个差异"，而不是重启碰运气）：

```bash
kubectl -n victim patch deploy victim-api --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/port","value":8080}]'
./crashloop.sh verify          # 最新 Pod Ready（不等旧 Pod 退场）+ 20s 重启静止 + baseline 十项全绿
```

`./crashloop.sh clean` 恢复原状。①②④ 的注入排查留给你按同一动线走（指纹表见 How It Works，卡住用 `./crashloop.sh hint`）。**因果复注**：修复后把同一故障再注一次、现象应完全复现——证明修复与故障是因果关系，不是碰巧。

## How It Works

### 分流决策树（两处现场，三条出口）

```text
CrashLoopBackOff（RESTARTS 持续增长）
│
├─ logs --previous（上个容器的临终遗言）
│   ├─ panic 栈 + exit 2 ............................ ① 启动 panic   → 删接缝 PANIC_ON_START
│   ├─ 正常运行日志 + 一句 "exiting 1" + exit 1 ...... ② 定时退出     → 删接缝 EXIT_AFTER_SEC
│   └─ 日志干净无异常 ↓ 转 Events
│
└─ describe 的 Events（kubelet 侧杀机）
    ├─ Liveness probe failed: ...:9999 refused ....... ③ 探针误配   → 探针端口回 8080
    └─ 日志有 waiting for db 刷屏（DNS no such host）. ④ 依赖死锁   → DB_ADDR 回正确值
```

### 四型指纹对照表

| 指纹 | ① panic | ② 定时退出 | ③ 探针误配 | ④ 依赖死锁 |
|:---|:---|:---|:---|:---|
| logs --previous | panic 栈 | 正常 + exiting 1 | **干净** | waiting 刷屏 |
| Events 关键行 | Back-off restarting | Back-off restarting | Liveness refused **9999** | Liveness refused **8080**（从未监听）+ Killing |
| exit code（实测） | 2 | 1 | 2（容器运行时层复核） | 2（容器运行时层复核） |
| 死因层 | 应用 | 应用 | 配置 | 依赖 |
| 修复入口 | 删接缝 env | 删接缝 env | patch 探针端口 | patch DB_ADDR |

①④ 的第一现场实录（你将亲测复现）：

```text
# ① logs --previous 的临终三连（fault seam → panic → 栈）
2026/11/15 04:33:35 fault seam: PANIC_ON_START=1
panic: injected panic at startup (fault seam)
goroutine 1 [running]:  main.main()  ...+0x300
# ④ 的死锁刷屏（每 2s 一行，DNS 直接指认名字不存在）
2026/11/15 04:43:25 waiting for db at victim-db-typo (attempt 6): dial tcp: lookup victim-db-typo on 10.96.0.10:53: no such host
```

### 排查路径的通用性

这套"临终日志 → 杀机事件 → 指纹对照 → 定点修复 → verify 验收"的动线不限于本项目：05（OOMKilled）会在 Last State 里读 exit 137 与 reason；08（DNS）会用到 ④ 型这里学到的 `lookup ... no such host` 指纹。

任何"反复死"的组件（不止 api，db、web 同理）都走同一条分流。

## Pitfalls & Q&A

- **只看 Events 不看日志**（或反之）：③ 型的"日志干净"与 ④ 型的"刷屏"都只有 logs 能区分，单看 Events 会误诊
- **采样到旧 Pod**：rollout 换代期间新旧 Pod 并存，`get pod -l ... -o jsonpath='{.items[0]}'` 可能拿到的是旧 ReplicaSet（RS，每次发布生成的一代副本）的尸体——用 `--sort-by=.metadata.creationTimestamp` 取最新
- **`--previous` 只有上一世**：容器若已重启多次，只能看到最后一次崩溃的现场，更早的遗言随容器实例销毁
- **探针窗口里两类 Unhealthy 混排**：Readiness（:8080 偶发 refused，重启瞬间的正常抖动）与 Liveness（:9999 持续 refused，真凶）在同一窗口交替出现，看端口号和频次区分

Q1：为什么崩溃后不要立刻 `kubectl delete pod`？
退避计时器只会被清零重来，死因依旧；而且你删掉的正是 `--previous` 的现场。先取证，后动手。

Q2：exit code 怎么速记？
1 = 主动退出（os.Exit(1)）；2 = Go panic；137 = 128+9 被 SIGKILL（OOM 强杀）；143 = 128+15 死于 SIGTERM（仅当 1 号进程不是应用自身时）。

③④ 集群实测都是 2（容器运行时层复核一致），机制说得清：victim-api 是 scratch 镜像里的裸二进制，它就是容器的 1 号进程。

Go runtime 收到无处理器的 SIGTERM 会按默认处置自我重发，但内核不允许 PID namespace 的 1 号进程被命名空间内部的信号杀死——重发被丢弃，runtime 只好 exit(2)。

出处是 runtime/signal_unix.go 的 dieFromSignal，末行注释原话："If we are still somehow running, just exit with the wrong status"。

五命令复现（含对照组）：

```bash
docker run -d --name s victim-api:lab && sleep 2 && docker kill --signal=TERM s
docker inspect s --format '{{.State.ExitCode}}'   # 输出 2（裸二进制当 1 号进程）
docker rm -f s && docker run -d --name s --init victim-api:lab && sleep 2 && docker kill --signal=TERM s
docker inspect s --format '{{.State.ExitCode}}'   # 输出 143（tini 当 1 号进程）
```

教训不变：退出码必须采样，不要背；采样前先做污染自检（见 Q4）。

Last State 的 reason 字段（Error / OOMKilled）比 exit code 更直接。

Q3：③ 型里 Readiness 也报 refused，为什么说它是"正常抖动"？
kubelet 杀容器后重建的瞬间，8080 上还没有监听者，readiness 的第一次探测必然 refused——它以 5s 周期快速自愈。

真凶 Liveness 的 refused 是**持续性**的（x6 over 54s）且端口指到 9999。频次 + 端口号双指纹分开真抖动与真凶。

Q4：本次实录附赠了一次真实误诊，值得记住。
TYPE4 修复后 api 仍循环崩溃，我沿 DNS→conntrack（内核连接跟踪表，当时怀疑是网络层丢包）→kube-proxy→iptables 一路排查（重启 kube-proxy、flush 三节点 conntrack 全试了）都没用。

最后发现是**验证工具自己写错了端口**：我修复 TYPE4 时，把验证 Pod 的 `DB_ADDR` 设成了 `victim-db:8080`，而 Service 端口是 80——打向 ClusterIP:8080 的包没有任何 NAT 规则接住，天然黑洞。

api 有两条链都依赖 db：waitForDB 在 db 就绪前不监听 8080（liveness 必败）；/healthz 会转发探测 db（readiness 必败）。任一链断，kubelet 随即反复击杀——表象与 CrashLoop 一模一样。

教训写进动线：**怀疑基础设施之前，先验证自己的探针**——换个姿势各测一次（直连 Pod IP、直连 ClusterIP），10 秒就能戳穿探针偏差。

配套的污染自检三问：env 里还有没有残留接缝？临终日志有没有 panic 栈？exit code 量级与假设机制对得上吗？三问全过，实验才算干净。
