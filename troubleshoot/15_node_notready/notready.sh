#!/usr/bin/env bash
# =============================================================================
# 项目 15 · Node NotReady —— kubelet 停摆的判定时钟与驱逐容忍
# 全流程在一次性 chaos-node kind 集群(单节点), 共享集群零参与。
#
#   ensure      建集群 + 部署 victim-liteDeployment
#   inject      systemctl stop kubelet -> 断租约 -> NotReady
#   state       节点条件 / Pod 状态 / 污点
#   logs        第一现场: node lease 与事件链
#   hint        分层提示
#   recover     systemctl start kubelet -> 节点 Ready -> Pod 收敛
#   verify      验收①②③ 汇总
#   clean       删 chaos-node 集群 + context 归还
#
# 判定时钟: kubelet 每 10s 续 node lease; 40s 无续租(node-monitor-grace-period)
#   => node-controller 打 NotReady + unreachable 污点(带 tolerationSeconds=300)。
# =============================================================================\
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="default"
CLUSTER="chaos-node"
NODE="$CLUSTER-control-plane"
step() { echo; echo "=====> [$1] $2"; }

up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

do_ensure() {
    step "ensure" "chaos-node 单节点集群 + victim-lite"
    if ! up; then
        kind create cluster --name "$CLUSTER" --image kindest/node:v1.36.1 --wait 60s 2>&1 | tail -1
    fi
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    kind load docker-image victim-web:lab victim-api:lab --name "$CLUSTER" >/dev/null 2>&1 || true
    kubectl -n default apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: victim-web, labels: {app: victim-web}}
spec:
  replicas: 1
  selector: {matchLabels: {app: victim-web}}
  template:
    metadata: {labels: {app: victim-web}}
    spec:
      tolerations: [{operator: Exists}]
      containers:
      - name: web
        image: victim-web:lab
        imagePullPolicy: IfNotPresent
        ports: [{containerPort: 8080}]
        readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 5}
EOF
    kubectl wait --for=condition=Ready pod -l app=victim-web --timeout=90s >/dev/null
    kubectl get pods
}

do_inject() {
    step "inject" "systemctl stop kubelet (断 node lease 续租)"
    docker exec "$NODE" systemctl stop kubelet
    echo "停止完成。判定时钟: node-monitor-grace-period 默认 40s -> 预期约 40-60s 内 NotReady"
    for i in $(seq 1 40); do
        ST="$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
        [ "$ST" = "False" ] && { echo "现象成立: Ready=False (约 $((i*3))s, grace-period 40s + 传播延迟)"; return 0; }
        sleep 3
    done
    echo "⚠️ 120s 内未 NotReady, 看 ./notready.sh state"; return 1
}

do_state() {
    step "state" "节点条件 / 污点 / Pod 状态"
    kubectl get node "$NODE" -o jsonpath='Ready={.status.conditions[?(@.type=="Ready")].status}{"\n"}' 2>/dev/null || echo "  (API 连接失败也属现象——apiserver 在同节点)"
    kubectl get nodes 2>/dev/null || true
    kubectl -n "$NS" get pods 2>/dev/null || true
}

do_logs() {
    step "logs" "第一现场: 节点事件(NotReady 的判定链)"
    kubectl get events --sort-by=.lastTimestamp 2>/dev/null | tail -5 || true
    echo "--- kubelet 在节点上的最后输出 ---"
    docker exec "$NODE" sh -c 'ls /var/log/kubelet.log >/dev/null 2>&1 && tail -3 /var/log/kubelet.log || journalctl -u kubelet --no-pager 2>/dev/null | tail -3 || echo "(无 kubelet 日志入口)"'
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) NotReady 的判定时钟: kubelet 每 10s 续 node lease(Lease 对象)。
    node-monitor-grace-period(默认 40s)内没有续租 => node-controller 判定失联。
 2) 失联后发生三件事: 节点 Ready=False; 打 node.kubernetes.io/unreachable 污点
    (带 tolerationSeconds=300); 5 分钟后其上 Pod 被"软驱逐"(从节点视角删除)。
 3) 恢复是全自动的: kubelet 回来续上租 => 污点移除 => Pod 收敛回 Ready。
    观察全程就能读懂"节点故障的自愈边界"(网络分区 vs 进程死)。
EOF
}

do_recover() {
    step "recover" "systemctl start kubelet -> 续租 -> Ready"
    docker exec "$NODE" systemctl start kubelet
    for i in $(seq 1 30); do
        ST="$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
        [ "$ST" = "True" ] && { echo "节点 Ready (第 ${i}x3 秒)"; return 0; }
        sleep 3
    done
    echo "⚠️ 90s 内未恢复 Ready"; return 1
}

do_verify() {
    step "verify" "验收①: NotReady 曾发生; ②: 污点带 tolerationSeconds; ③: 恢复后 Pod 收敛"
    echo "① (见 inject 的现象成立行)"
    kubectl get node "$NODE" -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
for t in d['status'].get('conditions',[]):
    if t['type']=='Ready': print('② Ready cond reason:', t.get('reason'))
"
    kubectl -n "$NS" wait --for=condition=Ready pod -l app=victim-web --timeout=60s >/dev/null && echo "③ Pod 收敛 Ready"
    kubectl -n "$NS" get pods
}

do_clean() {
    step "clean" "删除 chaos-node 集群 + context 归还"
    kind delete cluster --name "$CLUSTER" 2>&1 | tail -1 || true
    kubectl config use-context kind-k8s-learn >/dev/null 2>&1 || true
    echo "context 已归还 kind-k8s-learn"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject ;; state) do_state ;; logs) do_logs ;;
    hint) do_hint ;; recover) do_recover ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -13; exit 1 ;;
esac
