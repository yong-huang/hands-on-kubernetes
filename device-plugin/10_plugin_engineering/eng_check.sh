#!/usr/bin/env bash
# 10 · 插件工程化 —— SIGTERM 优雅退出 + kubelet.sock watch 自愈 + 混沌脚本
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_build() {
    step "build" "工程化插件(优雅退出+kubelet.sock watch+健康探针)"
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 go build -o .build/deviceplugin .
    docker build -q -t fakegpu-plugin:h10 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h10 >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h10|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h10|; s|name: fakegpu-plugin|name: fakegpu-plugin-h10|; s|app: fakegpu-plugin|app: fakegpu-plugin-h10|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h10 --timeout=60s
}

do_chaos() {
    step "chaos" "混沌测试: 随机杀插件/kubelet 各 3 轮 → allocatable 恒 8"
    for round in 1 2 3; do
        # 杀插件 pod
        kubectl --context kind-$CLUSTER -n $NS delete pod -l app=fakegpu-plugin-h10 --wait=false >/dev/null 2>&1
        sleep 5
        # 杀 kubelet(kind 节点 systemd 重启)
        docker exec "$NODE" systemctl kill kubelet 2>/dev/null || true
        sleep 8
        n=$(kubectl --context kind-$CLUSTER get node "$NODE" -o json 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
alloc = d['status']['allocatable'].get('example.com/fakegpu', '0')
ready = any(c['type']=='Ready' and c['status']=='True' for c in d['status']['conditions'])
print(f'{alloc} ready={ready}')")
        echo "    round $round: allocatable/ready = $n"
    done
    # 最终断言: 等 node Ready + allocatable=8
    local i=0 n=0
    while [ $i -le 60 ]; do
        n=$(kubectl --context kind-$CLUSTER get node "$NODE" -o json 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
alloc = d['status']['allocatable'].get('example.com/fakegpu', '0')
ready = any(c['type']=='Ready' and c['status']=='True' for c in d['status']['conditions'])
print('1' if alloc=='8' and ready else '0')" 2>/dev/null || echo 0)
        [ "$n" = "1" ] && break
        i=$((i+5)); sleep 5
    done
    [ "$n" = "1" ] && echo "    [ok] 混沌 3 轮后 allocatable=8 + node Ready(自愈闭环)" \
        || { echo "    [FAIL] 自愈未完成" >&2; return 1; }
}

do_clean() {
    step "clean" "收尾"
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h10 --ignore-not-found >/dev/null 2>&1
}

case "${1:-all}" in
    build) do_build ;; chaos) do_chaos ;; clean) do_clean ;;
    all) do_build; do_chaos; do_clean ;;
    *) echo "可用: build | chaos | clean | all" >&2; exit 1 ;;
esac
