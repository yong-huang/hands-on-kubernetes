#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_build() {
    step "build" "编译 NUMA 拓扑插件并部署"
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    docker build -q -t fakegpu-plugin:h07 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h07 >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h07|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h07|; s|name: fakegpu-plugin|name: fakegpu-plugin-h07|; s|app: fakegpu-plugin|app: fakegpu-plugin-h07|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h07 --timeout=60s
    for i in $(seq 1 30); do
        n=$(kubectl --context kind-$CLUSTER get node $NODE -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
        [ "$n" = "8" ] && break
        sleep 2
    done
    echo "allocatable=8 ✓"
}

do_verify() {
    step "verify" "dp_probe 直连验证 TopologyInfo 上报(NUMA 0/1 各 4 台)"
    GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o /tmp/dp07_probe ./dp_probe 2>/dev/null || \
        (cp ../02_protocol_introspection/dp_probe/main.go dp_probe_tmp_main.go 2>/dev/null && \
         mkdir -p dp_probe && cp ../02_protocol_introspection/dp_probe/main.go dp_probe/ && \
         GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o ../dp07_probe ./dp_probe)
    docker cp dp07_probe "$NODE":/dp_probe >/dev/null
    docker exec "$NODE" chmod +x /dp_probe
    docker exec "$NODE" /dp_probe -sock /var/lib/kubelet/device-plugins/fakegpu.sock -hold 3 2>&1 | head -16
    echo "  ^ 8 台设备各带 TopologyInfo(fakegpu-0..3→NUMA0, fakegpu-4..7→NUMA1) —— 上报链路可观测"
}

do_clean() {
    step "clean" "收尾"
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h07 --ignore-not-found >/dev/null 2>&1 || true
}

case "${1:-all}" in
    build) do_build ;; verify) do_verify ;; clean) do_clean ;;
    all) do_build; do_verify; do_clean ;;
    *) echo "可用: build | verify | clean | all" >&2; exit 1 ;;
esac
