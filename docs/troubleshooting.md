# 🚑 Kubernetes 故障注入与排障 18 小项目学习清单 · Todo List（真实故障 + 修复验收）

> 通过 18 个真实故障项目（每项目 = 注入一个真实故障 → 按方法论排查 → 修复 → baseline 断言全绿）掌握六大故障域的定位与修复能力
> 约束行：本机零真卡；软故障跑在共享 k8s-learn（namespace 级、fully 可逆），组件级破坏跑在一次性 chaos kind 集群（用完即删，不碰共享集群）
> 串联机制：全部故障打在同一个 victim 多组件靶场应用（web + api + db + cronjob，含 PVC）上——修复完成的唯一判据是靶场 baseline 断言脚本全绿
> 预计周期：5 周（每天有效学习 2-3 小时）

**方法论主线（贯穿全部项目）**：现场保全（events/logs --previous）→ 症状分类（现象指纹 → 故障域）→ 假设验证（一次只改一处）→ 修复验收（baseline 全绿）→ 复盘记录（踩坑写入本清单）。每个项目的 fault.sh 只负责 inject（制造故障）、hint（分层提示）、verify（断言修复）、clean（恢复原状）——**修复动作永远由学习者完成，脚本不代修**。

## 🤖 AI 辅助提示词速查

| 场景 | 提示词 |
|:---|:---|
| **开始一个新故障** | `我要开始 Kubernetes 排障项目「[名称]」。fault.sh 会注入故障（用法 ./fault.sh inject），我的现象是 [粘贴 get/describe/logs 输出]。请按排障方法论（现场保全→症状分类→假设验证）引导我定位，一次只给一个假设的验证命令，不要直接给答案。` |
| **修复验收** | `我已按 [假设] 修复（改动：[粘贴 diff]）。请给我验证此修复正确性的断言命令序列，以及如何证明修复与故障是因果关系（复注法）。` |
| **故障设计** | `请为 victim 靶场的 [组件] 设计一个故障注入 YAML 补丁：现象是 [目标症状]，要求故障真实（生产中确实会发生）且可逆（clean 可恢复）。` |

## 📊 总进度

进度：██████████████████ 18/18 (100%)

| 阶段 | 项目数 | 已完成 |
|:---|:---:|:---:|
| 第一阶段：靶场与第一现场 | 3 | 3 |
| 第二阶段：调度与资源 | 3 | 3 |
| 第三阶段：网络与 DNS | 3 | 3 |
| 第四阶段：存储与状态 | 2 | 2 |
| 第五阶段：配置、权限与配额 | 3 | 3 |
| 第六阶段：组件级与综合靶场 | 4 | 4 |
| **合计** | **18** | **18** |

---

## 🗂️ 第一阶段：靶场与第一现场（项目 1-3）

> **目标**：建起 victim 靶场与 baseline 判据，掌握从 events 和崩溃前日志里保全并解读"第一现场"

### [x] 项目 1：victim 靶场与 baseline 断言 ✅ 2026-11-15

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~300 行（3 个本地构建镜像 + manifests + baseline.sh） |
| **故障现象** | 无（本项目搭建载体） |
| **核心知识点** | 多组件靶场设计、健康基线断言、本地镜像构建（FROM scratch 静态二进制）、one 命令部署/恢复 |
| **产出模块** | `device-plugin` 同款构建模式：victim-web（前端）、victim-api（业务）、victim-db（带 PVC 的状态后端）+ victim-cronjob + baseline.sh（10 项断言：全部 Pod Ready、svc 连通、db 读写、cronjob 有成功记录） |
| **技术栈** | Go 静态二进制（本地构建，避开镜像源 blob 残缺坑——device-plugin 线已验证此路径）；⚠️ 调试用 shell 镜像需开工探活（本地已有 python:3.12-alpine / nginx:alpine 待验证 kind load，fallback：给 toolbox 镜像塞静态 busybox 二进制） |
| **验收标准** | ① `./deploy.sh` 一键起靶场，`./baseline.sh` 10/10 全绿且连跑 3 次不红；② `./baseline.sh` 在人为删掉 api Deployment 后正确变红并指明哪条断言失败（断言有效性验证）；③ clean 后 k8s-learn 无 victim 残留 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「victim 靶场与 baseline 断言」。请给我：① Go 静态二进制的三个组件代码（web: 反向代理到 api；api: /healthz + 读写 db；db: 挂 PVC 的 KV 存储）；② manifests（Deployment×2 + StatefulSet(db,PVC) + Service×3 + CronJob）；③ baseline.sh：10 项健康断言（Pod Ready/svc 连通/db 读写/cron 成功记录），失败时输出红色指明断言名；④ 本地构建 FROM scratch 镜像 + kind load + 一键 deploy/clean 脚本。kind v1.36 三节点集群。只输出代码。`

**完成日期**：2026-11-15（troubleshoot/01_victim_target，baseline 10/10×3 全绿 + 断言有效性实测：删 api → A02/A07/A10 精准变红）
**踩坑记录**：① Dockerfile 的 ARG 在 FROM 前声明只作用于 FROM 行，阶段内是空值 → `COPY .build/${BIN} /app` 变成整目录拷贝（exec: "/app": is a directory）——阶段内必须再声明一次 ARG；② ENTRYPOINT 的 exec 形式 JSON 数组不做变量替换 → 二进制统一 COPY 成固定名 /app；③ httputil.NewSingleHostReverseProxy 不剥路由前缀，/api/counter 原样转发给只注册了 /counter 的 api → 404，需自定义 Director 做 TrimPrefix；④ BSD date -j -f 把 UTC 时间戳按本地时区解析（差出整时区偏移）→ 必须 -ju；⑤ port-forward 本地口撞上宿主机其他进程（18080 被占），断言全红却无一条指向真相——选冷门口 18099

---

### [x] 项目 2：CrashLoopBackOff 四型分类 ✅ 2026-11-15

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行（fault.sh + 4 组故障 manifests） |
| **故障现象** | api Pod 反复重启，READY 0/1，RESTARTS 持续增长 |
| **核心知识点** | logs --previous 崩溃前日志、describe events 的 Back-off 指纹、探针失败杀进程 vs 进程自己退、exit code 语义（1/137/126）、CrashLoop 与 Pending 的区分 |
| **注入载体** | victim-api（4 种注入：启动即 panic / exit 1 / liveness 探针误配端口 / 等待 db 的依赖死锁） |
| **验收标准** | ① inject 每型后 2 分钟内 `kubectl get pod` 复现 CrashLoop；② 对每一型给出正确的 root cause 判定（4/4），判定依据写出是哪条日志或 event；③ 修复后 baseline 全绿且 clean 恢复 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「CrashLoopBackOff 四型分类」。请给我 fault.sh（inject 支持 type1 启动 panic/type2 exit1/type3 liveness 误配端口/type4 依赖死锁 四种注入，hint 分层提示，verify 断言 baseline+restart 归零，clean 恢复）和对应故障 manifests。每型的 root cause 必须只能通过 kubectl logs --previous 或 describe events 中的特定指纹区分。只输出代码。`

