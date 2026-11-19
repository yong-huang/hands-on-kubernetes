#!/usr/bin/env bash
# =============================================================================
# 项目 05 · OOMKilled 与内存账
#   inject LEAK|LIMIT   注入（LEAK=泄漏撑爆正常limit; LIMIT=limit压到64Mi+温和泄漏）
#   state               RESTARTS / lastState(exitCode+reason) / kubectl top(如有)
#   logs                第一现场: Last State + 崩溃间隙的干净日志
#   hint                分层提示
#   verify              修复验收: 停压+回写manifest + rollout + 60s重启静止 + baseline
#   clean               同 verify 并确保 hammer 退场
# 注入均打在共享集群 victim-api 上（软故障, 可逆）。依赖 01 的 LEAK_MB_PER_REQ 接缝。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
DEP="deploy/victim-api"
BASE="../01_victim_target/baseline.sh"
step() { echo; echo "=====> [$1] $2"; }

CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE_ARCH="$(docker version --format '{{.Server.Arch}}')"

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl05.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl05.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

build_hammer() {
    mkdir -p .build
    GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o .build/hammer ./hammer
    docker build -q -t oom-hammer:lab . >/dev/null
    kind load docker-image oom-hammer:lab --name "$CLUSTER" >/dev/null
}

hammer_up() {  # $1 = 每请求泄漏 MiB（透传给 api 的接缝）
    kubectl -n victim delete pod oom-hammer --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim run oom-hammer --image=oom-hammer:lab --restart=Always >/dev/null
    kubectl -n victim set env deploy/victim-api "LEAK_MB_PER_REQ=$1" >/dev/null
    kubectl -n victim rollout status "$DEP" --timeout=60s >/dev/null
    echo "hammer 上线(1 req/s), 泄漏速率 ${1}MiB/请求"
}

wait_oom() {
    # 判 OOM 以 exit 137 为准: containerd 下 reason 可能报 OOMKilled 也可能报 Error
    for i in $(seq 1 40); do
        J="$(kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.containerStatuses[0].lastState.terminated}' 2>/dev/null)"
        echo "$J" | grep -q '"exitCode":137' && { echo "现象成立: exit 137 OOM ($J)"; return 0; }
        sleep 4
    done
    echo "⚠️ 160s 内未见 exit 137 OOM，看 ./oom.sh state"; return 1
}

do_inject() {
    health_or_die
    step "build" "hammer 镜像"
    build_hammer
    local t="${1:?用法: inject LEAK|LIMIT}"
    case "$t" in
        LEAK)  # 正常 limit(128Mi) + 大流量泄漏: 每请求 16Mi, 约 8 个请求触发
            step "inject" "LEAK 注入: 泄漏 16Mi/请求, limit 保持 128Mi"
            hammer_up 16 ;;
        LIMIT) # limit 压到 64Mi + 温和泄漏: 半分钟内必然触发
            step "inject" "LIMIT 注入: limit 压到 64Mi + 泄漏 4Mi/请求"
            hammer_up 4
            kubectl -n "$NS" patch "$DEP" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/resources/limits/memory","value":"64Mi"}]' >/dev/null
            kubectl -n "$NS" rollout status "$DEP" --timeout=60s >/dev/null ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    wait_oom
    echo "开始排查: ./oom.sh state && ./oom.sh logs，卡住用 ./oom.sh hint"
}

do_state() {
    step "state" "victim-api 现状（RESTARTS 增长 + lastState reason=OOMKilled 即现象）"
    kubectl -n "$NS" get pods -l app=victim-api
    kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.containerStatuses[0].lastState.terminated}{"\n"}' 2>/dev/null || true
    step "state" "实时内存（metrics-server 在装时可见; 不可见则跳过）"
    kubectl -n "$NS" top pod -l app=victim-api 2>/dev/null || echo "  (metrics API 不可用, 跳过 top)"
}

do_logs() {
    step "logs" "第一现场: Last State(OOMKilled/137) + 崩溃间隙日志(干净——正是与 CrashLoop 分诊的对照点)"
    kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.containerStatuses[0].lastState.terminated}{"\n"}' 2>/dev/null || true
    kubectl -n "$NS" logs -l app=victim-api --previous --tail=5 2>&1 | head -6 || true
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) 先分清这是不是 OOM: Last State 的 reason=OOMKilled + exit 137 (128+9 SIGKILL)
    —— 不是应用自己 exit, 也不是探针杀(那会是 Error/143 系)。
 2) 是"谁"把它杀的: cgroup memory limit 被真实用量顶穿, 内核 OOM killer 动手。
    所以问题变成"用量为什么涨": 有没有泄漏接缝开着(LEAK_MB_PER_REQ)? 有没有流量
    在喂数据(hammer)? limit 本身是不是被压低了?
 3) 修复三选一组合: 关泄漏 / 关流量 / 调回合理 limit——对应不同责任方
    (业务代码 bug / 压测行为 / 容量规划)。改完 ./oom.sh verify
EOF
}

do_verify() {
    step "verify" "停止注入: hammer 退场 + 泄漏接缝关闭 + limit 回写 manifest 真值"
    kubectl -n victim delete pod oom-hammer --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim set env "$DEP" LEAK_MB_PER_REQ- >/dev/null
    kubectl -n victim apply -f ../01_victim_target/manifests/20_api.yaml >/dev/null
    kubectl -n victim rollout status "$DEP" --timeout=120s
    step "verify" "重启静止 60s（泄漏周期 ~20-30s 一轮, 60s 静止即已修复; 完整观察可自行泡 30 分钟）"
    POD="$(kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    A="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    sleep 60
    B="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    [ "$A" = "$B" ] || { echo "❌ 60s 内重启数变化 (${A}→${B})，仍在 OOM 循环"; exit 1; }
    echo "重启静止 (pod $POD: ${A} = ${B})"
    step "verify" "治愈判据: baseline 十项全绿"
    "$BASE"
}

do_clean() { do_verify; }

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; logs) do_logs ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -12; exit 1 ;;
esac
