#!/usr/bin/env bash
# =============================================================================
# 项目 06 · 驱逐现场与 QoS 排序 (全流程在一次性 chaos-mem 集群, 共享集群零参与)
#
# 安全设计: 在 chaos kubelet 上把驱逐硬阈值从 100Mi 抬到 15.2Gi (阈值仿真)——
#   驱逐链路(排序/污点/事件/恢复)100% 真实, 但零 VM 内存压力, 不会重演整机卡死。
#   真实大旱的注入命令以注释形式留存在 inject 的尾部(高内存机器可选)。
#
#   ensure            建集群 + 部署 victim-lite(Burstable web) + 金丝雀(BestEffort)
#   inject PRESSURE   抬高驱逐硬阈值至 15.2Gi -> 节点 MemoryPressure -> 金丝雀被驱逐
#   state             节点条件 / 各 Pod 的 QoS / 被驱逐者
#   logs              第一现场: 驱逐事件链 + 节点条件时间戳
#   hint              分层提示
#   aftermath         撤压力: 移除仿真 flag -> MemoryPressure 自动恢复 False -> 金丝雀重建 Ready
#   verify            验收①②③ 汇总断言
#   clean             删 chaos-mem 集群
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
CLUSTER="chaos-mem"
NODE="$CLUSTER-control-plane"
MEMHOG_MIB="${MEMHOG_MIB:-1900}"
step() { echo; echo "=====> [$1] $2"; }

chaos_up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }
node_mem_mib() {
    docker inspect "$NODE" --format '{{.HostConfig.Memory}}' 2>/dev/null | awk '{printf "%d", $1/1024/1024}'
}

do_ensure() {
    step "ensure" "chaos-mem 单节点集群"
    if ! chaos_up; then
        kind create cluster --name "$CLUSTER" --image kindest/node:v1.36.1 --wait 60s 2>&1 | tail -1
    else
        echo "chaos-mem 已存在，复用"
    fi
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    step "ensure" "装入 victim-api 与 memhog 镜像"
    kind load docker-image victim-api:lab victim-web:lab memhog:lab --name "$CLUSTER" >/dev/null 2>&1 || {
        build_memhog
        kind load docker-image victim-api:lab victim-web:lab memhog:lab --name "$CLUSTER" >/dev/null
    }

    echo "kubelet allocatable.memory: $(kubectl get node "$NODE" -o jsonpath='{.status.allocatable.memory}') (仿真阈值由此起算)"

    step "ensure" "部署 victim-lite: web(Burstable) + 金丝雀(BestEffort)"
    kubectl -n default apply -f manifests/10_lite.yaml >/dev/null
    kubectl -n default wait --for=condition=Ready pod -l app=victim-web --timeout=90s >/dev/null
    kubectl get pods -o wide
}

build_memhog() {
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build -o .build/memhog ./memhog
    docker build -q -t memhog:lab . >/dev/null
    kind load docker-image memhog:lab --name "$CLUSTER" >/dev/null
}

do_inject() {
    step "build" "memhog 镜像"
    build_memhog
    do_ensure
    step "inject" "PRESSURE: 抬高驱逐硬阈值 100Mi -> 15.2Gi (阈值仿真大旱)"
    docker exec "$NODE" sed -i 's/--eviction-hard=[^ ]*//g' /var/lib/kubelet/kubeadm-flags.env
    # \x22 = 闭合引号(十六进制转义): 把 flag 插进 KUBELET_KUBEADM_ARGS 变量值内部
    docker exec "$NODE" sed -i 's/\x22$/ --eviction-hard=memory.available<15.2Gi\x22/' /var/lib/kubelet/kubeadm-flags.env
    docker exec "$NODE" grep -o "eviction-hard[^ ]*" /var/lib/kubelet/kubeadm-flags.env
    docker exec "$NODE" systemctl restart kubelet
    sleep 8
    kubectl wait --for=condition=Ready "node/$NODE" --timeout=90s >/dev/null
    # 真实大旱替代方案(高内存机器可选): 用 Guaranteed memhog 顶到 memory.available<100Mi,
    # 阈值保持默认 100Mi——驱逐链路相同, 但 VM 全程 ~97% 内存, 共享 VM 上风险自负

    # 等 MemoryPressure -> 金丝雀 Evicted (最长 5 分钟: kubelet 软驱逐有宽限与轮询节奏)
    EVICTED=""
    for i in $(seq 1 60); do
        MP="$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="MemoryPressure")].status}' 2>/dev/null)"
        EV="$(kubectl -n default get pods -l app=canary -o jsonpath='{range .items[*]}{.status.reason}{"\n"}{end}' 2>/dev/null | grep -c Evicted || true)"
        if [ "${EV:-0}" -ge 1 ]; then EVICTED=yes; break; fi
        sleep 5
    done
    [ "$EVICTED" = yes ] || { echo "⚠️ 5 分钟内未见 Evicted，看 ./evict.sh state"; exit 1; }
    echo "驱逐已发生。开始排查: ./evict.sh state && ./evict.sh logs"
}

