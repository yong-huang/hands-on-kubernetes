#!/usr/bin/env bash
# ============================================================
# kind 集群生命周期小工具: 多集群共存时按需启停, 防止内存挤兑
# ( OrbStack 内存压力大时会直接 kill 节点容器 —— 与其被杀, 不如主动停 )
# 节点容器命名约定: kind 的节点容器叫 <集群名>-<角色>, 如 k8s-learn-worker
#
# 用法:
#   clusterctl.sh list             全部 kind 集群 + 节点容器状态一览
#   clusterctl.sh start <名称>     启动集群(节点容器 docker start, 数据无损)
#   clusterctl.sh stop <名称>      停止集群(释放内存; 随时可 start 拉回)
#   clusterctl.sh rm <名称>        彻底删除集群(kind delete cluster, 释放磁盘)
# ============================================================
set -euo pipefail

# 输出某集群的全部节点容器: "名字\t状态"; 找不到输出空
cluster_containers() {
    docker ps -a --format '{{.Names}}\t{{.Status}}' | grep -- "^$1-" || true
}

list() {
    printf '%-16s %s\n' "集群" "节点容器状态"
    for c in $(kind get clusters 2>/dev/null); do
        local out
        out=$(cluster_containers "${c}")
        if [ -z "${out}" ]; then
            printf '%-16s %s\n' "${c}" "(找不到节点容器?)"
            continue
        fi
        local up total
        up=$(echo "${out}" | grep -c "Up " || true)
        total=$(echo "${out}" | wc -l | tr -d ' ')
        printf '%-16s %s\n' "${c}" "${up}/${total} 运行"
    done
}

start() {
    local name="${1:?用法: clusterctl.sh start <集群名>}"
    echo "[start] ${name}"
    cluster_containers "${name}" | awk -F'\t' '{print $1}' | xargs -r docker start
    kubectl config use-context "kind-${name}"
    sleep 5
    kubectl get nodes 2>/dev/null || echo "(节点还在就绪中, 稍后再 kubectl get nodes)"
}

stop() {
    local name="${1:?用法: clusterctl.sh stop <集群名>}"
    echo "[stop] ${name} (数据保留, start ${name} 可拉回)"
    cluster_containers "${name}" | awk -F'\t' '{print $1}' | xargs -r docker stop
}

rmc() {
    local name="${1:?用法: clusterctl.sh rm <集群名>}"
    echo "[rm] 彻底删除集群 ${name} (不可恢复)"
    kind delete cluster --name "${name}"
}

cmd="${1:-list}"
case "${cmd}" in
    list)  list ;;
    start) shift; start "${1:-}" ;;
    stop)  shift; stop "${1:-}" ;;
    rm)    shift; rmc "${1:-}" ;;
    *) echo "用法: clusterctl.sh [list|start <名>|stop <名>|rm <名>]" >&2; exit 1 ;;
esac
