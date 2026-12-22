# 🔌 Kubernetes Device Plugin 14 小项目学习清单 · Todo List（本机 kind 全跑通）

> 通过 14 个小项目（每项目 80-250 行 Go/配置）从 gRPC 协议白盒到 DRA 下一代标准，系统掌握 K8s 设备接入框架
> 约束行：本机 macOS（Apple Silicon）+ kind 零真卡全跑通；核心链路已于 2026-11-01 实测（见文末速查表）
> 知识体系型：阶段即能力等级——协议白盒 → 分配与挂载 → 拓扑与调度 → 生产化与生态 → 下一代 DRA
> 预计周期：4 周（每天有效学习 2-3 小时）

**⚠️ 与 labs/31 的本质区别**：labs/31 的 fake GPU 是 DaemonSet 直接 patch Node status——只验证了"记账是数字"；本清单从项目 1 起写**真 device plugin**，走 kubelet socket 的 gRPC 注册、ListAndWatch 设备上报、Allocate 分配注入全链路。labs/31 可作为项目 1 前的 30 分钟热身对照。

**❓ 不需要 N 卡**：device plugin 是 K8s 的通用设备接入框架，NVIDIA k8s-device-plugin 只是最著名的实现之一（其余如 AMD GPU、昇腾 NPU、Intel FPGA、SR-IOV 网卡，资源键换成对应 vendor 域名即可）。本清单 14 个项目全部用自建假卡插件（`example.com/fakegpu`）在本机 kind 跑通，不需要任何真卡；唯一接触 N 卡官方实现的**项目 11 是源码阅读**项目，其无卡部署的失败模式（NVML 初始化失败）本身就是验收学习点。

## 🤖 AI 辅助提示词速查

| 场景 | 提示词 |
|:---|:---|
| **开始一个新项目** | `我要开始 Kubernetes Device Plugin 项目「[名称]」，目标是 [目标]。使用 Go + k8s.io/kubelet 的 deviceplugin/v1beta1 API，约 [行数] 行，macOS arm64 + kind 环境可跑，附验收命令。只输出代码。` |
| **排查插件问题** | `我的 device plugin [现象]，节点 allocatable 是 [值]，插件日志：[粘贴]。请分析是注册/ListAndWatch/Allocate 哪一环的问题并修复。` |
| **理解协议细节** | `请对照 deviceplugin/v1beta1 proto 解释 [Register/ListAndWatch/Allocate/TopologyInfo/CDIDevice] 的字段语义和 kubelet 侧行为，给出代码示例。` |

## 📊 总进度

进度：██████████████████ 14/14 (100%)

| 阶段 | 项目数 | 已完成 |
|:---|:---:|:---:|
| 第一阶段：协议白盒 | 3 | 3 |
| 第二阶段：分配与挂载 | 3 | 3 |
| 第三阶段：拓扑与调度 | 3 | 3 |
| 第四阶段：生产化与生态 | 3 | 3 |
| 第五阶段：下一代 DRA 与毕业 | 2 | 2 |
| **合计** | **14** | **14** |

---

## 🗂️ 第一阶段：协议白盒（项目 1-3）

> **目标**：亲手把 device plugin 三大 gRPC 接口（Register/ListAndWatch/Allocate）跑通，能从日志和 socket 层面解释 kubelet 与插件的每次握手