**完成日期**：2026-11-15（troubleshoot/02_crashloop_taxonomy；四型全实录+修复验收+baseline 全绿）
**踩坑记录**：① 排障脚本自身三 bug：相对路径 baseline（跨目录引用须 ../01_*/）、bash 3.2 把 `$A→`（变量紧跟多字节箭头）解析成带垃圾字节的标识符（set -u 下炸）→ `${A}→${B}`、rollout 换代期 `items[0]` 采到旧 RS 尸体（--sort-by 取最新）；② **exit code 悬案三轮定案**：探针击杀的退出码教材猜 137→机制推 143→实测 2（crictl 层复核）→评审员对照实验闭合：裸二进制当 PID 1 不可被 namespace 内信号杀死，Go runtime 兜底 exit(2)（signal_unix.go dieFromSignal 末行注释原话）——**加 --init(tini) 即 143**。教训：退出码必须采样不要背，且防污染三问（env 无残留/无 panic 栈/量级对得上）；③ fault 脚本注入前必须强制 baseline 门禁（已实现），修复 TYPE4 时曾因验证 Pod 自身 DB_ADDR 端口写错（:8080 vs svc :80）引发黑洞误诊，排查差点冤枉 conntrack/iptables；④ archify workflow 固定布局装不下 7 节点决策树（列距/间隙硬约束），改 ASCII 分流树入 README（图债记入线表）；⑤ kubectl set env 反复增删会让 Deployment env 列表漂移（DB_ADDR 曾被清空）——clean 必须回写 manifest 真值

---

### [x] 项目 3：ImagePullBackOff 家族 ✅ 2026-11-15

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 |
| **故障现象** | Pod 卡 ImagePullBackOff 或 ErrImagePull， READY 0/1 但无崩溃 |
| **核心知识点** | pull 失败三类指纹（不存在/未授权/网络不可达）、imagePullSecrets 配置、与 CrashLoop 的本质区分（kubelet 侧 vs 运行时侧）、退避节奏 |
| **注入载体** | victim-web（3 种注入：tag 不存在 / 私有仓无凭证 / 仓库名拼错） |
| **⚠️ 风险** | 私有仓无凭证型需要本地起一个真实 registry 容器做 401 响应（用本地 registry:2 镜像 ⚠️ 开工探活；fallback：用不存在的私有仓域名制造未授权指纹，学习目标不变） |
| **验收标准** | ① 每种注入的 describe 事件文本与指纹一一对应（3/3 判定正确）；② 说清"为什么 ImagePullBackOff 永远不会自己变成 CrashLoop"（发生层面不同）；③ 修复后 baseline 全绿 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「ImagePullBackOff 家族」。请给我 fault.sh（三种注入：不存在的 tag、需要 imagePullSecrets 的本地私有 registry、拼错的仓库名）+ 本地 registry:2 容器的搭建脚本（制造真实 401）。verify 需断言：注入时 Pod 停在 ImagePullBackOff 且 events 含对应指纹文本，修复后 baseline 全绿。只输出代码。`

**完成日期**：2026-11-15（troubleshoot/03_imagepull_family；三型三修真机实录+验收全绿）
**踩坑记录**：① daocloud 源对不存在镜像返回中文白名单报错且对未知仓库 TLS 超时——无法用作指纹源，改方案：双 registry（匿名+认证）+ chaos-pull 集群 certs.d 预配 http 声明；② kind 所有集群共享 "kind" docker 网络，registry 容器必须挂节点所在网络（从节点容器动态探测网络名）；③ **IfNotPresent 缓存让 pull 故障隐身**：第一次注入失败的镜像一旦成功拉过，后续 Pod 直接用缓存——测试 Pod 必须 imagePullPolicy: Always；④ certs.d 是集群创建时的挂载，③ 型"未声明源"要删目录+重启节点 containerd 才生效；⑤ kubectl run 先建 Pod 后建 Secret 的顺序错误会让 Pod 卡 401 且 || 补救分支永不执行

---

## 🗂️ 第二阶段：调度与资源（项目 4-6）

> **目标**：读懂调度器的拒绝理由，掌握资源账本（requests/limits/QoS）在故障中的角色

### [x] 项目 4：Pending 三重奏 ✅ 2026-11-15

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | victim-api 新副本卡 Pending，FailedScheduling 事件 |
| **核心知识点** | FailedScheduling 三种消息指纹（Insufficient cpu/memory / 污点不容忍 / 亲和不满足）、scheduler 事件的 taint/toleration 词汇、replicas 突增触发资源不足 |
| **注入载体** | victim-api（3 种注入：requests 抬到超节点总量 / 打污点不放行 / nodeAffinity 指向不存在节点） |
| **验收标准** | ① 三种注入的 FailedScheduling 消息各自可区分（3/3）；② 每种给出最小修复并 baseline 全绿；③ 能回答"为什么 requests 虚高与真实内存泄漏是两种不同的病" |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「Pending 三重奏」。请给我 fault.sh（三种注入：api Deployment requests.cpu 抬到 20 / 给全部节点打污点但 Deployment 无 toleration / nodeAffinity 匹配不存在的节点名）+ hint 分层提示 + verify。验收需三种 FailedScheduling 消息指纹互不相同且各自指向唯一根因。只输出代码。`

**完成日期**：2026-11-15（troubleshoot/04_pending_trio；三型指纹真机实录+修复验收全绿）
**踩坑记录**：① requests>limits 被 API 准入直接拒（Invalid value）——资源类注入必须 requests/limits 同抬；② `kubectl taint node/xxx` 语法不认资源前缀，必须裸名+复数资源类型；③ **污点不赶存量 Pod**（NoSchedule 只拦新调度）——TAINT 注入必须删除存量 Pod 触发重建才暴露，线上打污点后故障延迟数小时才爆发同理；④ **patch 加的字段 apply 管不到**（apply 只更新 last-applied 认识的字段）——幽灵亲和残留导致"修完还 Pending"，clean 必须显式 json patch 移除注入字段再回写 manifest；⑤ 调度失败的旧 RS Pending 僵尸 Pod 会拖住 rollout status——clean 里加 Pending Pod 定向清理；⑥ 指纹表三轮评审修正：拒绝列表是**逗号分隔**不是分号（v1.36 strings.Join 源码级核实），1.36 的亲和拒绝文本已是新句式 `didn't satisfy plugin(s) [NodeAffinity]`

---

