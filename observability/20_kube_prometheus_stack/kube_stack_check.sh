#!/usr/bin/env bash
# =============================================================================
# 20 · kube-prometheus-stack on kind —— 主演示脚本
# 覆盖: 集群锁定 -> 镜像预载(load_images 入 kind 节点) -> 清单部署
#       -> 四组 targets 全 up(node-exporter/kubelet/cAdvisor/prometheus-self) -> 清理
# ⚠️ 方案说明: helm chart 源全断(github.io/gh-proxy/镜像站实测), 采集层以手工清单
#    等价实现, 镜像全部使用本地已有版本(零拉取); operator 版待网络恢复后补全
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="k8s-learn"
NS="monitoring"
PF_PORT=9091
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo ../..)"
LOAD="$ROOT/scripts/load_images.sh"
PROM="http://localhost:$PF_PORT"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

ensure_pf() {
    pkill -f "port-forward.*svc/prometheus.*$PF_PORT" 2>/dev/null || true
    kubectl --context "kind-$CLUSTER" -n $NS port-forward svc/prometheus $PF_PORT:9090 \
        >/dev/null 2>&1 &
    PF_PID=$!
    local i=0
    until curl -sf -m 3 "$PROM/-/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -ge 30 ] && { echo "    [!] Prometheus 30s 未就绪" >&2; exit 1; }
        sleep 1
    done
}

# ----------------------------- 1. 集群 + 镜像预载 -----------------------------
do_up() {
    step "up" "集群锁定 + 镜像预载(load_images 入 kind 节点, 本地镜像零拉取)"
    bash "$ROOT/scripts/ensure_cluster.sh" "$CLUSTER" >/dev/null 2>&1
    kubectl --context "kind-$CLUSTER" config current-context

    bash "$LOAD" prom/prometheus:latest quay.io/prometheus/node-exporter:v1.8.2 2>&1 \
        | grep -E "\[skip\]|\[pull\]|导入|灌入|节点" | head -8

    # 预载验证: 每个节点的 ctr 里都应有 node-exporter 镜像
    local nodes="k8s-learn-control-plane k8s-learn-worker k8s-learn-worker2" node ok=0
    for node in $nodes; do
        if docker exec "$node" crictl images 2>/dev/null | grep -q "node-exporter"; then
            note "预载确认: $node ✓"
            ok=$((ok+1))
        else
            note "预载确认: $node ✗"
        fi
    done
    [ "$ok" -ge 2 ] && echo "    [ok] 镜像预载落地(≥2 节点可见)" \
        || { echo "    [FAIL] 预载未落地" >&2; return 1; }

    kubectl --context "kind-$CLUSTER" apply -f configs/manifests/ >/dev/null
    kubectl --context "kind-$CLUSTER" -n $NS rollout status deploy/prometheus --timeout=180s \
        || { echo "    [FAIL] prometheus 未就绪" >&2; return 1; }
    ensure_pf
    note "Prometheus 部署完成, 端口转发 $PF_PORT"
}

# ----------------------------- 2. 四组 targets 全 up -----------------------------
do_targets() {
    step "targets" "断言四组 targets 全 up (node-exporter/kubelet/cAdvisor/prometheus)"
    local i=0
    while true; do
        local ok
        ok=$(curl -sf -m5 "$PROM/api/v1/targets" | python3 -c "
import json, sys
ts = json.load(sys.stdin)['data']['activeTargets']
groups = {}
for t in ts:
    j = t['labels'].get('job', '?')
    g = groups.setdefault(j, {'up': 0, 'all': 0})
    g['all'] += 1
    if t['health'] == 'up':
        g['up'] += 1
need = {'node-exporter': 3, 'kubelet': 3, 'cAdvisor': 3, 'prometheus': 1}
allup = all(j in groups and groups[j]['up'] == n for j, n in need.items())
print('1' if allup else '0')
for j, n in need.items():
    g = groups.get(j, {'up': 0, 'all': 0})
    print(f\"    {j}: {g['up']}/{g['all']} up (期望 {n}/{n})\")")
        echo "$ok" | head -5
        [ "$(echo "$ok" | head -1)" = "1" ] && break
        i=$((i+1)); [ $i -ge 20 ] && { echo "    [FAIL] 四组 targets 未全部 up" >&2; return 1; }
        sleep 5
    done
    echo "    [ok] 四组 targets 全 up"
}

# ----------------------------- 3. 清理 -----------------------------
do_clean() {
    step "clean" "kubectl delete 部署 + 收端口转发"
    pkill -f "port-forward.*svc/prometheus.*$PF_PORT" 2>/dev/null || true
    kubectl --context "kind-$CLUSTER" delete -f configs/manifests/ --wait=false >/dev/null 2>&1 || true
    note "清理完成(集群保留)"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)      do_up ;;
        targets) do_targets ;;
        clean)   do_clean ;;
        all)     do_up; do_targets; do_clean ;;
        *) echo "可用: up | targets | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
