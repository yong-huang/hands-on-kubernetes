#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_up() {
    step "build" "time-slicing 插件(REPLICAS=2, 4 物理×2 逻辑=8)"
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    docker build -q -t fakegpu-plugin:h08 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h08 dp-envprint:lab >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h08|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h08|; s|name: fakegpu-plugin|name: fakegpu-plugin-h08|; s|app: fakegpu-plugin|app: fakegpu-plugin-h08|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h08 --timeout=60s

    step "quota" "ResourceQuota(团队卡配额 4)"
    kubectl --context kind-$CLUSTER -n default apply -f - <<'EOF' >/dev/null
apiVersion: v1
kind: ResourceQuota
metadata: {name: fakegpu-quota}
spec:
  hard: {requests.example.com/fakegpu: "4"}
EOF

    step "train" "训练 Pod ×2(单卡各 1)"
    for i in 0 1; do
        kubectl --context kind-$CLUSTER apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: train-$i}
spec:
  restartPolicy: Never
  containers:
  - name: envprint
    image: dp-envprint:lab
    resources: {limits: {example.com/fakegpu: 1}}
EOF
    done
    for i in 0 1; do
        kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/train-$i --timeout=60s >/dev/null
    done
    note "2 训练 Pod 全部 Succeeded"
}

case "${1:-up}" in
    up) do_up ;;
    *) echo "用法: up.sh [up]" >&2; exit 1 ;;
esac