### [x] 项目 5：OOMKilled 与内存账 ✅ 2026-11-15

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | api 容器反复 OOMKilled（RESTARTS 增长但 exit code 137），业务偶发 502 |
| **核心知识点** | exit 137 = SIGKILL(runc OOM)、limit 触发的 cgroup OOM vs 节点级 OOM、QoS 等级（Guaranteed/Burstable/BestEffort）由 requests/limits 组合决定、内存泄漏的渐进指纹（OOM 间隔越来越短） |
| **注入载体** | victim-api（注入：limit 64Mi 但流量周期性峰值 / api 模拟泄漏：每次请求增长 1Mi） |
| **验收标准** | ① 注入后复现 OOMKilled 循环且 `kubectl describe` 的 Last State 可见；② 修复（合理 limit + 定位泄漏参数）后 baseline 全绿、30 分钟无重启；③ 正确判定给定 QoS 等级的驱逐风险排序 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「OOMKilled 与内存账」。请给我 fault.sh（两种注入：api limit=64Mi 配周期内存峰值 / api 加一个每请求增长 1Mi 的泄漏模式）+ verify（断言 OOMKilled 复现后、修复后 30 分钟 RESTARTS 不增长且 baseline 全绿）。附 exit 137、cgroup OOM 与节点 OOM 的区分说明。只输出代码。`

**完成日期**：2026-11-15（troubleshoot/05_oom_memory；LEAK 型 OOM 循环真机实录+修复验收全绿）
**踩坑记录**：① **泄漏接缝 v3 才生效**：v1 临时分配被 GC 即收（永不 OOM）；v2 全局持有但大块 make 的零页是内核懒分配——不写入字节则 RSS/cgroup 都不涨，"泄漏了却看不见内存涨"（悬案三轮：镜像疑云→懒分配实锤）；v3 逐字节写入后 8 请求即 OOM。**分配必须触碰页面才算真泄漏**；② kind 节点镜像新旧分裂视图：`kind load` 更新 ctr 层 tag 但 CRI 层记录可能仍指旧镜像（crictl 与 ctr 对同一 tag 显示不同 ID）——换镜像不生效时两层 purge 再 load；③ containerd 下 OOM 的 lastState.reason 两次采样分别为 OOMKilled 与 Error——判 OOM 以 exit 137 为准（oom.sh wait_oom 已改为按 137 判定）；④ 探针偏差教训再现：验证直连 Pod IP 才排除路由变量

---

### [x] 项目 6：驱逐现场与 QoS 排序 ✅ 2026-11-16

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **故障现象** | worker 节点进入 MemoryPressure，BestEffort Pod 先被驱逐，靶场局部不可用 |
| **核心知识点** | kube-eviction 阈值与软驱逐宽限期、驱逐排序（BestEffort→Burstable 超用→Guaranteed）、evicted Pod 的 restartPolicy 语义（重建但可能换节点）、node pressure 条件的自动解除 |
| **注入载体** | victim 全家（在单个 worker 上以特权 stress Pod 制造内存压力）+ chaos 单 worker 容器 |
| **⚠️ 风险** | 压力注入强度需控制（打满整机会拖垮 Docker Desktop）⚠️ 开工探活：用 limit 限制 stress 自身 + 只对单 worker 施压；fallback：改在一次性 chaos 集群做 |
| **验收标准** | ① 注入后 events 链出现 MemoryPressure → Evicted 且被驱逐的是 QoS 最低的 Pod；② 压力解除后节点条件 5 分钟内自动恢复 False；③ baseline 全绿（victim 全家在压力后自动恢复） |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「驱逐现场与 QoS 排序」。请给我 fault.sh（单 worker 注入可控强度的 memory stress：stress 容器自身 limit 限制 + 只调度到该 worker，确保不拖垮宿主机）+ 观察脚本（node conditions、evicted pods 按 QoS 分组）+ verify。附 kube-eviction 软/硬阈值说明。只输出代码。`

**完成日期**：2026-11-16（troubleshoot/06_eviction_qos；阈值仿真驱逐链路真机实录+三断言验收全绿）
**踩坑记录**：① 节点容量缩容方案证伪：cAdvisor 读 /proc/meminfo（宿主 VM 总量），docker --memory 缩容器影响不到 kubelet 的 allocatable（实测仍是 16.4Gi）→ 改用 kubelet 自带的阈值仿真旋钮；② systemd 的 EnvironmentFile 不支持续行：flag 单独追加一行会被整行忽略（kubelet cmdline 无它），必须插进 KUBELET_KUBEADM_ARGS 变量闭合引号内（sed \x22 十六进制转义写引号）并回读 cmdline 自检；③ 阈值 14.5Gi 实测不触发（可用量稳定在 15.0-15.1Gi），15.2Gi 才稳定触发——设阈值前先看真实可用量；④ 驱逐排序语义修正（评审员源码级核实）：排序器输入是"是否超支+优先级+超支量"，QoS 只是组合速记；配额内 Pod 排在名单末尾而非"不在名单上"；⑤ 驱逐事件原文自带判词（request is 0, has larger consumption of memory）；⑥ 采样陷阱再+1：items[0] 会取到 Evicted 僵尸——就绪采样必须 --field-selector=status.phase=Running；⑦ docker update --memory 需同时设 --memory-swap 否则被拒

---

## 🗂️ 第三阶段：网络与 DNS（项目 7-9）

> **目标**：沿"客户端 → Service → Endpoints → Pod"链路逐跳定位连通性故障，掌握 DNS 与策略层的指纹

