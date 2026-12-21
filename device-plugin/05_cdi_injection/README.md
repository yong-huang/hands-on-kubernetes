# 05 · CDI 设备注入：新一代容器设备接口（探活 + 代码交付）

## Background

CDI（Container Device Interface）是 OCI 生态的设备注入标准：插件生成 JSON 规范文件放 `/var/run/cdi/`，Allocate 返回 `CDIDeviceSpecs` 引用规范名，containerd 创建容器时按规范注入（设备/env/挂载）。相比传统 `Devices[]` bind-mount，CDI 可以一次性注入多设备/钩子/挂载，且规范可审计。

## 探活结论（2026-12-22）

| 探活项 | 结果 |
|---|---|
| `crictl info` 的 cdiIndex | **无此字段**（containerd 未配置 CDI） |
| `/var/run/cdi/` 与 `/etc/cdi/` 规范目录 | **不存在** |
| 结论 | kind 节点 containerd 默认未开 CDI，需改节点 config.toml（`enable_cdi = true`）并重启 containerd——**改节点配置需重建 kind 集群**（触发计划 fallback 条款） |

降级路径（计划已有）：跳过实测直接进项目 6，CDI 概念通过本实验交付的**代码 + 规范文件生成器**补齐；启用路径见下文，集群重建后本实验的代码可直接复用。

## What（已交付的实物）

| 交付物 | 说明 |
|---|---|
| `main.go` 的 CDIDeviceSpecs 注入代码 | Allocate 返回 `CdiDevices`（引用 `example.com/fakegpu=<id>` 规范名），编译通过——生产可用形态 |
| `gen_cdi_specs.sh` | 按 CDI v0.6.0 规范生成 8 台 fakegpu 的 JSON 规范文件（设备条目/容器编辑），写入节点 `/var/run/cdi/` |

## 启用路径（集群重建时执行）

1. kind 节点 config.toml 追加：`[plugins."io.containerd.grpc.v1.cri"] enable_cdi = true`（kubeadm_config patches 或自定义节点镜像二选一）
2. 重建集群 → `./gen_cdi_specs.sh <节点>` 写入规范文件
3. 部署本实验插件 → Pod 内断言 CDI 注入产物（`crictl inspect` 可见 CDI 注解/env）

## Pitfalls & Q&A

**Q1: CDIDevices 字段名注意**
k8s.io/kubelet v1beta1 的 Go 结构体字段名是 `CdiDevices`（小写 di），不是 `CDIDevices`——protobuf 生成器的缩写策略，编译报错时别按注释里的全大写找。

**Q2: CDI 与传统 Devices[] 的本质差异？**
Devices[] 是"单设备文件 bind-mount"（一次一个 HostPath/ContainerPath 对）；CDI 是"声明式注入清单"——一个规范名背后可以是设备+env+mount+钩子的任意组合。NVIDIA 的 MIG/time-slicing 产物都通过 CDI 规范表达。

**Q3: 为什么探活不通过就放弃实测？**
节点 containerd 配置属于集群级变更——改了要重建 kind（其它实验的集群状态全丢）。计划文档的 fallback 条款明确允许跳过实测（CDI 概念通过 NVIDIA 插件文档阅读补齐），不影响主线。
