# 03 · 健康上报传播链：Unhealthy 的三段传播

## Background

Device.Health 字段是插件向 kubelet 表达"这台设备坏了"的入口。01 的插件健康位恒为 Healthy；本实验给插件加一条**控制文件触发通道**（hostPath 里直写 healthctl.json，插件轮询），把 fakegpu-3 标 Unhealthy，实测传播链的三段：allocatable 扣减 → 新 Pod 隔离 → 在跑 Pod 不受影响。

## What

| 断言段 | 操作 | 实测 |
|---|---|---|
| unhealthy | docker exec 写 healthctl.json | allocatable **8→7**（kubelet 扣减坏设备） |
| isolation | 新 Pod 申请 1 卡 | 分到 fakegpu-4（**坏设备 fakegpu-3 被隔离**） |
| recover | 清控制文件 | allocatable 回 8；插件删除后在跑 Pod 记账保留 |

插件侧实现：ListAndWatch 每 2s 重推当前清单（全量帧，含健康位）——kubelet 按 ID+Health 对比产生扣减。

## Quick Start

```bash
./health_check.sh all    # 全流程（build → deploy → unhealthy → isolation → recover → clean）
```

## How It Works

传播链三段：① 插件在 ListAndWatch 流上推送 Unhealthy 帧 → ② kubelet 更新节点 allocatable（8→7）并更新自身的设备健康账本 → ③ 调度器只看 allocatable 数字，后续 Pod 的 Allocate 回调只会分 Healthy 设备。在跑 Pod 的设备由 kubelet 记账保留——插件删除也不回收（重启 Pod 才重新走 Allocate）。

## Pitfalls & Q&A

**Q1: 触发通道为什么选控制文件而不是信号/socket？**
hostPath 目录对 host 侧（docker exec）和插件（文件轮询）同时可写可读，零新增依赖——信号要向多副本插件逐个发，socket 要写客户端。传播链路（ListAndWatch 帧）与通道无关。

**Q2: ListAndWatch 推全量帧还是增量？**
协议允许两者；全量（带健康位）实现最简，kubelet 按 ID 对比。NVIDIA 插件也是全量重推。