### [x] 项目 7：Service 不通五连 ✅ 2026-11-16

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~220 行 |
| **故障现象** | web 访问 api 超时/connection refused/503 三种不同报错 |
| **核心知识点** | `kubectl get ep` 第一现场方法论、selector 失配/targetPort 错/无 endpoint/readiness 全 0/端口映射错 五种指纹与报错形态的对应（timeout vs refused vs 503）、ClusterIP 只有 iptables 规则没有后端时的行为 |
| **注入载体** | victim web→api 链路（5 种注入） |
| **验收标准** | ① 五种注入的"客户端报错形态 + get ep 输出"组合各不相同（5/5 判定正确）；② 每种的最小修复只改一处并 baseline 全绿；③ 连续两轮随机注入，判定正确率 ≥5/6 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「Service 不通五连」。请给我 fault.sh（selector 失配/targetPort 指向不存在的容器端口/readiness 探针必失败/ClusterPort 写错/api Deployment 误删五种注入，随机模式）+ 报错形态对照表（timeout/refused/503 分别对应哪些注入）+ verify。只输出代码。`

**完成日期**：2026-11-16（troubleshoot/07_svc_blackhole；五型指纹真机实录+三断言验收+QUIZ 盲诊机制）
**踩坑记录**：① **keep-alive 伪装健康**：web→api 长连接（Go http.Transport 空闲 90s）在 endpoints 清空后仍工作约 90s——注入后头几秒 curl 返回 200 的幻觉来源，client 子命令固定重启 web 冲池；② ②③④ 客户端形态实测定案：**502**（空 endpoints → kube-proxy REJECT → 拒绝 → 代理 502；⑤ 端口约定断 → 包丢弃 → 000 超时）——初稿把 ③④ 写成超时是机制臆测，评审两轮纠偏；③ E3 设计缺陷一轮暴露：replicas=1 + 默认 maxUnavailable=0 时，探针必败的新副本上台前旧副本永远在岗——patch readiness 还必须同抬 maxUnavailable=1 才显形；④ patch 过的 svc list/选择器字段 apply 管不到（项目 04 同族陷阱再现）——clean 显式回填 selector/port/targetPort + deploy 的 maxUnavailable/maxSurge；⑤ 注入后 6s 等待不够：readiness 需两次探针失败+endpoint slice 同步 → 类型感知 settle；⑥ docker update --memory 需同时设 --memory-swap

---

### [x] 项目 8：DNS 故障双面 ✅ 2026-11-17

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **故障现象** | api 解析 db 服务名时好时坏或全失败，IP 直连正常 |
| **核心知识点** | Pod 侧 resolv.conf（search 域/ndots）与 CoreDNS 侧（Corefile 误改、副本 0）的故障分界、`nslookup` 失败三态（NXDOMAIN/timeout/SERVFAIL）的指向、hostNetwork Pod 的 DNS 陷阱 |
| **注入载体** | victim api→db 链路（Pod 侧误配 / Corefile 误改 / CoreDNS 缩容到 0——全是 apply 层软故障） |
| **验收标准** | ① 三种注入的 nslookup 失败形态互不相同；② 修复 Corefile 后 `kubectl logs -n kube-system coredns` 无 reload 报错且 baseline 全绿；③ 能解释"IP 直连正常 + 域名失败"为什么直接把故障域缩小到 DNS 层 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「DNS 故障双面」。请给我 fault.sh（三种注入：api 的 dnsConfig search 域误配 / kube-system CoreDNS ConfigMap Corefile 加入错误 zone / CoreDNS scale 到 0）+ verify（断言修复后 nslookup 恢复且 CoreDNS 日志无错误）。附 NXDOMAIN/timeout/SERVFAIL 三态的根因指向表。只输出代码。`

**完成日期**：2026-11-17（troubleshoot/08_dns_split；三型指纹真机实录+PODNS 修复验收全绿）
**踩坑记录**：① **kubeadm-flags.env 追加行会被整行忽略**（systemd EnvironmentFile 不支持续行）——eviction-hard flag 插进变量闭合引号内（sed \x22 十六进制转义写引号）才进 kubelet cmdline，回读 cmdline 是唯一自检（本属 06 的坑，在本项目 COREFILE 注入轮再次踩中并固化）；② `kubectl run --overrides` 的 JSON 层级：dnsPolicy/dnsConfig 是 Pod 级字段，写进 containers[0] 会被静默忽略——overrides 层级错误不报错只"没生效"；③ CoreDNS 的 reload 插件默认 30s 才检查配置 + ConfigMap→节点文件传播最长 60s——注入与修复都要容忍双段延迟（解决：临时探针轮询直到看见 FAIL/OK）；④ ensure 备份防覆盖（断链备份防污染）+ clean 用 merge patch 回写（与 resourceVersion 无关）——第一次 clean 的 replace 撞旧 rv 失败后，ensure 重备份竟把已损坏的 Corefile 备份成了"原版"；⑤ 探针 Pod 曾被我手动验证时删掉，后续 COREFILE 窗口的探针证据为空——子命令要有 ensure_probe 自愈

---

### [x] 项目 9：NetworkPolicy 误拦截 ✅ 2026-11-17

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | web→api 突然不通，但 ep 正常、DNS 正常、Pod 日志无异常——"看不见的墙" |
| **核心知识点** | NetworkPolicy 是白名单叠加语义、podSelector 误标签、ingress/egress 方向搞反、deny-all 脚手架残留、策略不见效时 kindnet 的实现层（kind 网络插件对 policy 的支持） |
| **注入载体** | victim web→api（3 种注入：deny-all 残留 / ingress selector 标签写错 / egress 方向漏放 DNS 53 端口——与项目 8 形成"DNS 症状、策略根因"的交叉案例） |
| **⚠️ 风险** | kind 默认 CNI（kindnet）对 NetworkPolicy 的支持度 ⚠️ 开工探活；fallback：按 labs/12 的做法确认策略生效方式后再注入 |
| **验收标准** | ① 三种注入呈现三种不同现象（全断/仅 web 断/仅解析断）；② 用 netshoot 双向验证（带标签/不带标签）证明策略生效边界；③ 修复后 baseline 全绿且策略仍保留（修复 ≠ 删光策略） |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「NetworkPolicy 误拦截」。请给我 fault.sh（三种注入）+ netshoot 双向验证脚本 + verify（修复后策略仍在且链路通）。与 labs/12 的教学关系：labs/12 教怎么写策略，本项目教"策略写错时如何反推是哪条策略、哪个方向"。只输出代码。`

**完成日期**：2026-11-17（troubleshoot/09_netpol_wall；三型真机实录+双向探针边界验证+三断言验收全绿）
**踩坑记录**：① **探活先行一次通过**：kindnet（kind v0.20+ 默认自带）真实执行 NetworkPolicy——deny-all 立竿见影（curl 000），清单 ⚠️ 项落地；② **deny-all 语义曾写反**：policyTypes:[Ingress] 之下 ingress:[] 与"不写 ingress 字段"同为全拒，真正的翻转是空规则 ingress: [- {}]（放行一切）——评审员对照官方示例纠正；③ EGRESSDNS 的真实机制曾是复制粘贴事故：把 06 的"容忍污点/驱逐"错搬过来，实际是 waitForDB 失败 → 无监听 → liveness 杀掉重启的稳定循环（评审员核对 manifest 无 tolerations 字段抓出）；④ probe 子命令曾误调 ensure——探活用 deny-all 的清理逻辑删掉了已注入的策略，墙塌的元凶是自己的探活工具；⑤ 三视图全绿 + RESTARTS 残留计数的"全绿"要把历史实验计数摘出去说明，否则读者会疑惑

---

## 🗂️ 第四阶段：存储与状态（项目 10-11）

> **目标**：定位卷绑定链路的失败点，理解 StatefulSet 的不可变约束如何变成故障

### [x] 项目 10：PVC Pending 四因 ✅ 2026-11-17

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | victim-db 的 PVC 卡 Pending，StatefulSet Pod 卡在 ContainerCreating |
| **核心知识点** | PVC Pending 的四种根因（无 StorageClass / storageClassName 名错 / 容量与可用 PV 不匹配 / waitForFirstConsumer 等待调度的"假 Pending"）、local-path-provisioner（kind 自带）的行为、describe pvc 的 Events 价值 |
| **注入载体** | victim-db（4 种注入，全部 apply 层可逆） |
| **验收标准** | ① 四种注入的 `describe pvc` 输出各不相同（含"无事件=等待消费者"的假 Pending 识别）；② 修复后 PVC Bound、db 读写断言通过、baseline 全绿；③ 能回答"假 Pending 为什么不需要修" |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「PVC Pending 四因」。请给我 fault.sh（四种注入：storageClassName 指向不存在的 SC/容量改大到无 PV 可满足/去掉 SC 用默认延迟绑定制造假 Pending/SC 对象误删）+ describe pvc 指纹对照表 + verify。kind 的 local-path-provisioner 环境。只输出代码。`