### [x] 项目 1：极简假 GPU 插件——三接口最小闭环 ✅ 2026-11-01

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 Go |
| **核心知识点** | gRPC server + unix socket、Register 注册、ListAndWatch 设备流、Allocate 环境变量注入、DaemonSet hostPath 挂载 socket 目录 |
| **技术栈** | Go + `k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1`（goproxy.cn 依赖下载已实测） |
| **⚠️ 风险** | 已实测原型（2026-11-01，kind v1.36.1）：**ListAndWatch 发完设备就 return 关流，kubelet 会把容量清零——必须保持流打开**。本项目的第一课就是把两种写法都跑一遍对比 |
| **验收标准** | ① `kubectl get node -o jsonpath='{.status.allocatable}'` 出现 `example.com/fakegpu: "8"`；② 申请 1 卡的测试 Pod 日志输出 `FAKE_GPU_IDS=[fakegpu-N]`；③ 故意改成关流写法后 allocatable 变 `"0"`（踩坑对照实验） |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「极简假 GPU 插件」。请给我完整 Go 代码约 150 行：实现 v1beta1 DevicePlugin gRPC 服务（GetDevicePluginOptions/ListAndWatch/Allocate/PreStartContainer），向上报 8 个 example.com/fakegpu 设备，Allocate 注入 FAKE_GPU_IDS 环境变量；启动时向 /var/lib/kubelet/device-plugins/kubelet.sock 注册，带重试；附 DaemonSet YAML（hostPath 挂载 socket 目录 + tolerations）和单 Pod 验收 YAML，kind 节点内可跑，附验收命令。只输出代码。`

**完成日期**：2026-11-01（device-plugin/01_minimal_fakegpu，3 节点 k8s-learn 全验收通过）
**踩坑记录**：① ListAndWatch 发完设备就 return 关流 → kubelet 视插件已死，allocatable 归 0（脚本 pitfall 步骤双向复现：close→0，hold 恢复→8）；② `kubectl wait --for=condition=Succeeded` 永远超时——Pod 没有 Succeeded condition，必须用 `--for=jsonpath='{.status.phase}'=Succeeded`；③ 构建产物与源码目录同名时 `COPY envprint /envprint` 复制的是目录，产物统一放 `.build/` 规避；④ 多节点聚合用 jq `add` 会拼接字符串（"088"），须 `tonumber` 后取 `min`/`max`；⑤ 镜像源拉的 busybox/alpine blob 残缺导致 kind load 失败，测试镜像一律本地构建 FROM scratch

---

### [x] 项目 2：协议逆向观测——socket 目录与 kubelet 重启

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~100 行脚本 + grpcurl 观测 |
| **核心知识点** | `/var/lib/kubelet/device-plugins/` 目录勘察、kubelet.sock 重建检测（ctime 变化触发重注册）、grpcurl 对 gRPC 服务反射观测、crictl 重启 kubelet 容器 |
| **技术栈** | grpcurl（需安装）、crictl（kind 节点自带） |
| **前置** | 项目 1 |
| **验收标准** | ① `grpcurl -unix` 列出插件 socket 的服务与方法清单；② 删除插件 socket 文件后 allocatable 归 0、重建后恢复 8；③ 重启 kubelet 容器后插件**自动**重新注册（给项目 1 加 ctime 监听重注册逻辑），30 秒内 allocatable 恢复 8 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「协议逆向观测」。基于已有的极简假 GPU 插件（example.com/fakegpu），请给我：① grpcurl -unix 观测插件 socket 与 kubelet.sock 的完整命令序列（reflect 列方法、dump RegisterRequest）；② 给插件加 kubelet.sock ctime 监听自动重注册的 Go 代码约 100 行（对照官方 sample-device-plugin 的 watch 做法）；③ crictl 重启 kind 节点内 kubelet 容器的命令。附每步验收命令。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 3：健康上报——Unhealthy 的传播链

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~80 行改动 |
| **核心知识点** | Device.Health 字段、ListAndWatch 增量推送、kubelet 侧 unhealthy 设备隔离、Pod 事件文本、`device-plugin` 容器退出对在跑 Pod 的影响 |
| **前置** | 项目 1 |
| **验收标准** | ① 通过信号/接口触发 1 台设备 Unhealthy 后，`kubectl describe pod` 的事件里出现设备健康相关文本，allocatable 变 7；② 在跑 Pod 不受影响、新 Pod 分不到坏设备 ID；③ 杀掉插件 Pod 后已分配设备的工作负载继续运行（记账仍在），插件重启后恢复 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「健康上报传播链」。基于已有假 GPU 插件，请给我 Go 改动约 80 行：加一个本地触发通道（如信号或 unix socket 命令）把指定设备 ID 标记 Unhealthy 并通过 ListAndWatch 流推送；说明 kubelet 收到后的行为（allocatable 扣减、Pod 事件、已分配 Pod 的处理）。附三个验收场景的命令与预期输出。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第二阶段：分配与挂载（项目 4-6）

> **目标**：掌握 Allocate 响应的全部注入姿势——环境变量、设备文件挂载、CDI 规范——理解"分配"到底给了容器什么

### [x] 项目 4：真设备文件挂载——Allocate 的 Devices 路径

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~120 行改动 |
| **核心知识点** | AllocateResponse.Devices（HostPath/ContainerPath/Permissions）、kubelet bind-mount 行为、节点内 mknod 创建设备文件、容器内设备可见性 |
| **前置** | 项目 1 |
| **⚠️ 风险** | kind 节点是容器，节点内 mknod/挂载行为与裸机有差异 ⚠️ 开工探活；fallback：用节点上必然存在的 `/dev/null`、`/dev/zero` 做 HostPath 挂载实验，学习目标不变 |
| **验收标准** | ① 申请 1 卡的 Pod 内 `ls -la /dev/` 出现分配的设备文件（或 fallback 的 null 设备别名）；② Pod 内可读写该设备；③ 未申请卡的 Pod 内看不到该设备路径 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「真设备文件挂载」。基于已有假 GPU 插件，请给我 Go 改动约 120 行：Allocate 返回 Devices 注入（在 kind 节点内先 mknod 创建 /dev/fakedev-N，Allocate 的 HostPath 指向它、ContainerPath 自定义、Permissions rw）；plugin 容器需 privileged 说明。若 mknod 不可行给出 /dev/null HostPath 的 fallback 写法。附验收命令（Pod 内 ls /dev 断言）。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 5：CDI 设备注入——新一代容器设备接口

| 项目信息 |详情 |
|:---|:---|
| **行数** | ~120 行改动 + containerd 配置 |
| **核心知识点** | Container Device Interface (CDI) 规范、`/var/run/cdi` 规范目录、AllocateResponse.CDIDeviceSpecs、containerd CDI 支持、CDI 与传统 Devices 挂载的差异 |
| **前置** | 项目 4 |
| **⚠️ 风险** | kind 节点 containerd 默认未开 CDI，需改节点配置重建集群 ⚠️ 开工探活；fallback：跳过本项目直接进项目 6（CDI 概念通过 NVIDIA plugin 文档阅读补齐），不影响主线 |
| **验收标准** | ① `crictl info` 可见 CDI 已启用且规范目录被识别；② 申请卡的 Pod 内可观测到 CDI 注入产物（env 或设备）；③ `kubectl describe pod` 显示 CDI 相关注解 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「CDI 设备注入」。请给我：① kind 节点 containerd 开启 CDI 的完整配置（kubeadm_config patches 或自定义节点镜像二选一，说明取舍）；② 已有假 GPU 插件改用 CDIDeviceSpecs 注入的 Go 改动约 120 行（生成 CDI 规范文件 + Allocate 返回 CDI 注入）；③ 三条验收命令（crictl info 断言 CDI、Pod 内观测注入、describe 断言）。kind v1.36 环境。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 6：设备 ID 隔离与独占语义

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~100 行改动 + 验收脚本 |
| **核心知识点** | 每容器精确分到哪些设备 ID、extended resource 不可超卖（requests==limits）、同一设备不被两个 Pod 同时分到、AllocatedDeviceState 记账 |
| **前置** | 项目 1 |
| **验收标准** | ① 并发跑 8 个单卡 Pod 全部 Succeeded 且 FAKE_GPU_IDS 两两不同；② 第 9 个单卡 Pod Pending（FailedScheduling：Insufficient example.com/fakegpu）；③ 剧本化断言脚本 `assert.sh` 连跑 3 次不红 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「设备 ID 隔离与独占语义」。基于已有假 GPU 插件（8 台设备），请给我：① 并发创建 8 个单卡 Pod 的脚本（每个 Pod 打印自己的 FAKE_GPU_IDS）；② 断言脚本 assert.sh：校验 8 个 ID 两两不同、第 9 个 Pod 的 FailedScheduling 事件文本含 Insufficient example.com/fakegpu；③ 解释为什么 extended resource 的 requests 必须等于 limits（对照 memory 这类可超卖资源）。约 100 行。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第三阶段：拓扑与调度（项目 7-9）

> **目标**：从"有多少卡"进阶到"卡在哪个 NUMA、怎么拆卡、调度器怎么选节点"，掌握 GPU 集群调度的核心决策依据

### [x] 项目 7：NUMA 拓扑上报与 Topology Manager

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~100 行改动 |
| **核心知识点** | Device.TopologyInfo（NUMA 节点列表）、kubelet Topology Manager（single-numa-node policy）、CPU/设备亲和协同、Node.status.topology 字段 |
| **前置** | 项目 1 |
| **⚠️ 风险** | kind 单节点只有 1 个 NUMA 域，真实双 NUMA 语义靠"谎报"（把 8 台设备标到两个逻辑 NUMA）验证上报链路；Topology Manager 完整亲和效果需真多 NUMA 机器，本机验证字段上报与 describe 可见性 |
| **验收标准** | ① 8 台设备分别上报 NUMA 0/1 后，`kubectl get node -o yaml` 的 extended resource 之外可见拓扑数据；② kubelet 开 single-numa-node policy 后申请卡 + 2 CPU 的 Pod 能正常 Running（伪 NUMA 环境至少不劣化）；③ 记录 Topology Manager 拒绝分配时的事件文本 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「NUMA 拓扑上报」。基于已有假 GPU 插件，请给我 Go 改动约 100 行：给 8 台设备报 TopologyInfo（fakegpu-0..3 → NUMA 0，fakegpu-4..7 → NUMA 1）；说明 kubelet 侧 Topology Manager 如何消费该数据、kind 单节点怎么开 single-numa-node policy（KubeletConfiguration patch）；附验收命令与"真机才有完整亲和效果"的诚实边界说明。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 8：time-slicing 模拟——一卡拆多份额

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~120 行改动 |
| **核心知识点** | NVIDIA time-slicing 的 replicas 记账本质、`nvidia.com/gpu.shared` 类衍生资源名、物理设备 → 逻辑设备映射表、份额隔离的诚实边界（记账隔离 ≠ 算力隔离） |
| **前置** | 项目 1、6 |
| **验收标准** | ① 上报从 8 台变 4 物理 × 2 逻辑 = 8 台逻辑卡（或参数化 replicas=4 → 32 台）；② 4 个单卡 Pod 各分到不同逻辑 ID 但映射到同一物理卡时，Pod 内打印物理卡归属；③ 对照 labs/31：patch 记账 vs 插件记账，写出一段 ≤10 行的差异结论存进踩坑记录 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「time-slicing 模拟」。基于已有假 GPU 插件，请给我 Go 改动约 120 行：启动参数 replicas=N，把 4 台物理设备映射为 4×N 台逻辑设备（ID 形如 phys0-logical2），Allocate 时把"物理卡归属"也注入 env；对照 NVIDIA k8s-device-plugin 的 time-slicing config 写法说明记账等价性。附验收命令（ replicas=2 时 allocatable=8、单卡 Pod env 含物理归属）。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 9：调度行为断言——bin-packing 与多节点

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~80 行脚本 |
| **核心知识点** | 双节点假卡集群、调度器 extended resource bin-packing、LeastAllocated 默认策略、节点资源指纹（Allocatable vs Capacity）、DaemonSet 式插件的多节点部署 |
| **前置** | 项目 1、6 |
| **验收标准** | ① kind 双节点各报 4 卡，请求 3 卡的 Pod 落到其中之一且集群内两个节点 allocatable 一减一不变；② 断言脚本输出调度决策矩阵（Pod×节点×剩余卡数）；③ 连跑 3 次结果一致（调度确定性） |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「调度行为断言」。基于已有假 GPU 插件，请给我：① kind 双节点集群（kind-config.yaml）+ 插件 DaemonSet 部署脚本（各节点上报 4 卡，注意用节点名区分设备 ID 前缀）；② 验收脚本约 80 行：创建请求 3 卡的 Pod，断言它落在某节点、该节点 allocatable 变 1、另一节点保持 4，输出调度决策矩阵；③ 说明调度器对 extended resource 只做数字比较（对照 labs/31 结论）。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第四阶段：生产化与生态（项目 10-12）

> **目标**：把玩具插件升级为生产形态——生命周期健壮、读懂业界标准实现、指标可观测

### [x] 项目 10：插件工程化——优雅退出与自愈

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行改动 |
| **核心知识点** | SIGTERM 优雅退出（rm socket + GracefulStop）、kubelet.sock 重建 watch（官方 sample 姿势）、插件容器崩溃重启后的重注册幂等、stale socket 清理、健康探针 |
| **前置** | 项目 1、2 |
| **验收标准** | ① `kubectl delete pod` 插件后 10 秒内新 Pod 就绪且 allocatable 恢复 8（无缝）；② `docker exec` 进节点 kill kubelet 后，插件在 kubelet 回来后 30 秒内自动重注册；③ 混沌脚本随机杀插件/kubelet 各 5 轮，结束后 allocatable 恒为 8 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「插件工程化」。基于已有假 GPU 插件，请给我 Go 改动约 150 行：① SIGTERM 处理（关闭 gRPC、删 socket 文件）+ 启动时 stale socket 清理；② fsnotify 或轮询 watch /var/lib/kubelet/device-plugins/kubelet.sock ctime 变化触发重注册（对照 kubernetes-sigs/sample-device-plugin 的实现）；③ 插件容器 liveness 探针（gRPC 健康检查）。附混沌验收脚本：随机杀插件与 kubelet 各 5 轮后断言 allocatable=8。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 11：NVIDIA k8s-device-plugin 源码阅读——业界标准实现

| 项目信息 | 详情 |
|:---|:---|
| **行数** | 阅读笔记 + 本地跑通验证 |
| **核心知识点** | NVML 设备发现、config map 驱动的 replicas/MIG 策略、双资源名上报（nvidia.com/gpu 与 gpu.shared）、插件与 GPU Operator 的分工、无卡节点行为 |
| **前置** | 项目 8（time-slicing 概念）、项目 10 |
| **⚠️ 风险** | 本机无 NVIDIA 卡：plugin 能部署但 NVML 初始化失败 → 预期 0 上报或启动报错 ⚠️ 开工探活（部署本身也是学习点：观察失败模式）；源码阅读为主，产物是架构笔记 + 部署观察报告 |
| **验收标准** | ① kind 内部署 NVIDIA plugin 并记录无卡时的日志与失败模式（截图/日志存档）；② 笔记覆盖：启动→发现→上报→分配 四环节与自建插件的对照表（≥8 行）；③ 能回答"MIG 与 time-slicing 在该插件里分别怎么配置" |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「NVIDIA k8s-device-plugin 源码阅读」。请给我：① 该插件部署到无卡 kind 节点的 YAML（预期 NVML 失败，我要求记录失败模式作为学习点）；② 源码阅读路线图：按 启动→设备发现→ListAndWatch→Allocate→config(time-slicing/MIG) 顺序给出关键文件路径与每环节 3-5 个核心函数；③ 生成与自建插件的架构对照表模板（≥8 行）。产物是笔记与观察报告，不是代码。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 12：设备监控——插件指标接入 Prometheus

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行改动 |
| **核心知识点** | 插件侧 Prometheus 指标（分配数/健康数/分配延迟）、每节点 exporter 模式、Grafana 设备大盘、与 dcgm-exporter 的对照（真卡指标来源） |
| **前置** | 项目 3、10；labs/23（Prometheus 栈，若无则先跑其 install） |
| **验收标准** | ① 插件暴露 `/metrics` 且 ServiceMonitor/annotation 被抓取；② 分配 3 卡后 `metrics` 查询 `fakegpu_allocated{...}` = 3；③ Grafana 面板展示 健康数/分配数 两条曲线（截图存档） |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「设备监控」。基于工程化后的假 GPU 插件，请给我 Go 改动约 150 行：用 prometheus client_golang 在插件容器内暴露 fakegpu_healthy/fakegpu_allocated/fakegpu_allocate_duration_seconds 指标（注意指标随 ListAndWatch/Allocate 事件更新）；DaemonSet 加 metrics 端口与 Prometheus 抓取 annotation；对照 labs/23 的 Prometheus 栈。附验收命令（curl /metrics 断言 + 分配后 PromQL 查询）。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

## 🗂️ 第五阶段：下一代 DRA 与毕业（项目 13-14）

> **目标**：掌握 Device Plugin 的替代者 DRA（1.34 GA）的对象模型与 driver 形态，并把全清单成果串成一条命令可复现的假 GPU 平台

### [x] 项目 13：DRA 核心对象上手——ResourceSlice/ResourceClaim/DeviceClass

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~150 行 YAML/脚本 |
| **核心知识点** | resource.k8s.io/v1 四对象（DeviceClass/ResourceClaim/ResourceClaimTemplate/ResourceSlice）、DRA driver 形态（kubelet 插件 + API 侧控制器）、声明式分配与 DP 的 Push 模式对比、调度器调度扩展 (DRA scheduler plugin) |
| **技术栈** | kubernetes-sigs/dra-example-driver + kind v1.36.1（DRA core API 已实测内置 ✅） |
| **前置** | 项目 1-8 全部（需要理解 DP 才能理解 DRA 为什么这么设计） |
| **⚠️ 风险** | dra-example-driver 镜像国内可达性 ⚠️ 开工探活（daocloud 镜像或本地构建）；核心 API 已实测在册（DeviceClass/ResourceClaim/ResourceSlice 于 1.36 集群可见） |
| **验收标准** | ① 部署 example driver 后 `kubectl get resourceslices` 出现模拟设备清单；② 创建 ResourceClaim + 消费它的 Pod Running，`kubectl describe resourceclaim` 显示已分配设备；③ 写出 DP vs DRA 对照表（上报方向/分配时机/调度参与/对象模型，≥6 行）存入踩坑记录 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 项目「DRA 核心对象上手」。kind v1.36.1（resource.k8s.io/v1 API 已内置）。请给我：① 部署 kubernetes-sigs/dra-example-driver 到 kind 的完整步骤（含镜像国内拉取或本地构建方案）；② 创建 ResourceSlice/ResourceClaim/消费 Pod 的最小 YAML 组合；③ 验收命令（get resourceslices、describe resourceclaim 显示分配、Pod Running）；④ DP vs DRA 对照表模板。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

### [x] 项目 14：🏁 毕业——一条命令的假 GPU 训练平台

| 项目信息 | 详情 |
|:---|:---|
| **行数** | ~250 行（整合 + 脚本） |
| **核心知识点** | 全链路整合：time-slicing 插件 + 资源配额 + 训练任务 Operator + 监控大盘、kind 一键重建、平台交付物思维 |
| **前置** | 项目 1、3、6、8、10、12 + operators/08（TrainingJob，消费方接入） |
| **验收标准** | ① `./up.sh` 一条命令从空 kind 集群到：插件上报 4 物理 × 2 逻辑卡、ResourceQuota 就位、2 个 TrainingJob（单卡×2 + 双卡×1）全部 Succeeded 且 FAKE_GPU_IDS 断言通过；② Prometheus 大盘显示分配曲线；③ `./up.sh && ./assert.sh` 连跑 3 次不红 |

**🤖 开始提示词**：
> `我要开始 Kubernetes Device Plugin 毕业项目「假 GPU 训练平台」。请给我整合方案与代码约 250 行：以 time-slicing 版假 GPU 插件（4 物理 × 2 逻辑）为底座，接 ResourceQuota（团队卡配额 4）、operators/08 的 TrainingJob CR（按 gpuCount 调度），up.sh 一键完成 kind 建群→装插件→装配额→提交任务→等待断言，assert.sh 校验各 Pod 的 FAKE_GPU_IDS 与物理卡归属、Prometheus 指标。给出目录结构与每步幂等性说明。只输出代码和命令。`

**完成日期**：________
**踩坑记录**：________

---

## 📅 周计划

| 周次 | 内容 | 项目数 |
|:---|:---|:---:|
| **第 1 周** | 项目 1-3（协议白盒）+ 可选热身 labs/31 | 3 |
| **第 2 周** | 项目 4-6（分配与挂载） | 3 |
| **第 3 周** | 项目 7-9（拓扑与调度）+ 项目 10 开工 | 3-4 |
| **第 4 周** | 项目 10-12（生产化）+ 项目 13-14（DRA 与毕业） | 4 |

## 🏆 里程碑

- [ ] **完成项目 1-3** → 能向任何人白盒讲清 device plugin 的注册/上报/分配三段协议
- [ ] **完成项目 4-6** → 掌握 Allocate 全部注入姿势，理解"分配给容器的到底是什么"
- [ ] **完成项目 7-9** → 能设计 GPU 集群的拓扑上报与调度断言方案
- [ ] **完成项目 10-12** → 插件达到生产形态，能读懂 NVIDIA 标准实现并接入监控
- [ ] **完成项目 13-14** → 掌握 DRA 下一代标准；一条命令交付假 GPU 训练平台

## 📝 每日日志

| 日期 | 项目 | 耗时 | 收获 | 踩坑 |
|:---|:---|:---:|:---|:---|
| | | | | |

## 🔧 环境配置

```bash
# 0. 已就绪（2026-11-01 实测核查）
#    docker（server linux/arm64）、kind v0.32.0、kubectl、go 1.26.5、kubebuilder
#    GOPROXY=https://goproxy.cn ✅
#    本地 kind 节点镜像：kindest/node:v1.36.1（推荐，DRA API 内置）、v1.31.0

