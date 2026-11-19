#!/usr/bin/env bash
# =============================================================================
# 项目 04 · Pending 三重奏 —— FailedScheduling 三种消息指纹
#   inject RES|TAINT|AFFINITY  注入（注入前强制 baseline 全绿门禁）
#   state / logs               现象与第一现场（FailedScheduling 事件原文）
#   hint                       分层提示
#   verify                     修复验收: rollout 完成 + baseline 十项全绿
#   clean                      撤污点/撤亲和/回写 manifest 真值
#
# 三型（生产中的三种"Pod 调度不出去"）:
#   RES      requests.cpu 抬到 50 核   -> Insufficient cpu（要的比集群有的多）
#   TAINT    全节点打 lab.pending 污点 -> untolerated taint（节点不收留）
#   AFFINITY nodeAffinity 指向幽灵节点 -> didn't match node affinity（自己挑错了地方）
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
DEP="deploy/victim-api"
TAINT_KEY="lab.pending"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! ../01_victim_target/baseline.sh >/tmp/bl04.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl04.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

wait_pending() {
    # 等出现非 Running 的 api Pod 且带 FailedScheduling 事件
    for i in $(seq 1 30); do
        ST="$(kubectl -n "$NS" get pods -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.phase}' 2>/dev/null)"
        EV="$(kubectl -n "$NS" get events --field-selector reason=FailedScheduling 2>/dev/null | grep -c victim-api || true)"
        if [ "$ST" = "Pending" ] && [ "${EV:-0}" -ge 1 ]; then
            echo "现象成立: 新副本 Pending + FailedScheduling 事件"; return 0
        fi
        sleep 3
    done
    echo "⚠️ 90s 内 Pending+事件未成立，看 ./pending.sh state"; return 1
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject RES|TAINT|AFFINITY}"
    step "inject" "$t 注入中"
    case "$t" in
        RES) # requests 抬到 50 核: 集群总量只有 ~18 核，调度器数学上无解
            # requests 与 limits 同抬(准入校验要求 requests<=limits); 50 核远超全集群 allocatable
            kubectl -n "$NS" patch "$DEP" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/resources/requests/cpu","value":"50"},{"op":"replace","path":"/spec/template/spec/containers/0/resources/limits/cpu","value":"50"}]' >/dev/null ;;
        TAINT) # 全节点打污点（NoSchedule: 只挡新 Pod，不影响已运行负载）
            for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
                kubectl taint nodes "$n" "$TAINT_KEY=yes:NoSchedule" --overwrite >/dev/null
            done
            # 污点(NoSchedule)不赶存量 Pod——删掉触发重建才暴露（真实运维同理）
            kubectl -n "$NS" delete pod -l app=victim-api --force --grace-period=0 >/dev/null 2>&1 || true ;;
        AFFINITY) # nodeAffinity 指向不存在的节点名
            kubectl -n "$NS" patch "$DEP" --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/affinity","value":{"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchFields":[{"key":"metadata.name","operator":"In","values":["ghost-node"]}]}]}}}}]' >/dev/null ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    echo "已注入。等新副本 Pending + FailedScheduling..."
    wait_pending
    echo "开始排查: ./pending.sh state && ./pending.sh logs，卡住用 ./pending.sh hint"
}

do_state() {
    step "state" "victim-api 副本列表（新旧并存: 旧的还在服务，新的卡 Pending）"
    kubectl -n "$NS" get pods -l app=victim-api 2>/dev/null || true
}

do_logs() {
    step "logs" "第一现场: 调度器的拒绝原文（FailedScheduling 事件，一句话就是病因）"
    kubectl -n "$NS" describe pod -l app=victim-api 2>/dev/null \
      | grep -E "FailedScheduling|Unavailable" | tail -4
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) Pending 且有 FailedScheduling 事件 = 调度器拒绝了它，并且**拒绝理由写在事件里**——
    这是所有调度类故障最仁慈的地方，原文即病因。
 2) 读原文三要素: "0/3 nodes are available" 之后的分号列表，每条是一个节点被拒的原因。
    - Insufficient cpu/memory -> 节点资源不够: 对照 requests 的数值和节点 allocatable
    - untolerated taint {key=value} -> 节点有污点而 Pod 没带对应 toleration
    - didn't match node affinity/selector -> Pod 自己挑的节点条件全不满足
 3) 三种病的责任方不同: 资源不够是"要太多"，污点是"节点嫌你"，亲和是"你挑错地方"。
    修复方向 = 消除那一条不成立的假设，改完 ./pending.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: rollout 完成（新副本跑起来，旧副本退场）"
    kubectl -n "$NS" rollout status "$DEP" --timeout=120s
    step "verify" "治愈判据: baseline 十项全绿"
    ../01_victim_target/baseline.sh
}

do_clean() {
    step "clean" "撤污点 + 撤亲和 + 回写 manifest 真值"
    for n in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
        kubectl taint nodes "$n" "$TAINT_KEY-" >/dev/null 2>&1 || true
    done
    # 显式移除注入字段: patch 加的字段不在 manifest 的 last-applied 里, apply 管不到它们
    kubectl -n "$NS" patch "$DEP" --type=json \
      -p='[{"op":"remove","path":"/spec/template/spec/affinity"},{"op":"replace","path":"/spec/template/spec/containers/0/resources/requests/cpu","value":"50m"},{"op":"replace","path":"/spec/template/spec/containers/0/resources/limits/cpu","value":"200m"}]' >/dev/null 2>&1 || true
    kubectl -n "$NS" apply -f ../01_victim_target/manifests/20_api.yaml >/dev/null
    # 清掉可能滞留的 Pending 僵尸 Pod（旧 RS 缩容会等新副本 Ready 才删它）
    kubectl -n "$NS" delete pods -l app=victim-api --field-selector=status.phase=Pending --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n "$NS" rollout status "$DEP" --timeout=180s
    ../01_victim_target/baseline.sh
}

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; logs) do_logs ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -13; exit 1 ;;
esac