**完成日期**：2026-11-17（troubleshoot/10_pvc_pending；四因真机实录+fix/verify 验收全绿）
**踩坑记录**：① **consumer Pod 是 scratch 无 shell**——PVC 读写验证改走 db 自带的 8080 KV API（写 /data/kv.json 即写 PVC），kubectl exec sh 的思路在 scratch 容器上必死；② **P2 删 PVC 卡 Terminating**：卷被消费者 Pod 引用时删除会挂起——先删 Pod 再删 PVC（顺带暴露了外层管道 `| tail -1` 吞退出码导致失败链不中断的问题，外层命令要加 pipefail 意识）；③ **local-path 不检查容量**：PVC 要 100Ti 也照样 Bound，`Insufficient storage` 形态在本环境不存在——容量治理不能依赖 provisioner 报错；④ **①④ 同为"无 Events"但病因相反**（① 默认注解被摘是集群侧病，④ WFC 等消费者是设计行为）——两条旁证（默认注解在不在、消费者在不在）各验一条即分开；⑤ verify 曾抢跑：WFC 链路绑定有传播延迟，必须等 Bound 循环而非查一次就断言

---

### [x] 项目 11：StatefulSet 三坑 ✅ 2026-11-19

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **故障现象** | db 扩容后新 Pod 不起 / 滚动更新卡在第 0 个 / 缩容后再扩容数据"消失" |
| **核心知识点** | volumeClaimTemplate 不可变（改了也不生效的静默陷阱）、有序部署卡位（前序不 Ready 后续全卡）、partition 滚动语义、PVC 命名与 PV 归属（缩容不删 PVC 导致的再扩容复用 vs 误删） |
| **注入载体** | victim-db（3 种注入：volumeClaimTemplate 改 storageClass 期望生效 / db-0 注入探针失败卡住全序 / partition 停在 1） |
| **验收标准** | ① 每种注入复现"改了没反应/卡位/部分更新"的真实 StatefulSet 行为而非报错；② 修复后 db-0/1 全 Ready、数据（KV 计数器）连续不丢、baseline 全绿；③ 写出"StatefulSet 变更前必查清单"（≥5 条）存入踩坑记录 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「StatefulSet 三坑」。请给我 fault.sh（三种注入）+ 一个写 PVC 的计数器（重启后可验证数据连续）+ verify（断言两副本 Ready、计数器连续、updateRevision 全量到位）。附 volumeClaimTemplate 不可变的官方行为说明。只输出代码。`

**完成日期**：2026-11-19（troubleshoot/11_sts_traps；三坑真机实录+数据连续性验收）
**踩坑记录**：① API 拒绝即教材：patch volumeClaimTemplates 被 API 逐字列出可变字段清单——比计划中"静默不生效"更有教学价值，inject 改为捕获拒绝原文+允许字段对照实验；② **修复侧死锁**：STS 控制器不替换 not-Ready 副本（等它 Ready 才动手，永远等不到）——修好模板后必须手动删 Pod 补刀（等效 OnDelete），STUCK/PARTITION 的 fix 都内置了这一步；③ PARTITION 灰度对照需 sleep 10 等控制器推进，patch 后立即 echo 看到的是旧画面；④ chaos 脚本 clean 后必须归还 context（kind-k8s-learn）——否则下一个脚本在悬空 context 上全盘失败；⑤ PARTITION 注入镜像曾写错为 victim-api:lab，v2 tag 才是正确灰度靶

---

## 🗂️ 第五阶段：配置、权限与配额（项目 12-14）

> **目标**：掌握"声明与实际不符"类故障的比对排查法，以及准入层拒绝的指纹

### [x] 项目 12：配置注入三坑 ✅ 2026-11-19

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | api 读配置拿到空值/乱码，行为诡异但无任何报错事件 |
| **核心知识点** | ConfigMap key 拼错时挂载目录为空（不报错的静默故障）、Secret 的 base64 双重编码（decode 出乱码）、env 注入与 volume 挂载同名时的优先级、`kubectl exec env` 与 `ls 挂载点` 的比对法 |
| **注入载体** | victim-api（3 种注入） |
| **验收标准** | ① 三种注入全部"无事件、无崩溃"，只能靠 exec 进容器比对定位（3/3）；② 修复后 api 读到正确配置、baseline 全绿；③ 能说出"为什么这类故障 events 里什么都没有" |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「配置注入三坑」。请给我 fault.sh（三种注入）+ verify。设计要求：三种注入都不能产生任何 warning event——逼学习者用 exec 比对容器内实际配置与期望。附 env 与 volume 同名冲突时的优先级官方语义。只输出代码。`

**完成日期**：2026-11-19（troubleshoot/12_config_inject；三型真机实录+比对法验收）
**踩坑记录**：① **null 数组的 JSON patch**：对从不存在的字段（volumeMounts/volumes/envFrom）做 add /- 会被 422（null 不能 append）——整路径 add 数组值；② **volumeMounts 与 volumes 必须同一原子 patch**——分开提交时第一个请求里的 mount 引用悬空 volume，API 报 volumeMounts[0].name: Not found: "cfg"；③ **scratch 容器没有 exec**——比对法落到声明侧工具链（get cm/deploy -o jsonpath），kube exec sh 在生产 distroless 镜像上必死；④ env 与 volume 同名时 env 优先（容器启动前 env 已注入，程序读 env 读到 env 值）；⑤ ConfigMap 热加载只对 volume 型有效——env 型是启动快照，改 CM 不重启等于没改

---

