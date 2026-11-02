#!/usr/bin/env bash
# ============================================================
# 实验脚本集群上下文防护: 确保 kubectl 指向预期集群
# 背景: 多项目共用本机 docker daemon 与一份 kubeconfig, 各项目的
#       练习/脚本都可能切换甚至清空 current-context —— 不校验就会
#       404 报错, 更糟的是静默把资源 apply 进别人的集群。
# 用法: ensure_cluster.sh <集群名>     (如: k8s-learn)
# 行为: 上下文不一致 -> 自动切换并提示; 集群节点容器被 OrbStack
#       回收退出 -> 自动 docker start 拉回(数据无损)。
# ============================================================
set -euo pipefail

EXPECTED="${1:?用法: ensure_cluster.sh <集群名>}"
CTX="kind-${EXPECTED}"

CURRENT=$(kubectl config current-context 2>/dev/null || echo "<未设置>")
if [ "${CURRENT}" != "${CTX}" ]; then
    echo "[ctx] 当前上下文是 ${CURRENT}, 预期 ${CTX} —— 自动切换"
    kubectl config use-context "${CTX}"
fi

if ! kubectl get nodes >/dev/null 2>&1; then
    echo "⚠️ 集群 ${EXPECTED} 不可达: 节点容器可能已退出, 尝试 docker start 拉回..." >&2
    docker ps -a --format '{{.Names}}' | grep -- "^${EXPECTED}-" | xargs -r docker start >&2 \
        || echo "(没有需要拉起的容器, 或启动失败 —— 继续尝试连接)" >&2
    sleep 10
fi
kubectl get nodes >/dev/null   # 仍失败则在此报错退出 (set -e); 成功时保持安静