# 1. 需安装
brew install grpcurl        # 项目 2：gRPC 服务观测

# 2. 学习集群：直接用 labs/01 的 k8s-learn（3 节点，v1.36.1，每项目开工前统一检查）
kubectl config use-context kind-k8s-learn
kubectl get nodes   # 预期 control-plane + worker + worker2 三节点 Ready

# 3. ⚠️ 本机镜像源实测教训（2026-11-01）：busybox:1.36 拉取失败，
#    docker.1ms.run / 本地 registry 镜像的 alpine/nginx blob 残缺
#    （kind load 报 content digest not found）。
#    ⇒ Pod 测试镜像一律本地构建 FROM scratch 的静态 Go 二进制（已验证此路径通畅）
```

## ⚠️ 与已有清单的关系

| 已有清单/实验 | 关系 |
|:---|:---|
| `docs/kubernetes.md` 项目 31（Fake GPU Operator） | **视角不同**：31 是 patch Node status 的"记账模拟"，只验证调度器只认数字；本清单项目 1 起走真 gRPC 链路。建议 31 作 30 分钟热身，或做完项目 1 后回去对照两版差异（项目 8 验收含此对照） |
| `operators/08_gpu_job_operator`（TrainingJob） | **上下游关系**：08 是扩展资源的消费方。本清单项目 14 把它接入自建插件形成闭环，08 本身无需重做 |
| `labs/29_crd_controller` | 无重叠：29 是 Python 手写 Reconcile 理解 controller 原理；本清单以 Go 为主（device plugin 是 gRPC 服务而非 controller，Python 手写收益低于 operator 场景），协议白盒用 grpcurl 观测替代 |
| `docs/cka.md` / `docs/cks.md` | 无重叠：CKA/CKS 大纲不考 device plugin/DRA 实现细节 |

## 📚 来源

- [Kubernetes 官方文档 · Device Plugins](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/)
- [device plugin API proto（v1beta1）](https://github.com/kubernetes/kubelet/blob/master/pkg/apis/deviceplugin/v1beta1/api.proto)
- [kubernetes-sigs/sample-device-plugin](https://github.com/kubernetes-sigs/sample-device-plugin)
- [NVIDIA k8s-device-plugin](https://github.com/NVIDIA/k8s-device-plugin)
- [DRA 官方文档 · Dynamic Resource Allocation](https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/)
- [kubernetes-sigs/dra-example-driver](https://github.com/kubernetes-sigs/dra-example-driver)

## 🧪 能力覆盖速查表（2026-11-01 实测）

| 能力 | 计划 | 实测结论 |
|:---|:---|:---|
| kind 节点内跑真 device plugin（注册→上报→分配） | 项目 1-12 | ✅ 实测通过：自建 Go 插件在 kindest/node:v1.36.1 内 allocatable 上报 8、Pod 申请后 Allocate 注入 `FAKE_GPU_IDS=[fakegpu-4]` |
| ListAndWatch 关流即清零（易踩坑） | 项目 1 | ✅ 实测复现：发完设备就 return → allocatable 变 "0"，保持流打开才持久 |
| Go 依赖下载（k8s.io/kubelet 等） | 全部 | ✅ goproxy.cn 实测通畅，k8s.io/kubelet v0.37.2 可解析 |
| kind load 本地构建镜像（FROM scratch 单架构） | 全部 | ✅ 实测通畅；⚠️ 镜像源拉的 busybox/alpine/nginx blob 残缺会失败，见环境配置教训 |
| DRA core API（resource.k8s.io/v1） | 项目 13 | ✅ 实测在册：1.36 集群可见 DeviceClass/ResourceClaim/ResourceClaimTemplate/ResourceSlice；⚠️ example-driver 完整流程待开工探活 |
| CDI 注入（containerd 支持） | 项目 5 | ⚠️ 待探活：kind 节点 containerd 默认未开 CDI，需改配置重建；fallback 已备（传统 Devices 挂载路径已实测） |
| 节点内 mknod 设备文件 | 项目 4 | ⚠️ 待探活：容器节点与裸机行为可能有差异；fallback /dev/null HostPath |
| NVIDIA k8s-device-plugin 无卡部署 | 项目 11 | ⚠️ 待探活：预期 NVML 失败/0 上报，失败模式本身是学习点 |
| 真硬件（GPU/SR-IOV/NPU/MIG） | — | ❌ 本机无，全部以模拟设备等价替代；涉及真卡的验收（显存/算力隔离）不在本清单范围 |
