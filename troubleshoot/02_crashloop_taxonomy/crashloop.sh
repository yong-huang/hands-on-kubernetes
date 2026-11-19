#!/usr/bin/env bash
# =============================================================================
# 项目 02 · CrashLoopBackOff 四型分类
#   inject TYPE1|TYPE2|TYPE3|TYPE4   注入一种崩溃（注入前强制 baseline 全绿）
#   state                            看 RESTARTS 与最后一次容器退出码
#   logs                             第一现场: logs --previous + events 指纹
#   hint                             分层提示（不给答案）
#   verify                           修复验收: rollout + 20s 无重启 + baseline 全绿
#   clean                            清掉全部接缝恢复原状
# 四型速记（答案在 README 的指纹表，先用 hint 自己排）:
#   TYPE1 启动即 panic   接缝 PANIC_ON_START      previous 日志: panic 栈
#   TYPE2 定时退出       接缝 EXIT_AFTER_SEC      previous 日志: exiting 1 now
#   TYPE3 探针误配端口   liveness 指向 9999       previous 日志干净, events 有探针拒绝
#   TYPE4 依赖死锁       DB_ADDR 指向不存在的服务  previous 日志: waiting for db 刷屏
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
DEP="deploy/victim-api"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康（线约定 #3）"
    if ! ../01_victim_target/baseline.sh >/tmp/baseline_preflight.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入（否则修完说不清是修好还是本来就好）"
        tail -20 /tmp/baseline_preflight.log
        exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

wait_crashloop() {
    # 等 RESTARTS >= 2 才算 CrashLoop 现象成立（1 次可能只是发布重启）
    for i in $(seq 1 40); do
        N="$(kubectl -n "$NS" get pods -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.containerStatuses[0].restartCount}' 2>/dev/null)"
        [ "${N:-0}" -ge 2 ] 2>/dev/null && { echo "CrashLoop 已成立 (RESTARTS=$N)"; return 0; }
        sleep 3
    done
    echo "⚠️ 120s 内 RESTARTS 未到 2，看 ./crashloop.sh state"; return 1
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject TYPE1|TYPE2|TYPE3|TYPE4}"
    step "inject" "$t 注入中"
    case "$t" in
        TYPE1) kubectl -n "$NS" set env "$DEP" PANIC_ON_START=1 >/dev/null ;;
        TYPE2) kubectl -n "$NS" set env "$DEP" EXIT_AFTER_SEC=10 >/dev/null ;;
        TYPE3) # liveness 探针端口改到 9999（api 只听 8080）——配置层错误，进程本身健康
            kubectl -n "$NS" patch "$DEP" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/port","value":9999}]' >/dev/null ;;
        TYPE4) kubectl -n "$NS" set env "$DEP" DB_ADDR=victim-db-typo >/dev/null ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    echo "已注入。发布滚动后进入 CrashLoop（等 RESTARTS≥2）..."
    wait_crashloop
    echo "开始排查: ./crashloop.sh state && ./crashloop.sh logs，卡住了用 ./crashloop.sh hint"
}

do_state() {
    step "state" "victim-api 副本状态与最后一次退出码"
    kubectl -n "$NS" get pods -l app=victim-api
    echo "--- 最后一次容器退出（Last State） ---"
    kubectl -n "$NS" get pods -l app=victim-api -o jsonpath='{range .items[*]}{.metadata.name}: restarts={.status.containerStatuses[0].restartCount}{"\n"}{.status.containerStatuses[0].lastState.terminated}{end}' | sed 's/workingDir.*//'
}

do_logs() {
    step "logs" "第一现场 1: 崩溃前日志（--previous = 上一个死掉的容器）"
    kubectl -n "$NS" logs -l app=victim-api --previous --tail=15 2>&1 || true
    step "logs" "第一现场 2: 事件指纹（探针失败/重启退避都在这）"
    kubectl -n "$NS" describe pods -l app=victim-api 2>/dev/null | sed -n '/Events:/,$p' | grep -E "Liveness|Readiness|Back-off|Killing|Started|Unhealthy" | tail -8
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) CrashLoop 的第一现场永远在两个地方: logs --previous（上个容器死前说了什么）
    和 describe 的 Events（kubelet 为什么杀它）。
 2) 分流问题: 上个容器的日志"干净无异常"吗？
    - 有 panic 栈 / exiting 日志 → 病在进程自己（应用层），看它临终遗言是什么
    - 日志干净但 events 有 "Liveness probe failed ... connection refused" → 病在配置层
      （进程健康却被杀）: 仔细看 refused 的端口号，再对照 manifest 里 api 真正监听的端口
 3) 日志里有等待循环刷屏（waiting for ...）→ 依赖没就绪（依赖层）: 它在等谁？
    那个名字真的存在吗？
 4) 修复方向 = 消除"不该存在的那个差异"，而不是重启碰运气。改完 → ./crashloop.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: 最新 Pod Ready（不等旧 Pod 退场——它可能还在崩溃退避里睡最长 5 分钟）"
    sleep 5
    POD="$(kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=120s
    step "verify" "重启计数 20s 静止（对最新 Pod 采样：rollout 后 items[0] 可能仍是正被替换的旧 Pod）"
    POD="$(kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    echo "采样对象: $POD"
    A="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    sleep 20
    B="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    [ "$A" = "$B" ] || { echo "❌ 20s 内重启数变化 (${A}→${B})，仍在崩溃循环"; exit 1; }
    echo "重启静止 (pod $POD: $A = $B)"
    step "verify" "治愈判据: baseline 十项全绿"
    ../01_victim_target/baseline.sh
}

do_clean() {
    step "clean" "移除全部故障接缝（3 个环境变量 + 探针端口回 8080）"
    kubectl -n "$NS" set env "$DEP" PANIC_ON_START- EXIT_AFTER_SEC- DB_ADDR- >/dev/null
    kubectl -n "$NS" patch "$DEP" --type=json \
      -p='[{"op":"test","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/port","value":9999},{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/port","value":8080}]' >/dev/null 2>&1 || \
    kubectl -n "$NS" patch "$DEP" --type=json \
      -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/port","value":8080}]' >/dev/null
    kubectl -n "$NS" apply -f ../01_victim_target/manifests/20_api.yaml   # 回写 manifest 真值（set env 增删会让 env 列表漂移）
    kubectl -n "$NS" rollout status "$DEP" --timeout=90s
    ../01_victim_target/baseline.sh
}

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; logs) do_logs ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -14; exit 1 ;;
esac