### [x] 项目 13：RBAC 403 全链路 ✅ 2026-11-19

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~200 行 |
| **故障现象** | 靶场的巡检 cronjob 开始报 Forbidden，api 的 k8s 调用 403 |
| **核心知识点** | `kubectl auth can-i` 第一现场、Role verb/resource 逐项比对、RoleBinding roleRef/subjects 两处错位、namespace 错位（Role 在 A ns、SA 在 B ns）、ClusterRole vs Role 的绑定语义 |
| **注入载体** | victim-cronjob + api 的 k8s 读取（3 种注入） |
| **验收标准** | ① 三种注入的 403 消息各自指认缺失的具体权限（3/3 解读正确）；② 用 `auth can-i --as=system:serviceaccount:...` 逐项复现缺权；③ 修复后 cron 巡检成功、baseline 全绿 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「RBAC 403 全链路」。请给我 fault.sh（三种注入：Role 缺 list pods 权限/RoleBinding subjects 的 SA 名写错/Role 建错 namespace）+ verify。验收需学习者能用 auth can-i 与 get role,rolebinding -o yaml 三步定位任意一种。只输出代码。`

**完成日期**：2026-11-19（troubleshoot/13_rbac_403；三病真机实录+双路证据验收）
**踩坑记录**：① **anonymous 403 是独立指纹**：空 token 调 API 报 User "system:anonymous"——原文的 User 字段直接区分"认证层没带 token"与"授权层无权限"；② can-i 的 --as 模拟是纯静态判定，NOVERB 与 WRONGSA 的 403 原文一模一样（API 不区分缺动词与没接上）——分诊必须看配置侧逐字比对；③ **roleRef 不可变**（与 PVC 的 storageClassName 同哲学）——改指向必须删 RoleBinding 重建；④ RoleBinding 悬空不报错：roleRef 指向不存在的 Role 时对象照常创建（describe 才显示缺 Role）——静态对象存在≠链路通；⑤ curl 调 API server 要 -k（自签证书）+ TokenRequest 最短 10 分钟

---

### [x] 项目 14：Quota 与 LimitRange 拒绝 ✅ 2026-11-19

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | 靶场扩容突然创建失败：有的 Pod 压根没创建，有的卡 Pending，错误信息完全不同 |
| **核心知识点** | ResourceQuota 的准入拒绝（创建即 403，quota exceeded）vs 调度拒绝（Pending，资源不足）的时序差异、quota 的 requests/limits 双维度、LimitRange 的默认值注入与最小值校验、describe quota 的 Used/Hard 比对 |
| **注入载体** | victim namespace（3 种注入：quota cpu 打满 / 容器无 limits 撞上 LimitRange 必填校验 / quota 对象数上限） |
| **验收标准** | ① 三种注入形成"403 无 Pod / Pending 有 Pod / 403 无 Pod"的可区分矩阵；② describe quota 的 Used 字段能定位到具体超维；③ 修复后扩容成功、baseline 全绿、quota 保留合理值 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「Quota 与 LimitRange 拒绝」。请给我 fault.sh（三种注入）+ verify。核心教学点：准入拒绝（创建时 403，Pod 对象不存在）与调度拒绝（Pod 存在但 Pending）的时序差异及其排障入口不同。只输出代码。`

**完成日期**：2026-11-19（troubleshoot/14_quota_limit；三型准入拒绝真机实录+验收）
**踩坑记录**：① **LimitRange 注入在 quota 校验之前**——无 limits 容器先被注入 default 再过 quota 账，"没写 limits"的报错可能长着 quota 的脸；② **多维度 quota 逐维先到先报**——OBJCOUNT 实测曾先撞 cpu 维度（占坑者占满 500m），清掉后才轮到 pods 维度显形；③ `kubectl run --overrides` 的失败静默（>/dev/null 吞掉 422）——取证必须让报错原样打印；④ quota 的 Used 实时：删占坑 Pod 立即释放额度；⑤ 准入 vs 调度的时序差异（Pod 对象不存在 vs 存在）是全部五项目里最值得画的对照表

---

## 🗂️ 第六阶段：组件级与综合靶场（项目 15-18）

> **目标**：在一次性 chaos 集群上破坏节点与控制面组件，并把全清单能力压进一场限时排障

### [x] 项目 15：Node NotReady（chaos 集群） ✅ 2026-11-20

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~220 行（含 chaos 集群生命周期管理） |
| **故障现象** | worker 节点 NotReady，其上 Pod 进入 Unknown，5 分钟后开始被驱逐重建 |
| **核心知识点** | node lease 续租机制（NotReady 的判定时钟）、node.kubernetes.io/unreachable 污点与 tolerationSeconds 5min、Unknown 状态 Pod 的语义、kubelet 恢复后的 Pod 收敛 |
| **注入载体** | 一次性 chaos 集群 `chaos-node`（victim-lite 子集 + 杀 worker 容器内 kubelet 进程） |
| **⚠️ 风险** | 需 `kubectl debug node/` 或 docker exec 进 kind 节点杀 kubelet——重启 kubelet 容器即可恢复；chaos 集群脚本负责 create/destroy，共享 k8s-learn 不参与 |
| **验收标准** | ① 停 kubelet 后 60s 内节点 NotReady、其上 Pod 转 Unknown；② 观察到 5min toleration 到期后的驱逐重建（新 Pod 落在其他节点）；③ 恢复 kubelet 后节点 Ready、Unknown Pod 收敛、baseline-lite 全绿 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「Node NotReady」。请给我 chaos.sh（create：kind 建 chaos-node 集群 + 部署 victim-lite；inject：docker exec 进 worker 容器停 kubelet；verify：断言 NotReady 时序与 5min 驱逐；destroy：删集群）。附 node lease 机制与 tolerationSeconds 的判定链说明。只输出代码。`

**完成日期**：2026-11-20（troubleshoot/15_node_notready；判定时钟全链路真机实录+恢复验收）
**踩坑记录**：① **判定时钟实测**：停 kubelet 后 NotReady 在 ~51s 显形（grace-period 40s + 传播延迟），轮询窗口 60s 不够 → 放宽至 120s；② Ready reason=NodeStatusUnknown（曾健康后失联）与 NodeStatusNeverUpdated（从未上报）是两种不同故障类型的线索；③ **tolerations: Exists 的 Pod 扛住 unreachable 污点全程 Running**——victim-lite 的容忍是双刃剑，生产要精确 tolerations；④ Pod 状态的多视角语义：API 里 Running 是节点视角本地事实，控制面视角是 Unknown；⑤ journalctl -u kubelet 是进程死亡现场的唯一入口

---

### [x] 项目 16：控制面单组件停摆（chaos 集群） ✅ 2026-11-20

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~220 行 |
| **故障现象** | 集群"看起来还活着"但某些操作静默失效——无 scheduler 时 Pod 永远 Pending 且**没有任何事件**；无 controller-manager 时 Pod 删除后副本不补 |
| **核心知识点** | 静态 Pod 形态的控制面（manifests 目录 mv 即停）、每个控制面组件的"缺席指纹"（scheduler 缺席=Pending 无事件；controller-manager 缺席=无自愈/无 node lifecycle）、API server 存活≠集群健康 |
| **注入载体** | 一次性 chaos 集群 `chaos-plane`（逐个 mv 走 scheduler / controller-manager 的静态 Pod manifest） |
| **⚠️ 风险** | 与 cka-drills 27 同源操作但目的不同（那边练恢复，这边练"从症状反推缺谁"）；mv 回 manifest 即恢复，反复可逆 |
| **验收标准** | ① 停 scheduler 后新 Pod Pending 且 describe 无 FailedScheduling 事件（与项目 4 的有事件 Pending 形成对照）；② 停 controller-manager 后删 Pod 不重建、node NotReady 不被标记；③ 全部恢复后 baseline-lite 全绿 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「控制面单组件停摆」。请给我 chaos.sh（inject：docker exec 进 control-plane 把 /etc/kubernetes/manifests 下 scheduler 或 controller-manager 的 yaml mv 走；verify：断言各自的缺席指纹；recover：mv 回来并断言恢复）。核心对照表：每个控制面组件缺席时的"集群还剩什么能力"。只输出代码。`

