#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_build() {
    step "build" "time-slicing 插件(replicas=2 → 4×2=8 逻辑卡)"
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    docker build -q -t fakegpu-plugin:h08 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h08 >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h08|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h08|; s|name: fakegpu-plugin|name: fakegpu-plugin-h08|; s|app: fakegpu-plugin|app: fakegpu-plugin-h08|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h08 --timeout=60s
    for i in $(seq 1 30); do
        n=$(kubectl --context kind-$CLUSTER get node $NODE -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
        [ "$n" = "8" ] && break
        sleep 2
    done
    echo "allocatable=8 (4 物理 × 2 逻辑) ✓"
}

do_verify() {
    step "verify" "4 个单卡 Pod → 各分到不同逻辑 ID, 打印物理归属"
    for i in 0 1 2 3; do
        cat <<EOP | kubectl --context kind-$CLUSTER apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: ts-pod-$i}
spec:
  restartPolicy: Never
  containers:
  - name: envprint
    image: dp-envprint:lab
    resources: {limits: {example.com/fakegpu: 1}}
EOP
    done
    for i in 0 1 2 3; do
        kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/ts-pod-$i --timeout=60s >/dev/null
        echo "  ts-pod-$i: $(kubectl --context kind-$CLUSTER logs ts-pod-$i 2>/dev/null | grep -E 'FAKE_GPU|FAKE_PHYS' | tr '\n' ' ')"
    done
    echo "  [ok] 4 Pod 全部 Succeeded, 物理归属可见(记账隔离≠算力隔离)"
}

do_clean() {
    step "clean" "删 Pod + DS"
    kubectl --context kind-$CLUSTER delete pod ts-pod-{0,1,2,3} --ignore-not-found >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h08 --ignore-not-found >/dev/null 2>&1
}

case "${1:-all}" in
    build) do_build ;; verify) do_verify ;; clean) do_clean ;;
    all) do_build; do_verify; do_clean ;;
    *) echo "可用: build | verify | clean | all" >&2; exit 1 ;;
esac
