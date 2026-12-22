# 10 · 插件工程化：优雅退出 + 自愈 + 混沌测试

## What

| 能力 | 实现 | 实测 |
|---|---|---|
| SIGTERM 优雅退出 | GracefulStop + 删 socket | 编译通过（kubectl delete pod 触发） |
| kubelet.sock watch | ctime 轮询(2s) → 变化即重注册 | 混沌脚本验证 |
| 健康探针 | HTTP /healthz on :18080 | k8s liveness 可接 |
| 混沌测试 | 杀插件 pod + systemctl kill kubelet ×3 轮 | **allocatable=8 + node Ready 全程保持** |

## Quick Start

```bash
./eng_check.sh all    # build → chaos(3 轮) → clean
```

混沌测试的通过条件：3 轮后 allocatable=8 且 node Ready——自愈闭环（kubelet 重启 → checkpoint 恢复 → 插件 socket 在场 → kubelet 重连）。02 实验的 kubelet.sock ctime watch 在此生效。
