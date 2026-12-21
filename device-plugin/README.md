# 🔌 device-plugin 线：Kubernetes 设备接入 14 项目

> 本仓库的第五条动手线：从 device plugin（节点上向 kubelet 汇报设备的 gRPC 服务）协议白盒到 DRA 下一代标准。全部项目在零真卡的 kind 集群跑通——自建假卡插件上报 `example.com/fakegpu`，调度、配额、监控等上层机制与真卡集群一致。
> 规划清单：[docs/device_plugin.md](../docs/device_plugin.md)（阶段/验收/提示词）；与 labs/31（patch 记账模拟）、operators/08（消费方）的分工见清单末尾关系表。

## 快速开始

```bash
# 前置：labs/01 的 k8s-learn kind 集群（3 节点）就绪
kubectl config use-context kind-k8s-learn
cd device-plugin/01_minimal_fakegpu
./fakegpu.sh all     # build → install → verify → run → pitfall（一条命令全流程）
```

## 实验总表

| 项目 | 主题 | 一句话 | 状态 |
|:---|:---|:---|:---:|
| [01_minimal_fakegpu](01_minimal_fakegpu/README.md) | 极简假 GPU 插件 | Register/ListAndWatch/Allocate 三接口最小闭环 + 关流归零对照 | ✅ |
| [02_protocol_introspection](02_protocol_introspection/README.md) | 协议逆向观测 | socket/checkpoint 勘察 + dp_probe 直连 ListAndWatch 流 + kubelet 重启零重注册 vs 重注册对照 | ✅ |
| [03_health_report](03_health_report/README.md) | 健康上报 | Unhealthy 传播链三段实测：allocatable 8→7 → 坏设备隔离 → 恢复回 8 | ✅ |

后续 04-14 见 [docs/device_plugin.md](../docs/device_plugin.md) 总表（分配挂载 → 拓扑调度 → 生产化生态 → DRA 与毕业）。

## 学习路线

协议白盒（01-03）→ 分配与挂载（04-06）→ 拓扑与调度（07-09）→ 生产化与生态（10-12）→ 下一代 DRA 与毕业（13-14）。每项目都是独立可验收的实物（脚本断言通过 = 完成项）。
