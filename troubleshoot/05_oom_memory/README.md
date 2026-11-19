# 05 · OOMKilled 与内存账：被内核处决的进程

> 容器反复重启、日志毫无异常、exit code 137——这是内存超限被内核处决的现场。本项目用 victim-api 内置的泄漏接缝（每请求涨 16MiB）复现 OOMKilled 循环，练习从 Last State（Pod status 中上一任容器的终止记录）读出死刑判决书，并把"泄漏、流量、limit"三个责任方拆开定点修复。
>
> 途中还撞上两个真实陷阱：分配了内存却看不见 RSS（Resident Set Size，进程实际占用的物理内存）涨（内核懒分配），以及 kind 节点镜像新旧分裂视图。读完本篇，你将能诊断 OOM，也能避免只做表面止血。

## Background

内存类故障最迷惑的一点：进程明明在泄漏，`kubectl top` 却风平浪静；等真涨起来，又是瞬间处决——中间没有警告、没有事件、日志一行不差。凭感觉调大 limit 是最常见的处理，但泄漏还在，只是死得慢一点。

诊断需要三块拼图：**谁杀了进程**（Last State 的 exit code 与 reason）、**内存为什么涨**（泄漏/流量/limit 三责任方）、**涨到多少会死**（内存上限 cgroup limit 与服务质量等级 QoS，下文两节展开）。本项目把三块拼图各造一个实验。

## What

OOMKilled 是容器内存用量触到 cgroup limit（resources.limits.memory 的内核执行形态）后，内核 OOM killer 对进程发出的 SIGKILL。

它与 CrashLoop 的区别靠 Last State（Pod status 中上一任容器的终止记录，`kubectl get pod -o yaml` 可见）判定：`exitCode: 137`（128+9 = SIGKILL）。

一句话心智模型：**limit 是容器的死刑执行预算，泄漏是缓期执行的死囚**——预算内怎么活都行，顶线那一刻立即处决。但和死刑不同的是，处决后死囚会复活重来（restartPolicy Always），泄漏又从零涨一遍，形成周期性 OOM 循环。

本项目两种注入（都打在共享集群 victim-api 上，完全可逆）：

| 型 | 组成 | 节奏 |
|:---|:---|:---|
| LEAK 泄漏撑爆正常 limit | 每请求涨 16MiB + hammer 1 请求/s + limit 128Mi | 生命周期约 8 秒，周而复始 |
| LIMIT limit 被压低 | limit 64Mi + 每请求涨 4Mi + 同款流量 | 约 16 请求一轮，节奏减半 |

## When to Use

典型场景：Pod 反复重启但 `logs --previous` 干净如新（不是应用崩，是被杀）；业务高峰期 Pod 集体重启、低峰自愈（limit 对峰值的刚性截断）；调大 limit 后"好了几天又死了"（泄漏只被延迟）。

何时不用：节点整体内存压力导致的驱逐（那是项目 6 的驱逐排序，全节点性事件而非单 Pod 循环）；启动瞬间就 OOM（可能是运行时堆初始化超预算，需看启动日志而非泄漏逻辑）。

同类方案对比：

| 手段 | 差异 | 什么时候用 |
|---|---|---|
| 调大 limit | 治标：泄漏继续涨到新线 | 应急止血，配限期复盘 |
| 指纹诊断（本项目） | 定位三责任方再动手 | OOM 循环一律先走这条 |
| 泄漏探针/pprof | 代码级定位泄漏点 | 应用层深挖（超出 K8s 范畴） |

## Quick Start

前置条件：

- kubectl context 指向 k8s-learn，victim 靶场健康（inject 会强制门禁）
- 本机需要 Go 工具链与 Docker（inject 会 go build 交叉编译 hammer、docker build 并 kind load 进集群）
- 本镜像纪律同前：hammer 由本项目本地构建；api 泄漏接缝已带逐字节写入（不写入的分配是幽灵分配，见 Pitfalls 第一条）

```bash
cd troubleshoot/05_oom_memory
./oom.sh inject LEAK     # 泄漏 16Mi/请求 + hammer, 等 OOM（最长阻塞 160s；若提示未见 exit 137，跑 ./oom.sh state 与 logs 对照下方判决书表）
./oom.sh state           # 第一现场
```

真实输出（`reason: OOMKilled` + `exitCode: 137`，RESTARTS 持续增长）：

```text
$ ./oom.sh state
……（中略：step 横幅）
NAME                        READY   STATUS             RESTARTS   AGE
victim-api-5b4446445c-9kqsp 0/1     CrashLoopBackOff   3 (6s ago) 80s
{"exitCode":137,"finishedAt":"2026-11-15T11:15:41Z","reason":"OOMKilled","startedAt":"2026-11-15T11:15:33Z"}
……（中略：实时内存 top 段，metrics-server 不可用时自动跳过）
```

崩溃间隙的日志干净得像刚开机——这正是与 CrashLoop 分诊的对照点（容器没病，是内存被外部处决）：

```text
2026/11/15 11:15:33 db ready after 1 attempts
2026/11/15 11:15:33 victim-api listening on :8080 (db=victim-db, leakPerReq=16)
```

修复 = 三责任方一起收：停 hammer（流量方）、清 `LEAK_MB_PER_REQ`（应用方）、limit 回写 manifest（容量方）。

这三步 `./oom.sh verify` 已自动完成：删 oom-hammer Pod → unset LEAK_MB_PER_REQ → kubectl apply 回写 01 的 manifest。

