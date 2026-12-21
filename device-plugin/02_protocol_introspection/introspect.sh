#!/usr/bin/env bash
# =============================================================================
# 02 · 协议逆向观测 —— 主演示脚本
# 覆盖: 01 插件在场 → socket 目录勘察(双目录+checkpoint 实物) → dp_probe 直连
#       ListAndWatch 流(节点容器内视角) → kubelet 重启 checkpoint 恢复(零重注册)
#       → 插件 pod 删除 → 重注册路径回满 → 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE="k8s-learn-worker"
NS="kube-system"
DPDIR="/var/lib/kubelet/device-plugins"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

alloc_on_node() { # alloc_on_node <节点名> -> 该节点 fakegpu allocatable
    kubectl get node "$1" -o json 2>/dev/null | \
      python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))"
}

wait_alloc() { # wait_alloc <节点名> <期望值> <超时s>
    local node="$1" want="$2" timeout="$3" i=0 got
    while true; do
        got=$(alloc_on_node "$node")
        [ "$got" = "$want" ] && return 0
        i=$((i+2)); [ $i -ge "$timeout" ] && { echo "    [FAIL] $node allocatable=$got 期望=$want(${timeout}s)" >&2; return 1; }
        sleep 2
    done
}

# ----------------------------- 1. 前置: 01 插件在场 -----------------------------
do_up() {
    step "up" "前置: 01 的 fakegpu 插件部署在场(未部署则补装)"
    if [ "$(alloc_on_node "$NODE")" != "8" ]; then
        note "插件不在场 → 执行 01 的 install"
        bash ../01_minimal_fakegpu/fakegpu.sh install >/dev/null 2>&1
    fi
    wait_alloc "$NODE" 8 90
    note "全节点 fakegpu=8, 插件 socket 在场"
}

# ----------------------------- 2. socket 目录勘察 -----------------------------
do_sockets() {
    step "sockets" "socket 目录勘察: 设备插件 socket + 新式注册目录 + checkpoint 实物"
    echo "  ── $DPDIR/(节点侧):"
    docker exec "$NODE" ls -la "$DPDIR/" | tail -n +2
    local sock_ok
    sock_ok=$(docker exec "$NODE" sh -c "ls $DPDIR/fakegpu.sock 2>/dev/null | wc -l")
    echo "  ── /var/lib/kubelet/device_plugins/(checkpoint 目录):"
    docker exec "$NODE" sh -c "ls /var/lib/kubelet/device_plugins/ 2>/dev/null && head -c 150 /var/lib/kubelet/device_plugins/*fakegpu* 2>/dev/null; echo" | head -4
    [ "$sock_ok" -ge 1 ] \
        && echo "    [ok] 插件 socket 在 kubelet 目录在场(注册的产物)" \
        || { echo "    [FAIL] 插件 socket 缺失" >&2; return 1; }
}

# ----------------------------- 3. dp_probe 直连协议流 -----------------------------
do_probe() {
    step "probe" "dp_probe 直连插件 socket 读 ListAndWatch 流(节点容器内视角)"
    GOOS=linux GOARCH="$(docker version --format '{{.Server.Arch}}')" CGO_ENABLED=0 \
        go build -o dp_probe-bin ./dp_probe 2>/dev/null || \
        (cd dp_probe && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o ../dp_probe-bin .)
    docker cp dp_probe-bin "$NODE":/dp_probe >/dev/null
    docker exec "$NODE" chmod +x /dp_probe
    docker exec "$NODE" /dp_probe -sock "$DPDIR/fakegpu.sock" -hold 6
    echo "  ^ 直连插件的 unix socket 拿到 ListAndWatch 设备流 —— 协议观测的实物"
}

# ----------------------------- 4. kubelet 重启 → checkpoint 恢复 -----------------------------
do_krestart() {
    step "krestart" "kubelet 重启: checkpoint 恢复容量(插件 pod 不动, 零重注册)"
    local pod_before
    pod_before=$(kubectl -n $NS get pods -l app=fakegpu-plugin --field-selector spec.nodeName="$NODE" -o jsonpath='{.items[0].metadata.name}')
    echo "    插件 pod(重启前后不变): $pod_before"

    docker exec "$NODE" systemctl restart kubelet
    note "kubelet 已重启, 等 node Ready + 容量恢复"
    local i=0 ready=0
    while [ $i -le 60 ]; do
        ready=$(kubectl get node "$NODE" -o json | python3 -c "import json,sys; print(0 if any(c['type']=='Ready' and c['status']=='True' for c in json.load(sys.stdin)['status']['conditions']) else 1)")
        [ "$ready" = "0" ] && break
        i=$((i+3)); sleep 3
    done
    [ "$ready" = "0" ] || { echo "    [FAIL] kubelet 重启后 60s 未 Ready" >&2; return 1; }

    # 关键断言: 容量恢复到 8 且插件 pod 未被重启(检查 pod 启动时间)
    wait_alloc "$NODE" 8 60
    local pod_after
    pod_after=$(kubectl -n $NS get pods -l app=fakegpu-plugin --field-selector spec.nodeName="$NODE" -o jsonpath='{.items[0].metadata.name}')
    local start1 start2
    start1=$(kubectl -n $NS get pod "$pod_before" -o jsonpath='{.status.startTime}')
    start2=$(kubectl -n $NS get pod "$pod_after" -o jsonpath='{.status.startTime}')
    echo "    容量恢复: fakegpu=8 | 插件 pod startTime 前后: $start1 / $start2"
    [ "$pod_before" = "$pod_after" ] \
        && echo "    [ok] checkpoint 恢复生效 —— kubelet 重启零重注册" \
        || { echo "    [FAIL] 插件 pod 被重启了(应当不动)" >&2; return 1; }
}

# ----------------------------- 5. 重注册路径 -----------------------------
do_reregister() {
    step "reregister" "删除插件 pod(流断 → 容量归零) → DaemonSet 重建 → 重注册回满"
    kubectl -n $NS delete pods -l app=fakegpu-plugin --field-selector spec.nodeName="$NODE" --wait=false >/dev/null
    # 流断: 容量归 0
    local i=0 got=0
    while [ $i -le 40 ]; do
        got=$(alloc_on_node "$NODE")
        [ "$got" = "0" ] && break
        i=$((i+2)); sleep 2
    done
    echo "    插件 pod 删除后: fakegpu=$got (期望 0 —— ListAndWatch 流断=插件死亡)"
    [ "$got" = "0" ] || { echo "    [FAIL] 流断后容量未归零" >&2; return 1; }

    # DaemonSet 重建 pod → 重注册 → 回满
    wait_alloc "$NODE" 8 120
    echo "    [ok] 重注册路径回满: fakegpu=8"
}

# ----------------------------- 6. 清理 -----------------------------
do_clean() {
    step "clean" "收尾: 移除探针二进制(插件保留给后续实验复用)"
    docker exec "$NODE" rm -f /dp_probe 2>/dev/null || true
    rm -f dp_probe-bin
    note "清理完成(01 插件保留在场)"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)          do_up ;;
        sockets)     do_sockets ;;
        probe)       do_probe ;;
        krestart)    do_krestart ;;
        reregister)  do_reregister ;;
        clean)       do_clean ;;
        all)         do_up; do_sockets; do_probe; do_krestart; do_reregister; do_clean ;;
        *) echo "可用: up | sockets | probe | krestart | reregister | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
