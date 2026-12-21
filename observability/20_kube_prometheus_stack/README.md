# 20 · kube-prometheus 栈 on kind：镜像预载 + 四组 targets

## Background

云原生监控的入口题：在 Kubernetes 上把采集层跑起来，并验证"每一组该被抓的目标都活着"。验收口径是 **镜像预载 + targets 四组全 up**（node-exporter / kubelet / cAdvisor / prometheus-self）。实验期间 chart 源全线不可达（prometheus-community.github.io、gh-proxy、镜像站逐一实测失败），采集层以**手工清单等价实现**——镜像全部来自本地已有版本（零拉取），kubernetes_sd 的 node 角色自动发现，四组 targets 语义不变。

## What

栈（k8s-learn 三节点 kind）：monitoring namespace + node-exporter DaemonSet（hostNetwork 直挂 9100）+ Prometheus Deployment（ConfigMap 承载 kubernetes_sd 配置）+ RBAC（节点级指标最小权限）。

| 断言段 | 手段 | 教学断言 |
|---|---|---|
| up | `load_images.sh` 预载 + 每节点 `crictl images` 验证 | 两个镜像零拉取（本地命中 skip），三节点全部落地 |
| targets | Prometheus `/api/v1/targets` | node-exporter 3/3、kubelet 3/3、cAdvisor 3/3、prometheus 1/1 全 up |

镜像预载走仓库既有的 `scripts/load_images.sh`（本地已有镜像自动 skip-pull → docker save → cp 入节点 → ctr import），这就是"预载"的完整语义：**in-cluster 的 imagePullPolicy=IfNotPresent 直接命中节点本地镜像，注册表完全不在链路上**。

## When to Use

典型场景：离线/弱网环境的集群监控交付（镜像包预置 + 手工清单）；operator 引入前的采集层验证；kubernetes_sd relabel 的教学拆解。

何时不用：有可用网络（直接 helm 装 kube-prometheus-stack，operator 版本管理与默认规则更完整）；已由云厂商托管监控覆盖。

## Quick Start

```bash
./kube_stack_check.sh all      # 集群锁定 → 预载 → 部署 → targets → 清理
./kube_stack_check.sh targets  # 只跑四组断言（需先 up）
```

成功判据：三节点 crictl 可见预载镜像；rollout 后四组 targets 全 up（脚本轮询容忍启动爬升，实测约 30s 内收敛）。

诚实预期：本方案没有 operator 的 ServiceMonitor/PrometheusRule 生态与默认告警规则——lab 29 的约定门禁与 lab 21 的 mixin 单测在清单维度补上这一课。

## How It Works

四组 targets 的发现方式（全部 kubernetes_sd，零静态地址）：
- **node-exporter**：node 角色发现节点，relabel `__address__` 由 `:10250` 改写为 `:9100`（hostNetwork 直挂）
- **kubelet**：node 角色 + `scheme: https`，凭证走 ServiceAccount token 文件，`insecure_skip_verify`（kind 自签证书）
- **cAdvisor**：同 kubelet，`metrics_path: /metrics/cadvisor`
- **prometheus**：static localhost:9090（自监控基线）

## Pitfalls & Q&A

### Q1：为什么放弃了 helm/kube-prometheus-stack 正装？

实测三条路径全断：官方 chart repo（github.io 超时）、gh-proxy/ghfast 代理（404/超时）、kubesphere 镜像站（可达但只有 85~96 版本，其 github releases 的 tgz 直连也断）。而**镜像**全部本地已有——chart 拿不到但镜像拿得到时，手工清单是唯一自洽路径。若网络恢复，helm 正装 + 镜像预载的组合更完整（operator 提供 ServiceMonitor 生态）。

### Q2：镜像预载为什么能"零拉取"？

`load_images.sh` 对已存在镜像自动 skip-pull（`docker image inspect` 命中即跳过）——本实验的镜像在 observability 02~18 已全部落袋。预载验证不信任脚本自述，逐节点 `crictl images` 复核。

### Q3：kubelet 抓取为什么要 SA token？

kubelet 的 https 端点要求认证：`authorization.credentials_file` 指向 Pod 内的 SA token，ClusterRole 授予 `nodes/metrics`、`nodes/stats`、`nodes/proxy`（cAdvisor 同源）。漏掉 RBAC 的症状是 kubelet/cAdvisor 组全部 403。

### Q4：targets 断言为什么要轮询？

部署完成后 Prometheus 首轮抓取需要 1~2 个周期，四组并非同时 up（实测 node-exporter 先绿、cAdvisor 随后、self 最后）——脚本以 5s 步进轮询 100s，等"全绿"而非"出现"。
