#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE="k8s-learn-worker"
NS="kube-system"

case "${1:-all}" in
build)
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/envprint ./envprint
    docker build -q -t fakegpu-plugin:h04 .
    docker build -q -f Dockerfile.envprint -t dp-envprint:h04 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h04 dp-envprint:h04 >/dev/null 2>&1
    echo "镜像预载完成"
    ;;
deploy)
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1 || true
    sleep 3
    kubectl --context kind-$CLUSTER apply -f manifests/ >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h04 --timeout=60s
    for i in $(seq 1 30); do
        n=$(kubectl --context kind-$CLUSTER get node $NODE -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
        [ "$n" = "8" ] && break
        sleep 2
    done
    echo "allocatable=$n"
    ;;
verify)
    # Pod 内观测: 申请 1 卡的 Pod, ls /dev 断言 fakedev 挂载
    kubectl --context kind-$CLUSTER apply -f manifests/20_pod_gpu.yaml >/dev/null
    kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/ask-one-gpu --timeout=60s
    echo "--- Pod /dev 内容 ---"
    kubectl --context kind-$CLUSTER logs ask-one-gpu | grep -E "fakegpu-[0-9]|null" | head -4
    echo "--- FAKE_GPU_IDS ---"
    kubectl --context kind-$CLUSTER logs ask-one-gpu | grep '^FAKE_GPU_IDS='
    ;;
clean)
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h04 --ignore-not-found >/dev/null 2>&1 || true
    kubectl --context kind-$CLUSTER delete pod ask-one-gpu --ignore-not-found >/dev/null 2>&1 || true
    docker exec $NODE rm -f /var/lib/kubelet/device-plugins/fakegpu-* 2>/dev/null || true
    ;;
esac
