# 04 · 真设备文件挂载：Allocate 的 Devices 注入

## Background

03 的 env 注入只是 Allocate 响应的一半——另一半是 `Devices[]`：插件返回节点 fs 上的设备文件路径，kubelet 以节点 root 把它 **bind-mount** 进容器的 `/dev/<id>`。本实验在 kind 节点内 mknod 出 8 个 char 设备（主次设备号 1:3 与 /dev/null 同款——"零设备"的可读写别名），Allocate 按 ID 返回对应路径，Pod 内逐台可见。

## What

| 断言段 | 手段 | 实测 |
|---|---|---|
| mknod | privileged 插件 pod 启动时创建 | 节点 fs 出现 fakegpu-0..7（8 个 char 设备） |
| verify | Pod 内 `ls /dev` + env | `/dev/fakegpu-0` 可见 + FAKE_GPU_IDS 同步到位 |

fallback 链路：mknod 失败 → Allocate 的 HostPath 回退节点必然存在的 `/dev/null`（学习目标——注入姿势——不变）。探针实测 mknod 成功（privileged pod 在 kind 节点容器内有效）。

## Quick Start

```bash
./lab04_check.sh build && ./lab04_check.sh deploy && ./lab04_check.sh verify && ./lab04_check.sh clean
```

成功判据：Pod 日志同时出现 FAKE_GPU_IDS 与 /dev/fakegpu-N；未申请卡的 Pod 无此设备（Devices 挂载只发生在 Allocate 回调过的容器）。

## How It Works

kubelet 在 Allocate 回调拿到 DeviceSpec 后，以节点 root 执行 `mount --bind <hostPath> <rootfs>/<containerPath>`——bind-mount 的语义是"同一设备文件的另一个入口"，权限位（rw）映射为 mount 选项。这与 volume mount 的区别：设备文件保持 char 设备属性（stat 可见），容器内 `ls` 时设备类型与主次号原样透传。

## Pitfalls & Q&A

**Q1: mknod 需要什么权限？**
CAP_MKNOD + root（或具足文件能力）。插件 pod 必须显式 `privileged: true`（或加 capability）——kind 节点容器内的 mknod 路径实测有效，但生产节点上应评估是否真的需要特权（NVIDIA 插件不用 mknod，走 CDI/Devices 路径的节点上设备文件已存在）。

**Q2: 为什么用 /dev/null 的设备号？**
1:3 是内核保留给 null 设备的主次号——mknod 出来的文件行为与 /dev/null 完全一致（可读写、丢弃/返回 EOF）。教学目标是验证 bind-mount 链路，不关心设备真实行为；生产插件此处换成真 GPU 的设备号（195:255 之类）。
