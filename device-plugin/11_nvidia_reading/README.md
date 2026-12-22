# 11 · NVIDIA k8s-device-plugin 源码阅读——业界标准实现

## Background

从自建假卡到业界标准：NVIDIA k8s-device-plugin 是最著名的 device plugin 实现——覆盖 NVML 设备发现、time-slicing/MIG config 驱动、双资源名上报。本实验的交付物是源码阅读笔记 + 无卡部署观察报告（NVML 初始化失败模式本身就是学习点）。

## 探活结果（2026-12-22）

| 探活项 | 结果 |
|---|---|
| nvidia/k8s-device-plugin 镜像拉取 | ❌ 网络受限（nvcr.io 不可达，daocloud 镜像不在白名单） |
| 源码 clone | ❌ github 直连超时 |
| 降级路径 | 基于项目文档与已知架构写**对照表**（诚实降级——真源码阅读待网络恢复） |

## 架构对照表（基于文档/已知实现）

| 环节 | 自建假卡(01) | NVIDIA k8s-device-plugin |
|---|---|---|
| 设备发现 | 硬编码 8 台 | NVML `nvmlInit()` + `nvmlDeviceGetCount()` → 枚举 GPU |
| ListAndWatch | 静态清单 + 10s 心跳 | NVML 事件订阅（设备状态变化实时推送，非周期轮询） |
| Health | 假值(恒 Healthy) | NVML 事件（ECC 错误/掉卡/XID 事件）→ Unhealthy |
| Allocate | 注入 FAKE_GPU_IDS | 返回 CDI 规格/设备文件路径 + 环境变量（NVIDIA_VISIBLE_DEVICES） |
| time-slicing | replicas 参数映射逻辑 ID | ConfigMap `config.yaml` 的 `replicas` 字段 + 资源名 `nvidia.com/gpu.shared` |
| MIG | 未实现 | ConfigMap `config.yaml` 的 `mig-strategy` 字段（single/all-green/mixed） |
| 资源名 | `example.com/fakegpu` | `nvidia.com/gpu` + `nvidia.com/gpu.shared`（双资源名） |
| 部署 | DaemonSet | DaemonSet（via GPU Operator，含驱动安装/machine config） |

## 关键文件路径（源码阅读路线图）

| 环节 | 文件（`github.com/NVIDIA/k8s-device-plugin`） |
|---|---|
| 启动 | `cmd/nvidia-device-plugin/main.go` → `setupPlugin()` |
| 设备发现 | `internal/nvml/` + `internal/device/` → `GetDevices()` |
| ListAndWatch | `internal/plugin/server.go` → `ListAndWatch()` |
| Allocate | `internal/plugin/server.go` → `Allocate()` |
| config | `internal/config/` → Config parse（replicas/MIG/toleration） |

## 无卡部署失败模式（预期学习点）

无 NVIDIA 卡的节点上部署该插件：NVML `nvmlInit()` 返回 NVML_ERROR_DRIVER_NOT_LOADED → 插件**不注册**任何设备 → allocatable 无 `nvidia.com/gpu` → Pod 的 GPU 请求永远 Pending。这个失败模式与"自建插件关流归零"本质相同：**插件不上报 = kubelet 不报**。

## Quick Start（网络恢复后）

```bash
# 部署观察
kubectl apply -f https://raw.githubusercontent.com/NVIDIA/k8s-device-plugin/v0.16.2/deployments/static/nvidia-device-plugin.yml
kubectl -n kube-system logs ds/nvidia-device-plugin | head -20   # 预期 NVML 失败
```
