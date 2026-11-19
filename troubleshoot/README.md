# 🚑 troubleshoot 线：Kubernetes 故障注入与排障 18 项目

> 本仓库的第六条动手线：制造真实故障 → 按方法论排查 → 修复 → baseline 断言全绿。全部软故障跑在共享的 k8s-learn 集群（namespace 级、完全可逆），组件级破坏（Node NotReady / 控制面停摆）跑在一次性 chaos kind 集群，用完即删。规划清单：[docs/troubleshooting.md](../docs/troubleshooting.md)（阶段/验收/提示词/与 cka.md 的分工表）。

## 📐 系列约定（每篇实验 README 必须遵守）

1. **排查路径完整实录**：每篇 README 的 Quick Start 至少走一遍真实故障的"现象 → 第一现场命令 → 逐层定位"全过程（真实输出块），不允许只给"答案"
2. **修复必须可验收**：修复动作只由学习者完成（fault.sh 不代修），修复完成的唯一判据是 `baseline.sh` 十项断言全绿
3. **注入前先全绿**：任何故障注入前必须先跑一次 baseline 全绿——证明"病人原本健康"，否则修完了说不清是修好还是本来就好
4. **因果关系复注**：修复后复注原故障（再坏一次），证明修复与故障是因果关系而非碰巧

## 快速开始

```bash
# 前置：labs/01 的 k8s-learn kind 集群（3 节点）；Docker 重启后需先 docker start 三容器
kubectl config use-context kind-k8s-learn
cd troubleshoot/01_victim_target
./victim.sh all          # build → deploy → baseline（首次应 10 ✓）
./victim.sh clean        # 拆场
```

## 实验总表

| 项目 | 故障域 | 一句话 | 状态 |
|:---|:---|:---|:---:|
| [01_victim_target](01_victim_target/README.md) | 靶场与体检单 | victim 四段链路 + baseline 十断言（全线的"病人"与判据） | ✅ |
| 02_crashloop_taxonomy | Pod 启动 | CrashLoopBackOff 四型分类（logs --previous 指纹） | |
| [03_imagepull_family](03_imagepull_family/README.md) | Pod 启动 | ImagePullBackOff 家族（三类失败指纹） | ✅ |
| [04_pending_trio](04_pending_trio/README.md) | 调度 | Pending 三重奏：资源/污点/亲和的消息指纹 | ✅ |
| [05_oom_memory](05_oom_memory/README.md) | 资源 | OOMKilled 与内存账（exit 137、QoS 等级） | ✅ |
| 06_eviction_qos | 资源 | 驱逐现场与 QoS 排序（受控内存压力） | |
| [07_svc_blackhole](07_svc_blackhole/README.md) | 网络 | Service 不通五连（get ep 第一现场） | ✅ |
| [08_dns_split](08_dns_split/README.md) | 网络 | DNS 故障双面（Pod 侧 vs CoreDNS 侧） | ✅ |
| 09_netpolicy_wall | 网络 | NetworkPolicy 看不见的墙（策略反推） | |
| 10_pvc_pending | 存储 | PVC Pending 四因（含假 Pending） | |
| [11_sts_traps](11_sts_traps/README.md) | 存储 | StatefulSet 三坑（不可变/卡位/partition） | ✅ |
| [12_config_inject](12_config_inject/README.md) | 配置 | 配置注入三坑（静默故障） | ✅ |
| [13_rbac_403](13_rbac_403/README.md) | 权限 | RBAC 403 全链路（auth can-i） | ✅ |
| [14_quota_limit](14_quota_limit/README.md) | 配额 | Quota 与 LimitRange 拒绝矩阵 | ✅ |
| [15_node_notready](15_node_notready/README.md) | 组件 chaos | Node NotReady（lease 时钟、驱逐容忍） | ✅ |
| [16_plane_down](16_plane_down/README.md) | 组件 chaos | 控制面单组件停摆（缺席指纹） | ✅ |
| [17_metrics_hpa](17_metrics_hpa/README.md) | 观测 | metrics-server 挂与 HPA 失灵 | ✅ |
| [18_final_exam](18_final_exam/README.md) | 毕业 chaos | 🏁 随机三故障限时排障（30 分钟计分） | ✅ |

故障池设计（每种故障的注入方式/指纹/修复要点）见 [docs/troubleshooting.md](../docs/troubleshooting.md) 逐项目条目。

## 已知图债

- 02 的诊断分流决策树暂为 ASCII 版（README 内嵌）：archify workflow 渲染器的固定 v1 布局对 7 节点决策树（列距/间隙硬约束）放不下；待渲染器支持后补渲染版。

## 环境纪律

- victim 与调试镜像一律本地构建（FROM scratch 静态二进制）——镜像源的 busybox/alpine blob 残缺会让 kind load 失败
- chaos 项目（15/16/18）的 kind 集群由各项目脚本 create/destroy，命名 `chaos-*`，绝不复用共享集群
- 与 cka.md 项目 22-30 是"限时速修 vs 深度排障"的分工，做完一条再走另一条会非常快（映射表见清单文末）