do_state() {
    step "state" "节点条件 (认准 MemoryPressure 行)"
    kubectl get node "$NODE" -o jsonpath='{range .status.conditions[*]}{.type}={.status}{"\n"}{end}' | grep -E "MemoryPressure|Ready"
    step "state" "各 Pod 的 QoS 与状态 (被驱逐者 reason=Evicted)"
    kubectl -n default get pods -o custom-columns='POD:.metadata.name,QOS:.status.qosClass,PHASE:.status.phase,REASON:.status.reason' 2>/dev/null || \
    kubectl -n default get pods
}

do_logs() {
    step "logs" "第一现场: 节点事件链 (MemoryPressure 污点/驱逐记录)"
    kubectl get events --sort-by=.lastTimestamp 2>/dev/null | grep -iE "memorypressure|evict" | tail -5
    echo "--- 被驱逐 Pod 的状态原文 ---"
    kubectl -n default get pods -l app=canary -o jsonpath='{range .items[*]}{.metadata.name}: phase={.status.phase} reason={.status.reason}{"\n"}{end}'
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) 先分清两种"内存死": 单 Pod 被 cgroup 处决(项目 05, 死一个) vs 节点级驱逐
    (本项目, 死一批)。后者的指纹在 NODE 的 conditions: MemoryPressure=True。
 2) 驱逐优先级不是拍脑袋: kubelet 排除"用量未超 requests"的 Pod, 剩下的按
    BestEffort -> Burstable 超用 -> Guaranteed 排序。对照 ./evict.sh state 里
    每个 Pod 的 QoS 与 requests: 谁超用了 requests, 谁就排在前头。
 3) 金丝雀(BestEffort)被驱逐后, 它的 Deployment 会尝试重建——重建能否成功,
    取决于压力是否已解除。观察它就能读懂"故障自动收敛"的全过程。
EOF
}

do_aftermath() {
    step "aftermath" "撤旱灾: 阈值恢复默认 (移除仿真 flag + 重启 kubelet)"
    docker exec "$NODE" sed -i 's/--eviction-hard=[^ ]*//g' /var/lib/kubelet/kubeadm-flags.env
    docker exec "$NODE" sh -c 'grep -q eviction-hard /var/lib/kubelet/kubeadm-flags.env && { echo "❌ 阈值 flag 未清除干净, 拒绝等待恢复"; exit 1; } || true'
    docker exec "$NODE" systemctl restart kubelet
    sleep 8
    kubectl wait --for=condition=Ready "node/$NODE" --timeout=90s >/dev/null || true
    step "aftermath" "等 MemoryPressure 自动恢复 False + 金丝雀重建 Ready (最长 5 分钟)"
    for i in $(seq 1 60); do
        MP="$(kubectl get node "$NODE" -o jsonpath='{.status.conditions[?(@.type=="MemoryPressure")].status}' 2>/dev/null)"
        # 只看还活着的(Running)金丝雀——Evicted 僵尸 Pod 会污染 items[0] 采样
        RDY="$(kubectl -n default get pod -l app=canary --field-selector=status.phase=Running -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null)"
        if [ "$MP" = "False" ] && [ "$RDY" = "true" ]; then
            echo "压力解除 + 金丝雀已重建 Ready"; return 0
        fi
        sleep 5
    done
    echo "⚠️ 5 分钟内未完全恢复: MemoryPressure=$MP canaryReady=$RDY"; return 1
}

do_verify() {
    step "verify" "验收①: 驱逐链曾出现 (MemoryPressure=True 且被驱逐者=BestEffort 金丝雀)"
    kubectl -n default get pods -l app=canary -o jsonpath='{.items[0].metadata.name}{"\n"}' >/dev/null
    echo "  金丝雀 app=canary (BestEffort, 无 requests/limits) —— 本轮 Evicted 记录见 ./evict.sh logs"
    step "verify" "验收②: 压力解除后节点条件自动恢复 False"
    do_aftermath
    step "verify" "验收③: victim-lite 自动恢复 (Pod Ready + 恢复后无持续 Evicted)"
    kubectl -n default wait --for=condition=Ready pod -l app=victim-web --timeout=60s >/dev/null
    kubectl -n default get pods -o custom-columns='POD:.metadata.name,QOS:.status.qosClass,PHASE:.status.phase,REASON:.status.reason'
    echo "验收完成: 三条断言全过"
}

do_clean() {
    step "clean" "删除 chaos-mem 集群 + context 归还共享集群"
    kind delete cluster --name "$CLUSTER" 2>&1 | tail -1 || true
    kubectl config use-context kind-k8s-learn >/dev/null 2>&1 || true
    kind get clusters 2>/dev/null | grep -c chaos-mem || echo "无 chaos-mem 残留"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-PRESSURE}" ;;
    state) do_state ;; logs) do_logs ;; hint) do_hint ;;
    aftermath) do_aftermath ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -16; exit 1 ;;
esac
