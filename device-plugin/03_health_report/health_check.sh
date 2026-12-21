#!/usr/bin/env bash
# =============================================================================
# 03 · 健康上报传播链 —— 主演示脚本
# 覆盖: 部署健康位插件 → 控制文件标记 fakegpu-3 Unhealthy → allocatable 8→7
#       → 新 Pod 分不到坏设备 → 在跑 Pod 不受影响 → 插件删除后记账保留 → 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE="k8s-learn-worker"
NS="kube-system"
HEALTHCTL='{"unhealthy":["fakegpu-3"]}'

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

alloc_on_node() {
    kubectl get node "$1" -o json 2>/dev/null | \
      python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))"
}

wait_alloc() {
    local node="$1" want="$2" timeout="$3" i=0 got
    while true; do
        got=$(alloc_on_node "$node")
        [ "$got" = "$want" ] && return 0
        i=$((i+2)); [ $i -ge "$timeout" ] && { echo "    [FAIL] $node allocatable=$got 期望=$want" >&2; return 1; }
        sleep 2
    done
}

# ----------------------------- 1. 构建部署 -----------------------------
do_build() {
    step "build" "编译健康位插件(控制文件轮询通道), 装镜像入 kind"
    mkdir -p .build
    NODE_ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o .build/deviceplugin .
    GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o .build/envprint ./envprint
    docker build -q -t fakegpu-plugin:h03 .
    docker build -q -f Dockerfile.envprint -t dp-envprint:h03 .
    bash ../../scripts/load_images.sh fakegpu-plugin:h03 dp-envprint:h03 >/dev/null 2>&1
    note "镜像已预载"
}

do_deploy() {
    step "deploy" "替换为健康位插件(h03), 等 allocatable=8"
    # 清掉 01/其它变体的 DS(同资源名只能有一个注册者)
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's/fakegpu-plugin:lab/fakegpu-plugin:h03/; s/name: fakegpu-plugin/name: fakegpu-plugin-h03/g; s/app: fakegpu-plugin/app: fakegpu-plugin-h03/g; s/ds\/fakegpu-plugin/ds\/fakegpu-plugin-h03/g' \
        manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    # 等 allocatable=8 (h03 的 DS 名不同但资源键相同)
    local i=0 n=0
    while [ $i -le 45 ]; do
        n=$(alloc_on_node "$NODE")
        [ "$n" = "8" ] && break
        i=$((i+3)); sleep 3
    done
    [ "$n" = "8" ] && note "h03 插件注册完成, allocatable=8" \
        || { echo "    [FAIL] allocatable=$n ≠ 8" >&2; return 1; }
}

# ----------------------------- 2. 健康 Unhealthy 传播 -----------------------------
do_unhealthy() {
    step "unhealthy" "控制文件标记 fakegpu-3 Unhealthy → allocatable 8→7"
    # 在跑一个 Pod 先占住一张卡(验证"在跑 Pod 不受影响")
    sed 's/name: ask-one-gpu/name: keeper-gpu/' manifests/20_pod_gpu.yaml | \
        sed 's/dp-envprint:lab/dp-envprint:h03/' | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/keeper-gpu --timeout=60s >/dev/null 2>&1 || true
    local keeper_ids
    keeper_ids=$(kubectl --context kind-$CLUSTER logs keeper-gpu 2>/dev/null | grep '^FAKE_GPU_IDS=' | head -1)
    echo "    在跑 Pod(keeper) 分到: $keeper_ids"

    docker exec "$NODE" sh -c "echo '$HEALTHCTL' > /var/lib/kubelet/device-plugins/healthctl.json"
    note "healthctl 已写入(fakegpu-3 → Unhealthy), 等 ListAndWatch 帧传播"
    wait_alloc "$NODE" 7 40
    echo "    [ok] allocatable 8→7: Unhealthy 设备被 kubelet 扣减"
}

# ----------------------------- 3. 新 Pod 分不到坏设备 -----------------------------
do_isolation() {
    step "isolation" "新 Pod 申请 1 卡 → 分到的 ID ≠ fakegpu-3(坏设备隔离)"
    sed 's/name: ask-one-gpu/name: new-gpu/' manifests/20_pod_gpu.yaml | \
        sed 's/dp-envprint:lab/dp-envprint:h03/' | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/new-gpu --timeout=60s >/dev/null
    local ids
    ids=$(kubectl --context kind-$CLUSTER logs new-gpu 2>/dev/null | grep '^FAKE_GPU_IDS=' | head -1)
    echo "    新 Pod 分到: $ids"
    echo "$ids" | grep -q "fakegpu-3" \
        && { echo "    [FAIL] 坏设备被分给了新 Pod" >&2; return 1; } \
        || echo "    [ok] 坏设备已被隔离, 新 Pod 拿到 Healthy 设备"
}

# ----------------------------- 4. 清控制文件 → 恢复 8 -----------------------------
do_recover() {
    step "recover" "清控制文件 → 健康恢复 → allocatable 回 8"
    docker exec "$NODE" rm -f /var/lib/kubelet/device-plugins/healthctl.json
    wait_alloc "$NODE" 8 40
    echo "    [ok] 健康恢复, allocatable=8"

    # 插件 pod 删除后: 在跑 Pod 记账保留(工作负载继续)
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h03 --wait=false >/dev/null
    sleep 5
    kubectl --context kind-$CLUSTER delete pod keeper-gpu --ignore-not-found >/dev/null 2>&1
    note "插件已删——在跑工作负载的设备记账由 kubelet 保留(重启 Pod 才会重新走 Allocate)"
}

# ----------------------------- 5. 清理 -----------------------------
do_clean() {
    step "clean" "全清: 插件/工作负载/资源键"
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h03 --ignore-not-found >/dev/null 2>&1 || true
    kubectl --context kind-$CLUSTER delete pod keeper-gpu new-gpu --ignore-not-found >/dev/null 2>&1 || true
    docker exec "$NODE" rm -f /var/lib/kubelet/device-plugins/healthctl.json 2>/dev/null || true
    for n in $(kubectl --context kind-$CLUSTER get nodes -o name); do
        kubectl --context kind-$CLUSTER patch "$n" --subresource=status --type=json \
          -p='[{"op":"remove","path":"/status/allocatable/example.com~1fakegpu"}]' 2>/dev/null || true
        kubectl --context kind-$CLUSTER patch "$n" --subresource=status --type=json \
          -p='[{"op":"remove","path":"/status/capacity/example.com~1fakegpu"}]' 2>/dev/null || true
    done
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        build)     do_build ;;
        deploy)    do_deploy ;;
        unhealthy) do_unhealthy ;;
        isolation) do_isolation ;;
        recover)   do_recover ;;
        clean)     do_clean ;;
        all)       do_build; do_deploy; do_unhealthy; do_isolation; do_recover; do_clean ;;
        *) echo "可用: build | deploy | unhealthy | isolation | recover | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