**完成日期**：2026-11-20（troubleshoot/16_plane_down；双缺席指纹真机实录+恢复验收）
**踩坑记录**：① **缺席指纹必须单变量测**——scheduler 缺席时同时测 CMGR 指纹会交叉污染（重建 Pod 一样无人调度），每轮只停一个组件、recover 后再测下一个；② SCHED 指纹实锤：新 Pod Pending 且 FailedScheduling=0（与 04 的"有事件 Pending"对照）；③ CMGR 指纹实锤：删 Pod 15s 无人重建（RS 控制器罢工）；④ recover 后 victim-lite 未收敛的原因：apply 用了 victim ns 的 30_web.yaml，chaos 集群基线在 default——跨集群测试资源的 ns 一致性；⑤ 静态 Pod manifests 目录路径必须绝对（节点容器内），相对路径 mv 会丢文件

---

### [x] 项目 17：metrics-server 挂与 HPA 失灵 ✅ 2026-11-20

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~180 行 |
| **故障现象** | `kubectl top` 报 error: Metrics API not available，HPA 的 TARGETS 列变 <unknown>，副本数卡死 |
| **核心知识点** | metrics 链路（kubelet cAdvisor → metrics-server → metrics API → top/HPA）、HPA 的 <unknown> 语义与 backoff、metrics-server 缩容到 0 的排查入口（软故障）、HPA 在无指标时的保守行为 |
| **注入载体** | victim-api + HPA（kind 默认不带 metrics-server ⚠️ 开工探活：按 labs/09 的安装方式装上后再注入；scale 到 0 制造故障） |
| **⚠️ 风险** | metrics-server 安装镜像国内可达性 ⚠️ 开工探活；fallback：用 labs/09 已验证的安装清单（该实验跑通过） |
| **验收标准** | ① 注入后 top 报错、HPA unknown、压测下副本不扩（三断言齐）；② 修复后 2 分钟内 TARGETS 出现数值且压测触发扩容；③ 能画出 metrics 链路图并指出断点位置 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障项目「metrics-server 挂与 HPA 失灵」。请给我 fault.sh（装 metrics-server + 给 api 配 HPA + 压测脚本 + inject：scale 0 metrics-server）+ verify（断言 top 报错/HPA unknown/压测不扩容三态，修复后恢复自动扩容）。只输出代码。`

**完成日期**：2026-11-20（troubleshoot/17_metrics_hpa；三断言真机实录+恢复扩容验收）
**踩坑记录**：① 三断言实锤：`Metrics API not available` / `TARGETS cpu: <unknown>/70%` / 压测副本恒 1——同源三症状；② HPA unknown 时保守不扩不缩（宁可不决策不给假数据）——恢复后压测实测 1→2 扩容（~45s：metrics 重拉 + HPA sync + Pod 就绪三段叠加）；③ cpu 70% 的分母是 Pod 的 cpu limit——没设 limits 的 Pod 会让 Utilization 无法计算，HPA 直接失灵；④ **metrics-server 不在任何业务链路上**——观测断供的隐蔽性正在于此：业务健康监控瞎了；⑤ clean 内置 metrics-server 副本自检——注入型实验的恢复完整责任

---

### [x] 项目 18：🏁 综合靶场 ✅ 2026-11-20——随机三故障限时排障（chaos 集群）

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~300 行（故障池 + 随机注入器 + 计分） |
| **故障现象** | 不告知！chaos 集群上的 victim-lite 同时处于 3 个未知故障中，只有报错现象 |
| **核心知识点** | 多故障叠加下的排查次序（先恢复可观测，再按影响面排序）、故障间的干扰（如 DNS 断会掩盖其他症状）、方法论内化（现场保全→分类→验证→修复→复验）、时间压力下的 checklist 纪律 |
| **注入载体** | 一次性 chaos 集群 `chaos-final`（故障池 = 清单全部 17 种故障的 chaos 集群适配版，随机抽 3 个互不冲突的组合） |
| **验收标准** | ① `./chaos.sh exam` 一键随机注入 + 开始计时；② 30 分钟内 3 个故障全部修复且 baseline-lite 全绿（计分脚本输出用时/提示次数/剩余故障数）；③ 提示次数 ≤3 的前提下通过；连跑 2 场不同组合均通过 |

**🤖 开始提示词**：
> `我要开始 Kubernetes 排障毕业项目「综合靶场限时排障」。请给我 chaos.sh（故障池：适配 chaos 集群的 17 种故障注入；exam：随机抽 3 个不冲突组合注入 + 计时；score：断言 baseline-lite 全绿并输出用时与剩余故障；destroy）。规则：修复期间不告知故障清单，hint 每次调用计 1 分。只输出代码。`

**完成日期**：2026-11-20（troubleshoot/18_final_exam；随机 F1+F3+F4 组合真机考试流程验证+计分判定通过）
**踩坑记录**：① **跨调用状态必须文件持久化**——exam/hint/score 是独立进程，INJECTED 与计时器存 .exam-* 文件，否则 score 永远 0/3 假通过；② chaos-final 的 victim-lite 必须是完整三件套（db+api+web）——api 的 readiness 内含 db 检查，缺 db 永远不 Ready；③ kind load 要含全部镜像（漏 victim-db:lab → ErrImagePull）；④ 静态 Pod/配额类故障的"修复判定"要落在可 grep 的对象上（quota 是否存在/Corefile 是否 faked）；⑤ 多故障排查次序：可观测恢复（DNS）→ 业务链路（CrashLoop→svc）→ 准入类（quota 影响面最小排最后）

---

## 📅 周计划

| 周次 | 内容 | 项目数 |
|:---|:---|:---:|
| **第 1 周** | 项目 1-3（靶场搭建 + Pod 启动故障双域） | 3 |
| **第 2 周** | 项目 4-6（调度与资源三连）+ 项目 7 开工 | 3-4 |
| **第 3 周** | 项目 7-9（网络与 DNS）+ 项目 10 | 3-4 |
| **第 4 周** | 项目 10-14（存储 + 配置权限配额） | 4-5 |
| **第 5 周** | 项目 15-18（chaos 集群组件级 + 🏁 限时毕业考） | 4 |

## 🏆 里程碑

- [ ] **完成项目 1-3** → 靶场在手；"启动类"故障（crash/pull）看到现象 3 分钟内说出域与第一现场入口
- [ ] **完成项目 4-6** → 读得懂调度器的每一句拒绝，理解资源账本如何决定 Pod 生死与驱逐顺序
- [ ] **完成项目 7-9** → 沿链路逐跳定位网络故障，"看不见的墙"（策略层）不再意外
- [ ] **完成项目 10-14** → 存储绑定链路、StatefulSet 不可变约束、准入层三类拒绝全部指纹化
- [ ] **完成项目 15-18** → 敢破坏组件级并从症状反推缺席者；30 分钟内盲修 3 个叠加故障

## 📝 每日日志

| 日期 | 项目 | 耗时 | 收获 | 踩坑 |
|:---|:---|:---:|:---|:---|
| | | | | |

## 🔧 环境配置

```bash
# 0. 已就绪（2026-11-15 实测核查）
#    kubectl / kind v0.32 / docker / jq / helm / grpcurl（均为已装）
#    k8s-learn：3 节点 v1.36.1（control-plane + worker×2），本清单软故障主战场
#    chaos 集群模板镜像 kindest/node:v1.36.1 本地在册
#    ⚠️ kind 容器无重启策略：Docker Desktop 重启后 k8s-learn 三容器会 Exited——
#       实测恢复路径：docker start k8s-learn-control-plane k8s-learn-worker k8s-learn-worker2（已验证 → 全部 Ready）

