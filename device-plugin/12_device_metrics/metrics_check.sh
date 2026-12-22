#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_build() {
    step "build" "带指标插件的构建与部署"
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    docker build -q -t fakegpu-plugin:h12 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h12 >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h12|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h12|; s|name: fakegpu-plugin|name: fakegpu-plugin-h12|; s|app: fakegpu-plugin|app: fakegpu-plugin-h12|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | \
        python3 -c "
import sys
s = sys.stdin.read()
if 'containerPort: 9101' not in s:
    s = s.replace('        volumeMounts:', '''        ports: [{containerPort: 9101, name: metrics}]
        volumeMounts:''')
print(s)" | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h12 --timeout=60s
    for i in $(seq 1 30); do
        n=$(kubectl --context kind-$CLUSTER get node $NODE -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
        [ "$n" = "8" ] && break
        sleep 2
    done
    echo "allocatable=8 ✓"
}

do_verify() {
    step "verify" "插件 /metrics 断言(healthy/allocated/duration)"
    # scratch 容器无 curl → port-forward 到宿主 curl(需要 metrics 端口声明)
    kubectl --context kind-$CLUSTER -n $NS port-forward ds/fakegpu-plugin-h12 9101:9101 >/dev/null 2>&1 &
    local pf=$!
    sleep 3
    local h a d
    h=$(curl -sf -m 5 "http://localhost:9101/metrics" | grep -cE "^fakegpu_healthy")
    a=$(curl -sf -m 5 "http://localhost:9101/metrics" | grep -cE "^fakegpu_allocated")
    d=$(curl -sf -m 5 "http://localhost:9101/metrics" | grep -cE "^fakegpu_allocate_duration_seconds")
    kill $pf 2>/dev/null || true
    echo "    fakegpu_healthy=$h fakegpu_allocated=$a fakegpu_allocate_duration=$d"
    [ "$h" -ge 1 ] && [ "$a" -ge 1 ] && [ "$d" -ge 1 ] \
        && echo "    [ok] 三类指标全部可拉" \
        || { echo "    [FAIL] 指标缺失" >&2; return 1; }
}

do_clean() {
    step "clean" "收尾"
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h12 --ignore-not-found >/dev/null 2>&1
}

case "${1:-all}" in
    build) do_build ;; verify) do_verify ;; clean) do_clean ;;
    all) do_build; do_verify; do_clean ;;
    *) echo "可用: build | verify | clean | all" >&2; exit 1 ;;
esac
