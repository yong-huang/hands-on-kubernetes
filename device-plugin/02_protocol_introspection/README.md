# 02 · 协议逆向观测：socket 勘察、流直连与重注册对照

## Background

01 建了假卡插件的最小闭环，但"注册之后发生了什么"都在 kubelet 黑盒里。本实验把协议拆开看：socket 目录里的每一件实物、ListAndWatch 流上真实传输的设备清单、以及两条容量恢复路径的本质区别——**kubelet 重启走 checkpoint 零重注册**，**插件 pod 重建走真重注册**。

## What

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| sockets | 节点内 `ls` device-plugins 目录 | fakegpu.sock 在场（注册产物）+ kubelet_internal_checkpoint 实物 |
| probe | dp_probe（与插件同源 proto 的只读客户端）直连插件 unix socket | ListAndWatch 流上 8 台设备（ID/health）逐台可见 |
| krestart | 节点内 `systemctl restart kubelet` | 容量恢复 8 且插件 pod startTime 不变——**checkpoint 恢复零重注册** |
| reregister | 删插件 pod → DaemonSet 重建 | 流断容量归零 → 重注册回满 8 |

dp_probe 为什么不用 grpcurl：kubelet 的 device-plugin gRPC 服务**不支持 reflection**，grpcurl 反射路线对 kubelet.sock 与插件 socket 都会失败——用与插件同源 proto 编译的只读客户端，等价于"带 proto 的 grpcurl"。

## Quick Start

```bash
./introspect.sh all      # 全流程（前置：01 插件在场，自动补装）
./introspect.sh krestart # 只跑 kubelet 重启对照
```

成功判据：socket 勘察双实物在场；probe 打印 8 台设备；kubelet 重启后容量恢复且插件 pod startTime 不变；pod 重建走归零→重注册。

诚实预期：kubelet 重启期间节点会短暂 NotReady（本实验实测约 30s 恢复），全节点 pod 不受影响。

## How It Works

注册的产物是**插件 socket 出现在 kubelet 的 device-plugins 目录**——插件用 hostPath 把自己的 socket 暴露在节点真实文件系统，kubelet 才能反连。kubelet 的设备状态持久化在 `kubelet_internal_checkpoint`——重启后设备管理器从 checkpoint 恢复设备清单，并重连**还在场的**插件 socket；只有当 ListAndWatch 流断开（插件 pod 死亡）时才需要真正重注册。

## Pitfalls & Q&A

**Q1: 为什么 plugin pod 删了容量归零、kubelet 重启了却保持？**
前者是 ListAndWatch 流断开——kubelet 把"流关闭"理解为插件死亡，撤销设备；后者插件进程与 socket 都活着，kubelet 从 checkpoint 恢复并重连既有 socket。"插件的生死"以流为准，不以 pod 为准。

**Q2: dp_probe 直接调 ListAndWatch 会不会干扰 kubelet？**
ListAndWatch 是服务器推送的只读流，多客户端并发安全——kubelet 的连接与探针的连接互不干扰。探针带超时退出，不会持有流。Allocate 才是改状态的操作，探针刻意不调用。
