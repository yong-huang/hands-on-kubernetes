# 01 · Device Plugin：让 K8s 看见你的"设备"

> Kubernetes 原生只认识 CPU、内存这类内置资源；GPU、NPU、FPGA 要进入调度视野，需要一个翻译官。本实验在**零真卡**环境写一个最小的假 GPU device plugin（设备插件，一种部署在节点上向 kubelet 汇报设备的 gRPC 服务），跑通注册→上报→分配的完整 gRPC（一种跨进程远程调用协议）链路，并用一个开关复现"流关闭容量归零"的经典故障。
>
> 读完本篇，你将能从协议层解释扩展资源数字的来源。

## Background

没有 device plugin 之前，硬件厂商想让自己的卡被 Kubernetes 调度，只能改 kubelet 源码。kubelet（集群里每台节点上的"节点管家"，负责真正启动容器）是核心组件，厂商定制版意味着每次社区升级都要重打补丁。NVIDIA、AMD 各养一套分叉，社区版本裂得越来越远。

痛点的本质是"通用调度器不该懂每家的硬件"。调度器需要的只有三件事：节点上有什么设备、健康吗、分配时往容器里注入什么。这三件事完全可以由懂硬件的人在一旁回答。

于是 Kubernetes 1.10 把答案标准化为 device plugin 框架：K8s 只定义 gRPC 接口，厂商在节点上部署一个独立进程实现接口即可，kubelet 升级与厂商驱动解耦。本实验的假 GPU 插件与 NVIDIA 官方插件实现的是同一套接口。

## What

device plugin 是部署在每个节点上的 gRPC 服务：进程启动后向 kubelet 注册自己，通过一条常驻流持续上报设备清单，并在有 Pod 申请设备时收到分配回调。

它上报的资源键必须带域名（如 `example.com/fakegpu`、`nvidia.com/gpu`），这类键称为扩展资源（extension resource，K8s 内置资源之外的记账型资源）。

一句话心智模型：**插件是酒店前台，kubelet 是预订系统**——前台持续同步房态（ListAndWatch），客人到店时前台递房卡（Allocate）。但和酒店前台不同的是，前台不真的带客进房：挂载设备文件等动作由 kubelet 执行，插件只提交"注入单"。

注入单有三种形态：环境变量、设备文件挂载，或 CDI 规格（Container Device Interface，容器设备接口，用一份标准配置文件声明容器要挂载哪些设备）。本实验只用环境变量，前两种形态是后续项目的展开。

三接口分工：

| 接口 | 方向 | 职责 |
|---|---|---|
| Register | 插件 → kubelet | 一次性自我介绍（版本、socket 名、资源键） |
| ListAndWatch | kubelet ← 插件 | 常驻流，推送设备清单与健康状态 |
| Allocate | kubelet → 插件 | Pod 落地时回调，返回每个容器的注入物 |

三接口的完整时序（注册与常驻上报、分配回调两个阶段）：

![Device Plugin 三接口时序](images/dp_handshake.sequence.svg)

