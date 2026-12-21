# 21 · K8s 指标深入：cAdvisor 深入 + 同语义对拍 + mixin 单测

## Background

云原生指标的第二层是"深入"：跨源指标是否同语义（对拍）、mixin 风格规则是否可验证。本实验在 lab 20 的栈上做三件事：cAdvisor 容器级指标带 pod 维度可用；node-exporter 与 kubelet summary 做**同语义双源对拍**（实测字节级相等）；kubernetes-mixin 风格的 NodeFilesystemAlmostFull 规则用 promtool 单测钉死 pending→firing 时序。

## What

栈沿用 lab 20（monitoring namespace 的采集层 + 端口转发 9091）。

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| cadvisor | `container_cpu_usage_seconds_total` / `container_memory_working_set_bytes` | 容器级指标带 pod/namespace 维度，多 pod 可见 |
| reconcile | `node_filesystem_avail_bytes{mountpoint="/var"}` vs kubelet `stats/summary` 的 `node.fs.availableBytes` | **同语义双源对拍 0.00%**（字节级相等） |
| mixin | promtool 单测 NodeFilesystemAlmostFull | nodeA 6% 可用 → pending(2m)→firing(6m)；nodeB 40% 全程静默 |

⚠️ 对拍配对选型是本实验的核心教学点：kubelet summary 的 `memory.availableBytes` 是 cadvisor 口径（total−容器用量），与内核 MemAvailable **不同义**——实测差 66%；换成文件系统可用字节（两侧同源 statfs）后差 0.00%。

## When to Use

典型场景：跨源指标一致性审计（同一资源、两种采集路径，数字必须咬合）；节点磁盘告警规则上线前验证；cAdvisor 指标的维度可用性检查（pod 级聚合的前置条件）。

何时不用：单源数据内部一致性（无对拍对象）；ksm 已部署时（对象计数对拍走 ksm 口径——本实验因 ksm 镜像不可达做了方法等价降级，见 Q1）。

## Quick Start

```bash
./k8s_metrics_check.sh all     # 栈兜底起 → cadvisor → reconcile → mixin → 清理
./k8s_metrics_check.sh reconcile  # 只跑双源对拍
```

成功判据：cAdvisor 指标带 pod 维度（≥2 pod）；磁盘对拍差 ≤2%（实测 0.00%）；mixin 单测 SUCCESS。

诚实预期：对拍节点固定 `k8s-learn-worker`（可改 K8S_NODE）；fs 配对写死了 OrbStack kind 的 btrfs `/var` 形态——其它环境先查 node-exporter 的 mountpoint/fstype 实际值再配对。

## How It Works

**同语义对拍**：node-exporter 与 kubelet summary 各自采集，但语义必须完全一致才能对拍——`node.fs.availableBytes` 与 `node_filesystem_avail_bytes` 都是 statfs 的 f_bavail（普通用户可用字节），在 kind 节点上是同一块 btrfs，实测字节级相等。任何"看起来像"的配对（内存 available）先做语义核查再进断言。

**mixin 单测**：kubernetes-mixin 的规则以"合成序列 + 时间推进断言"验证——nodeA 的 avail/size 比值恒 6%（<10% 阈值）→ 2m 时 pending、6m（for: 5m 满一个评估周期）时 firing；nodeB 40% 全程 ALERTS 无样本。expr 里的 fstype 排除列表与 readonly==0 双条件也在测试里被覆盖。

## Pitfalls & Q&A

### Q1：为什么 ksm 对拍降级了？

kube-state-metrics 镜像不可达（registry.k8s.io 直连/镜像均失败）。降级方法：对象级对拍改为**节点级对拍**（kubelet summary vs node-exporter），方法学完全等价——"同一资源、两条采集路径、数字咬合"。ksm 到位后可无缝追加 pod/deploy 计数对拍。

### Q2：summary 的 memory.availableBytes 为什么不能和 MemAvailable 对拍？

**口径不同**：cadvisor 的 available = total − 容器用量（把 page cache 当可用），内核 MemAvailable 会把可回收 cache 算进去——实测 5.39GB vs 16.01GB 差 66%。跨源对拍第一定律：先证明两个指标**同源同算**，再谈数字。文件系统对（statfs f_bavail）是天然的严格同源配对。

### Q3：stats/summary 的访问路径为什么带 /proxy？

k8s 1.36 上 `/api/v1/nodes/<n>/stats/summary` 短路径已移除，走节点代理 `/api/v1/nodes/<n>/proxy/stats/summary`。host 上用 admin kubeconfig（lab 20 的 RBAC 只授予了抓取 Pod 所需权限，host kubectl 是集群管理员身份）。

### Q4：node-exporter 在 kind 节点上为什么没有 mountpoint="/"？

OrbStack kind 节点的根是 overlay——node-exporter 看到的挂载是 /var、/etc/hosts 等（btrfs/tmpfs 形态）。对拍前先 `node_filesystem_*` 裸查列出实际 mountpoint，再选与 summary fs 同一块盘的挂载点。
