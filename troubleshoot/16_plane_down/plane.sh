#!/usr/bin/env bash
# =============================================================================
# 项目 16 · 控制面单组件停摆 —— "集群看起来活着"的静默失效
# 全流程在一次性 chaos-plane kind 集群(单节点), 共享集群零参与。
#
#   ensure      建集群 + 部署 victim-lite
#   inject SCHED|CMGR   mv 走静态 Pod manifest -> 组件停摆
#   state       各组件缺席指纹对照(scheduler/ controller-manager)
#   hint        分层提示
#   recover     mv 回 manifest + 等静态 Pod 重建 + 验收
#   clean       删集群 + context 归还
#
# 缺席指纹:
#   SCHED  新 Pod Pending 且【无任何 FailedScheduling 事件】(scheduler 没跑, 没人拒绝它)
#   CMGR   删 Pod 不重建 / node NotReady 不被标记(controller-manager 全家罢工)
# 对照: 与 04 的"有事件 Pending"、15 的 NotReady 判定形成三方对照。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
CLUSTER="chaos-plane"
NODE="$CLUSTER-control-plane"
MF="/etc/kubernetes/manifests"
step() { echo; echo "=====> [$1] $2"; }

up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

do_ensure() {
    step "ensure" "chaos-plane 集群 + victim-lite"
    if ! up; then
        kind create cluster --name "$CLUSTER" --image kindest/node:v1.36.1 --wait 60s 2>&1 | tail -1
    fi
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    kind load docker-image victim-web:lab --name "$CLUSTER" >/dev/null 2>&1 || true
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
      containers:
      - name: web
        image: victim-web:lab
        imagePullPolicy: IfNotPresent
        ports: [{containerPort: 8080}]
        readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 5}
EOF
    kubectl wait --for=condition=Ready pod -l app=victim-web --timeout=90s >/dev/null
    echo "基线就绪。当前静态 Pod 清单:"
    docker exec "$NODE" ls "$MF" | tr '\n' ' '; echo
}

do_inject() {
    local t="${1:?用法: inject SCHED|CMGR}"
    step "inject" "$t: mv 走对应静态 Pod manifest"
    case "$t" in
        SCHED) docker exec "$NODE" mv "$MF/kube-scheduler.yaml" /tmp/kube-scheduler.yaml.bak ;;
        CMGR)  docker exec "$NODE" mv "$MF/kube-controller-manager.yaml" /tmp/kube-controller-manager.yaml.bak ;;
        *) echo "未知类型"; exit 1 ;;
    esac
    echo "kubelet 的静态 Pod watch 会在数秒内停掉该组件。等现象成形(30s)..."
    sleep 30
}

do_state() {
    step "state" "缺席指纹对照"
    echo "--- 静态 Pod 现状 ---"
    kubectl -n kube-system get pods | grep -E "scheduler|controller-manager" || true
    echo "--- 指纹实验 A: 新 Pod 能不能调度(scheduler 缺席 => Pending 且零事件) ---"
    kubectl -n default run probe-sched --image=victim-web:lab --restart=Never \
      --overrides='{"spec":{"containers":[{"name":"p","image":"victim-web:lab","readinessProbe":{"httpGet":{"path":"/","port":8080}}}]}}' >/dev/null 2>&1
    sleep 10
    kubectl -n default get pod probe-sched 2>/dev/null | head -1
    EV="$(kubectl -n default describe pod probe-sched 2>/dev/null | grep -c FailedScheduling || true)"
    echo "  FailedScheduling 事件数: ${EV:-0}  (0 = scheduler 缺席指纹)"
    echo "--- 指纹实验 B: 删 Pod 会不会重建(controller-manager 缺席 => 不重建) ---"
    NAME="$(kubectl -n default get pod -l app=victim-web -o jsonpath='{.items[0].metadata.name}')"
    kubectl -n default delete pod "$NAME" --force --grace-period=0 >/dev/null 2>&1
    sleep 15
    kubectl -n default get pods -l app=victim-web
    N="$(kubectl -n default get pods -l app=victim-web --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    echo "  剩余 web Pod 数: ${N:-0}  (0 = controller-manager 缺席指纹)"
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) "集群看起来活着"的判定: kubectl 能用(apiserver 在) != 组件都在。
    静态 Pod 是控制面组件的宿主: kubelet 直接 watch /etc/kubernetes/manifests 目录,
    mv 走 yaml = 组件消失(修回来 = 组件回来, 全自动)。
 2) 每个组件的"缺席指纹"来自它负责的领域:
    - scheduler 缺席: 新 Pod 无人调度 => Pending 且没有任何调度事件(没人拒绝它)
    - controller-manager 缺席: ReplicaSet 不补副本 / node 生命周期停止(NotReady 不被标记)
 3) 修复 = mv 回 manifest。kubelet 秒级重建静态 Pod——这也是"控制面自愈"的演示。
EOF
}

do_recover() {
    step "recover" "mv 回 manifest + 等静态 Pod 重建"
    docker exec "$NODE" sh -c 'for f in /tmp/*.bak; do mv "$f" "'$MF'/$(basename "$f" .bak)"; done' 2>/dev/null || \
    docker exec "$NODE" sh -c '[ -f /tmp/kube-scheduler.yaml.bak ] && mv /tmp/kube-scheduler.yaml.bak "'$MF'/kube-scheduler.yaml"; [ -f /tmp/kube-controller-manager.yaml.bak ] && mv /tmp/kube-controller-manager.yaml.bak "'$MF'/kube-controller-manager.yaml"; true'
    sleep 15
    kubectl -n kube-system get pods | grep -E "scheduler|controller-manager"
    kubectl -n default delete pod probe-sched --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n default apply -f ../01_victim_target/manifests/30_web.yaml >/dev/null 2>&1 || true
    kubectl -n default wait --for=condition=Ready pod -l app=victim-web --timeout=90s >/dev/null && echo "victim-lite 已收敛"
}

do_verify() {
    step "verify" "验收: 两缺席指纹曾复现 + 恢复后全部收敛"
    kubectl -n kube-system get pods | grep -E "scheduler|controller-manager" | grep Running
    kubectl -n default get pods -l app=victim-web | grep Running
    echo "验收通过"
}

do_clean() {
    step "clean" "删除 chaos-plane 集群 + context 归还"
    kind delete cluster --name "$CLUSTER" 2>&1 | tail -1 || true
    kubectl config use-context kind-k8s-learn >/dev/null 2>&1 || true
    echo "context 已归还 kind-k8s-learn"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; state) do_state ;;
    hint) do_hint ;; recover) do_recover ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -12; exit 1 ;;
esac
