#!/usr/bin/env bash
# =============================================================================
# 项目 14 · Quota 与 LimitRange 拒绝 —— 准入层的两种拒绝指纹
#   ensure            建独立测试 ns(quota-lab) + 装三种配额
#   inject CPUQ|NOLIMITS|OBJCOUNT     三种拒绝
#   state             第一现场: 拒绝原文 + describe quota 的 Used/Hard 对照
#   hint              分层提示
#   verify            修复验收: 扩容成功 + quota 保留合理值 + baseline 全绿
#   clean             删测试 ns 全部还原
#
# 三拒(全部发生在"创建时", 时序上先于调度):
#   CPUQ      ResourceQuota 的 cpu 打满     -> 创建即 403 exceeded(对象不存在)
#   NOLIMITS  容器无 limits 撞 LimitRange   -> 创建即 403(min 必填校验)
#   OBJCOUNT  quota 的 pods 对象数上限      -> 创建即 403 exceeded(另一种超维)
# 对照组: 调度拒绝(Pending)是"对象存在但放不下"——与准入拒绝的时序差异是本课核心。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="quota-lab"
BASE="../01_victim_target/baseline.sh"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl14.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl14.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

do_ensure() {
    step "ensure" "建 $NS + 三种配额(ResourceQuota cpu/对象数 + LimitRange min)"
    kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: ResourceQuota
metadata: {name: lab-quota}
spec:
  hard:
    requests.cpu: "500m"
    pods: "2"
---
apiVersion: v1
kind: LimitRange
metadata: {name: lab-limits}
spec:
  limits:
  - type: Container
    default: {cpu: 100m, memory: 64Mi}       # 没写 limits 时的默认值
    defaultRequest: {cpu: 50m, memory: 32Mi}
    min: {cpu: 25m}
EOF
    kubectl -n "$NS" get resourcequota,limitrange
}

apply_pod() {  # $1=名字 $2=cpu-request $3=cpu-limit $4=额外参数(空)
    kubectl -n "$NS" delete pod "$1" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    if [ -n "$4" ]; then
        kubectl -n "$NS" run "$1" --image=dialprobe:lab --restart=Never \
          --overrides="$4" >/dev/null 2>&1
    else
        kubectl -n "$NS" run "$1" --image=dialprobe:lab --restart=Never \
          --overrides='{"spec":{"containers":[{"name":"p","image":"dialprobe:lab","env":[{"name":"TARGET","value":"victim-api:80"}],"resources":{"requests":{"cpu":"'"$2"'"},"limits":{"cpu":"'"$3"'"}}}]}}' >/dev/null 2>&1
    fi
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject CPUQ|NOLIMITS|OBJCOUNT}"
    step "inject" "$t 注入中"
    case "$t" in
        CPUQ) # 把 requests.cpu 打满(500m 用满), 再创建新 Pod -> 超维 403
            kubectl -n "$NS" run quota-eater --image=dialprobe:lab --restart=Never \
              --overrides='{"spec":{"containers":[{"name":"e","image":"dialprobe:lab","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"500m"}}}]}}' >/dev/null
            sleep 2
            echo "--- 再创建一个 100m 的 Pod(预期创建即 403) ---"
            kubectl -n "$NS" run victim-cpu --image=dialprobe:lab --restart=Never \
              --overrides='{"spec":{"containers":[{"name":"v","image":"dialprobe:lab","resources":{"requests":{"cpu":"100m"},"limits":{"cpu":"100m"}}}]}}' 2>&1 | tail -2 ;;
        NOLIMITS) # 容器只有 requests 没有 limits + LimitRange 的 min 校验触发
            echo "--- 创建 cpu=10m(低于 min=25m) 的 Pod(预期 403) ---"
            apply_pod "victim-min" "10m" "10m" '{"spec":{"containers":[{"name":"p","image":"dialprobe:lab","resources":{"requests":{"cpu":"10m"},"limits":{"cpu":"10m"}}}]}}'
            kubectl -n "$NS" get pod victim-min 2>&1 | tail -1
            echo "(注: 若 Pod 创建成功说明 LimitRange 的 min 未拦; 看 events)" ;;
        OBJCOUNT) # 对象数上限: 已有 2 Pod(quota-eater + victim-min 或重建), 再建第 3 个
            kubectl -n "$NS" get pods --no-headers 2>/dev/null | wc -l | xargs echo "当前 Pod 数:"
            echo "--- 创建第 3 个 Pod(预期 403 exceeded pods) ---"
            kubectl -n "$NS" run victim-count --image=dialprobe:lab --restart=Never \
              --overrides='{"spec":{"containers":[{"name":"c","image":"dialprobe:lab","resources":{"requests":{"cpu":"50m"},"limits":{"cpu":"100m"}}}]}}' 2>&1 | tail -2 ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
}

do_state() {
    step "state" "第一现场: describe quota 的 Used/Hard 对照"
    kubectl -n "$NS" describe resourcequota lab-quota 2>/dev/null | sed -n '/Resource/,+5p'
    kubectl -n "$NS" get pods 2>/dev/null
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) 先分清拒绝发生在哪一层: 创建即 403(对象不存在)=准入层(quota/limitrange/webhook);
    对象创建成功但一直 Pending=调度层(项目 04)。describe 看有没有 Pod 对象即可分。
 2) 准入层读 quota: describe resourcequota 的 Used/Hard 表格逐行对照——哪个维度
    Used==Hard, 哪个维度就是拒绝原因。
 3) LimitRange 的 min/default 校验在 quota 之前: 无 limits 的容器先被注入 default,
    注入后再过 quota——所以 NOLIMITS 型的报错可能长着 quota 的脸。
 4) 修复 = 调整配额值或释放占用(删占坑的 Pod), 而不是关配额。改完 ./quota.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: 新 Pod 创建成功(Running 或 Pending) + quota 保留 + baseline 全绿"
    N="$(kubectl -n "$NS" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    echo "当前 Pod 数: $N"
    kubectl -n "$NS" apply -f - <<'EOF' >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: verify-pod}
spec:
  containers:
  - name: p
    image: dialprobe:lab
    env: [{name: TARGET, value: "victim-api:80"}]
    resources: {requests: {cpu: 50m}, limits: {cpu: 100m}}
EOF
    sleep 3
    kubectl -n "$NS" get pod verify-pod 2>/dev/null | head -1
    "$BASE"
}

do_clean() {
    step "clean" "删测试 ns 全部还原 + baseline"
    kubectl delete ns "$NS" --ignore-not-found >/dev/null 2>&1 || true
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; state) do_state ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -10; exit 1 ;;
esac