# 1. 可选安装（非必需）
brew install k9s stern   # 终端 UI 与多 Pod 日志跟随，排障提速工具

# 2. 软故障项目（1-14、17）：统一在 k8s-learn 的 victim namespace
kubectl config use-context kind-k8s-learn

# 3. 组件级项目（15/16/18）：一次性 chaos 集群，脚本自动 create/destroy
#    命名：chaos-node / chaos-plane / chaos-final，用完即删，绝不复用共享集群

# 4. 镜像纪律（device-plugin 线实测教训）：victim 与调试镜像一律本地构建
#    FROM scratch 静态 Go 二进制；镜像源拉的 busybox/alpine blob 残缺勿用
```

## ⚠️ 与已有清单的关系

| 已有清单/实验 | 关系 |
|:---|:---|
| `docs/cka.md` 项目 22-30（0/30 未开工） | **同主题、不同视角**：cka 是考点驱动的限时速修（kubeadm 考试环境、开闭卷 drill、为通过考试优化）；本清单是工程实战的深度排障（真实故障注入、root-cause 验证、为定位能力优化）。逐条映射：cka 22 Pod 速修 ↔ 本清单 2/3/5；cka 24 Service ↔ 7；cka 25 DNS ↔ 8；cka 26 Node/kubelet ↔ 15；cka 27 控制面 ↔ 16；cka 29 日志事件 ↔ 2；cka 30 限时综合 ↔ 18。两条线可二选一，做完任一条再走另一条会非常快 |
| `labs/26_ephemeral_debug` | **工具教学 vs 实战应用**：26 教 kubectl debug 三姿势本身；本清单在项目 2/6 的黑盒现场直接使用它，不重教 |
| `labs/12_network_policy` | **写策略 vs 反推坏策略**：12 教声明与验证；本清单项目 9 练"策略写错时如何反推是哪条、哪个方向" |
| `labs/09_hpa` | **装与用 vs 断与修**：09 提供 metrics-server 安装清单（已跑通），本清单项目 17 直接复用其安装路径，做故障侧 |
| `labs/31_fake_gpu_operator` | 无重叠：31 验证扩展资源记账；本清单不含资源域故障（device-plugin 线的领域） |
| `docs/observability.md` | **建设工具 vs 消费工具定位故障**：可观测线教采集/PromQL/面板；本清单把 metrics/日志当作排障输入（项目 17 是两条线的交点） |
| `docs/TESTING.md` | **回归测试 ≠ 故障注入**：TESTING 验证"好的东西还好的"；本清单制造"坏的东西"并练修复，互补不重复 |

## 📚 来源

- [Kubernetes 官方 · Debugging Applications](https://kubernetes.io/docs/tasks/debug/debug-application/)
- [Kubernetes 官方 · Debug Clusters](https://kubernetes.io/docs/tasks/debug/debug-cluster/)
- [Kubernetes 官方 · Pod Troubleshooting（ crimtux 排障速查）](https://kubernetes.io/docs/tasks/debug/debug-application/debug-pods/)
- [kubernetes/community · 故障分类参考](https://github.com/kubernetes/community/blob/master/contributors/design-proposals/node/kubelet-eviction.md)

## 🧪 能力覆盖速查表（2026-11-15 实测）

| 能力 | 计划 | 实测结论 |
|:---|:---|:---|
| k8s-learn 共享集群可用性 | 项目 1-14、17 | ✅ 实测恢复并 Ready（3 节点 v1.36.1）；kind 容器重启自启坑有实测恢复命令 |
| chaos 集群一次性模式 | 项目 15/16/18 | ✅ 模式已在本机多集群实践（device-plugin 探活集群用完即删同款流程）；组件破坏具体操作 ⚠️ 待各项目开工探活 |
| 静态 Pod mv 停控制面 | 项目 16 | ⚠️ 开工探活（kubeadm 标准操作，cka-drills 同源；mv 回可逆） |
| 驱逐注入强度可控 | 项目 6 | ⚠️ 开工探活：stress 自限 + 单 worker 施压；fallback 转 chaos 集群 |
| kindnet 对 NetworkPolicy 的支持 | 项目 9 | ⚠️ 开工探活；labs/12 已验证过本机 kind 环境（先例在） |
| metrics-server 国内可达 | 项目 17 | ⚠️ 开工探活；fallback：labs/09 已验证的安装清单 |
| victim 镜像本地构建 | 项目 1 | ✅ 实测通过：4 个 FROM scratch 镜像 build/load/deploy 全链路通，baseline 10/10×3 |
| 私有 registry 401 注入 | 项目 3 | ✅ 实测通过：认证 registry:2（daocloud 镜像）+ htpasswd + chaos 集群 certs.d，真实 401 指纹捕获；三种修复（改 tag/Secret/certs.d）全验证 |