随后 rollout + 60s 静止 + baseline 十项验收；`clean` 与 verify 是同一动作。

想练手动修复的话，三条命令分别是：

```bash
kubectl -n victim delete pod oom-hammer
kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ-
kubectl -n victim apply -f ../01_victim_target/manifests/20_api.yaml
```

verify 的真实输出（节选）：

```text
=====> [verify] 停止注入: hammer 退场 + 泄漏接缝关闭 + limit 回写 manifest 真值
deployment "victim-api" successfully rolled out
=====> [verify] 重启静止 60s（泄漏周期 ~20-30s 一轮, 60s 静止即已修复; 完整观察可自行泡 30 分钟）
重启静止 (pod victim-api-d8fb494b5-wvqz5: 0 = 0)
=====> [verify] 治愈判据: baseline 十项全绿
……（中略：A01-A10 十项逐条 ✓）
baseline: 10 ✓ / 0 ✗
```

## How It Works

### OOM 的判决书怎么读

| 字段 | 本次实测 | 含义 |
|:---|:---|:---|
| `lastState.terminated.reason` | `OOMKilled`（另一次采样为 `Error`） | containerd 两种 reason 都出现过——**别只认 OOMKilled** |
| `lastState.terminated.exitCode` | `137` | 128+9 = SIGKILL，内核强杀的唯一指纹 |
| 崩溃间隙日志 | 干净无异常 | 处决来自外部（内核），进程自己没病 |
| RESTARTS | 持续增长、节奏规律 | 泄漏速率 × limit 余量 = 存活周期（LEAK 型实测存活约 8s，含重启退避的完整循环约 20-30s） |

### 三责任方与修复

| 责任方 | 角色 | 修复 |
|:---|:---|:---|
| 应用（泄漏） | 内存只进不出 | 修代码（本项目 = 清 `LEAK_MB_PER_REQ`） |
| 流量（hammer） | 喂数据的推手 | 停压测/限流 |
| 容量（limit） | 死刑预算 | 回写合理值——注意只是延迟，泄漏不修迟早再死 |

验收断言链：rollout 完成 → 60s 重启静止（完整循环约 20-30s，60s 静止覆盖至少两轮，静止即断根）→ baseline 十项全绿。

### QoS 等级：驱逐时的排队顺序

requests/limits 的组合决定 QoS（Quality of Service，服务质量等级）：三个都设且相等 = Guaranteed；设了 requests 但不等于 limits（victim-api 现状）= Burstable；啥都不设 = BestEffort。

节点内存紧张时驱逐顺序：BestEffort → Burstable 超用部分 → Guaranteed 最后。victim-api 是 Burstable——这正是项目 6 驱逐实验它会被波及的原因。

### YAML 关键字段为什么这么写

```yaml
resources:
  requests: {cpu: 50m, memory: 64Mi}    # 调度器按这个"开价"找节点(项目 04 的病根)
  limits:   {cpu: 200m, memory: 128Mi}  # 内核按这个"预算"处决(本项目 OOM 的红线)
```

## Pitfalls & Q&A

- **分配了却看不见涨**：大块 `make` 的零页（内核对未写入的页只记账、不分配物理内存）是懒分配的——不写入字节，RSS 与 cgroup 计数都不动，泄漏"看不见"。泄漏接缝必须逐字节写入（本项目的接缝修过一次才生效）
- **别只认 reason=OOMKilled**：containerd 下同一 OOM 两次采样分别给了 `OOMKilled` 与 `Error`；判 OOM 的组合证据是 exit 137 + 内存曲线，reason 只作参考
- **kind 节点镜像新旧分裂**：`kind load` 更新了 ctr（containerd 自带的底层 CLI）层的 tag，CRI（容器运行时接口）层的记录可能仍指旧镜像——crictl（CRI 的调试 CLI）与 ctr 对同一 tag 显示不同 ID。换镜像后 Pod 不生效时：先在两层各查一次镜像 ID（双视图核对），两层都删掉旧镜像（purge）后再 load
- **修完只看 30 秒**：泄漏周期若为分钟级，30 秒静止不足为凭；确认泄漏参数已清零再泡观察期

Q1：137 和 143 到底怎么区分记忆？
137 = SIGKILL（OOM、探针宽限后强杀）；143 = SIGTERM 优雅终止。OOM 的最硬证据是 reason/内存曲线，exit code 只是旁证——项目 02 的结论在这里再次成立。

Q2：为什么 OOM 循环里 `logs --previous` 永远干净？
进程被 SIGKILL 时连"临终遗言"的落盘机会都没有（对比项目 ② 的 panic 有完整栈）。干净日志 + 137 组合 = 外部处决，这个反差本身是指纹。

Q3：把 limit 调大到 512Mi 能治本吗？
不能——泄漏速率不变，只是把约 8 秒的死期拉长到约 32 秒（limit 128Mi→512Mi 为 4 倍）。容量修复只用于应急止血；治本必须关泄漏（本项目 = 清 `LEAK_MB_PER_REQ` 并修业务代码）。

Q4：cgroup OOM 和节点级 OOM 有什么不同？
前者单容器死（本项目：只有 victim-api 重启）；后者节点进入 MemoryPressure 按 QoS 排序驱逐一批 Pod（项目 6 演练）。两者的修复责任方不同：前者查应用与 limit，后者查节点容量规划与 QoS 分布。