> 🌐 **交互版**：[在线打开（GitHub Pages）](https://yong-huang.github.io/hands-on-kubernetes/device-plugin/01_minimal_fakegpu/images/dp_handshake.sequence.html)（或本地打开 [`images/dp_handshake.sequence.html`](images/dp_handshake.sequence.html)）。

## When to Use

典型场景：硬件厂商接入调度（GPU/NPU/FPGA 各自实现插件；SR-IOV 网卡——Single Root I/O Virtualization，把一张物理网卡硬件虚拟成多张虚拟网卡的技术——也走同一套协议）；自研加速卡的 K8s 化；像本实验这样在无卡环境学习接入协议与设备记账。

何时不用：只想验证"调度器认数字"的调度/配额行为——labs/31 直接 patch Node status 更省事，不涉及任何 gRPC；新设计的异构资源平台则应评估 DRA（Dynamic Resource Allocation，K8s 1.34 起稳定的下一代资源分配机制）。

同类方案对比：

| 方案 | 差异 | 什么时候选它 |
|---|---|---|
| patch Node status（labs/31） | 只有数字，无设备语义 | 调度/配额机制验证 |
| Device Plugin（本实验） | 有健康、有分配回调、可注入设备 | 厂商接入的事实标准 |
| DRA（1.34+ GA） | 声明式申请，调度器深度参与 | 新一代异构平台设计 |

## Quick Start

前置条件：kind 集群已就绪（见 [labs/01](../../labs/01_setup_env/README.md)），kubectl 当前 context 指向它；本机有 docker、jq（`brew install jq`）与 Go 1.26+（go.mod 要求 1.26）。

若拉取 Go 依赖超时，可设置国内代理：`GOPROXY=https://goproxy.cn,direct`。

```bash
cd device-plugin/01_minimal_fakegpu
./fakegpu.sh build     # 静态编译 + 镜像装入 kind
./fakegpu.sh install   # 部署插件 DaemonSet 并等注册完成
./fakegpu.sh verify    # 节点出现假卡
```

verify 的真实输出（k8s-learn 三节点集群，每个节点一行）：

```text
=====> [verify] 节点 allocatable 出现 8 张假卡
k8s-learn-control-plane	fakegpu=8
k8s-learn-worker	fakegpu=8
k8s-learn-worker2	fakegpu=8
  ^ 与 labs/31 直接 patch node status 不同: 这份数字由 kubelet 经 gRPC 从插件处取到
```

再跑一个申请 1 张假卡的 Pod，验证分配回调真的发生过：

```bash
./fakegpu.sh run
```

```text
=====> [run] 查看 Pod 环境变量: Allocate 注入的 FAKE_GPU_IDS
FAKE_GPU_IDS=[fakegpu-6]
  ^ 出现 [fakegpu-N] = kubelet 真实回调了插件的 Allocate 并注入了环境变量
```

诚实预期：全程零真卡，能观测的是数字与环境变量，不是算力；Pod 启动到拿到 env 在本机约 1~2 分钟（容器创建较慢）。最后跑 `./fakegpu.sh pitfall` 可复现关流归零故障，`./fakegpu.sh clean` 恢复集群。

## How It Works

### 注册：方向反转的握手

直觉上"kubelet 去发现插件"，实际是插件主动连接 kubelet 的 socket（unix socket，同机进程间的通信管道）发起 Register。之后 kubelet 反过来连插件的 socket 调 ListAndWatch。

两方的 socket 必须在同一个目录 `/var/lib/kubelet/device-plugins/`。DaemonSet 里 hostPath（把节点真实目录原样挂进容器文件系统的卷类型）挂载该目录正是为此——不挂载，插件 Pod 里创建的 socket 就落在容器私有文件系统上，kubelet 永远找不到。

### ListAndWatch：一条不能断的流

设备清单通过服务端推送的流下发，插件发完清单**不能** return：流一关闭，kubelet 把它理解为"插件进程死了"，容量立刻归零。正确姿势是发完清单后阻塞住，周期性重发（心跳，即定期重传以防对端判定失联），顺便把健康状态变化也带出去。

`./fakegpu.sh pitfall` 用环境变量开关复现了这条故障路径。

### Allocate：数字在调度期比较，注入在落地期发生

调度器只比较 requests 与节点 allocatable（可分配量，节点容量减去已分配）两个数字，不做任何硬件检查。真正"发房卡"发生在 Pod 被绑定的节点上：kubelet 回调 Allocate，插件返回注入物，容器启动时环境变量就出现了。

注入单的三种形态在此各有一站：环境变量（本实验）、Devices 设备文件挂载、CDI 规格（分别见 [docs/device_plugin.md](../../docs/device_plugin.md) 清单的项目 4 与项目 5）。

### 清单里每个字段的为什么

```yaml
env: [{name: STREAM_MODE, value: "hold"}]   # 踩坑对照开关：close=发完关流，复现容量归零
volumeMounts:
- {name: dp-sock, mountPath: /var/lib/kubelet/device-plugins}  # 不挂载 = 注册无人应答
tolerations: [{operator: Exists}]           # 放行污点(taint)：kind 控制面默认带污点，不放行插件上不去节点
resources.limits.example.com/fakegpu: 1     # 扩展资源 requests 必须等于 limits：设备不可超卖
```

## Pitfalls & Q&A

- **ListAndWatch 发完就 return**：容量归 0，插件日志毫无异常——故障在协议语义不在代码错误
- **资源键不带域名**：`gpu` 这种裸键过不了准入，必须 `域名/名字` 形态
- **注册后无上报**：注册成功只代表"前台登记了"，容量数字来自 ListAndWatch 流；流没建立，数字永远不出现
- **构建产物与源码目录同名**：`COPY envprint /envprint` 会把同名目录整棵复制进镜像，启动报 `is a directory`

Q1：与 labs/31 的 patch 方案本质差异在哪？
patch 直接改 Node status 存储，kubelet 只是旁观者；device plugin 的数字由 kubelet 从插件拉取并维护，附带设备级语义（健康、按 ID 分配）。labs/31 验证"调度器只认数字"，本实验补齐"数字从哪来"。

Q2：插件崩溃时，已经在跑的 Pod 会怎样？
已分配的设备记账保留，在跑 Pod 不受影响；新 Pod 申请该资源会因容量归 0 而 Pending。插件重启并重新注册后容量恢复。

生产插件必须处理这种重注册场景，展开见 [docs/device_plugin.md](../../docs/device_plugin.md) 清单的项目 2。

Q3：为什么插件不需要 RBAC 授权？
插件全程只与所在节点的 kubelet socket 通信，不访问 API server，没有任何 K8s API 权限需求。labs/31 的 patch 方案反而需要 `nodes/status` 写权限，两者安全面完全不同。

Q4：将来换真卡要改什么？
把假插件 DaemonSet 换成厂商实现（如 NVIDIA k8s-device-plugin），资源键随之换成 `nvidia.com/gpu`；调度、配额、监控等上层用法不变——本实验的验收脚本可以直接迁移做冒烟测试。
