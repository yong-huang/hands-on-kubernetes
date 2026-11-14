#!/usr/bin/env bash
# =============================================================================
# 05 · pushgateway 短任务指标 —— 主演示脚本
# 用法: ./pushgateway.sh [up|success-demo|fail-demo|delete-demo|verify|clean|all]
#   up           compose 起 pushgateway（latest，无 TTL——清理走 DELETE）
#   success-demo 成功路径：success=1，退出码 0
#   fail-demo    失败路径：success=0，退出码非 0（显式推 0 的教学点）
#   delete-demo  清理对照：不清理永驻 → DELETE API 定向删除 → 消失
#   verify       三条验收断言汇总
#   clean        compose down -v 清场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PG_URL="http://localhost:9093"
PROMCLIENT=""   # do_up 时定位 venv python

step() { echo; echo "=====> [$1] $2"; }

# pushgateway 暴露的全部指标文本里找某序列
metrics_have() { curl -sf -m 5 "$PG_URL/metrics" | grep -qF "$1"; }

ensure_venv() {
    if [ -z "$PROMCLIENT" ]; then
        if [ ! -x ../01_pyshop_api/app/.venv/bin/python ]; then
            (cd ../01_pyshop_api/app && python3 -m venv .venv \
                && .venv/bin/pip install -q -r requirements.txt)
        fi
        PROMCLIENT="$(cd ../01_pyshop_api/app && pwd)/.venv/bin/python"
    fi
}

do_up() {
    step "up" "compose 起 pushgateway（latest，无 TTL 旗标——清理走 DELETE）"
    docker compose up -d
    local waited=0
    until curl -sf -m 2 "$PG_URL/-/ready" >/dev/null; do
        sleep 1; waited=$((waited + 1))
        [ "$waited" -ge 30 ] && { echo "pushgateway 30s 未就绪" >&2; exit 1; }
    done
    echo "pushgateway 就绪: ${PG_URL}（宿主 9093 → 容器 9091）"
}

do_success_demo() {
    step "success-demo" "成功路径：success=1，退出码 0"
    ensure_venv
    set +e
    "$PROMCLIENT" batch_job.py
    local rc=$?
    set -e
    echo "退出码: $rc"
    [ "$rc" = "0" ] || { echo "[FAIL] 成功路径退出码应为 0" >&2; return 1; }
    metrics_have 'pyshop_batch_last_success{instance="",job="pyshop-batch",task="nightly-report"} 1' \
        && echo "[ok] pushgateway 中 success=1 在场" \
        || { echo "[FAIL] success=1 不在场" >&2; return 1; }
}

do_fail_demo() {
    step "fail-demo" "失败路径：显式推 success=0，退出码非 0"
    ensure_venv
    set +e
    "$PROMCLIENT" batch_job.py --fail
    local rc=$?
    set -e
    echo "退出码: $rc"
    [ "$rc" != "0" ] || { echo "[FAIL] 失败路径退出码应为非 0" >&2; return 1; }
    metrics_have 'pyshop_batch_last_success{instance="",job="pyshop-batch",task="nightly-report"} 0' \
        && echo "[ok] 失败终态已显式入库（不会被人误读成还在跑）" \
        || { echo "[FAIL] success=0 不在场" >&2; return 1; }
}

do_delete_demo() {
    step "delete-demo" "清理对照：先证明'不会自己消失'，再 DELETE 定向删除"
    ensure_venv
    "$PROMCLIENT" batch_job.py
    echo "已推送，轮询确认在场（栈刚起时转发可能抖动几秒）："
    local waited=0
    until metrics_have 'pyshop_batch_last_success'; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 20 ] && { echo "    [FAIL] 20s 内未出现在 pushgateway" >&2; return 1; }
    done
    echo "    [ok] 在场"

    echo "等 15s 再查——pushgateway 不会自动过期（与消息队列的本质区别）:"
    sleep 15
    metrics_have 'pyshop_batch_last_success' \
        && echo "    [ok] 15s 后仍在场（预期行为）" \
        || { echo "    [FAIL] 意外消失" >&2; return 1; }

    echo "DELETE 分组路径（⚠️ 实测：job 级路径对带 grouping_key 的组是 no-op，"
    echo "          必须带完整 key 段 /task/nightly-report 才真删）:"
    RC=$(curl -sf -m 5 -X DELETE "$PG_URL/metrics/job/pyshop-batch/task/nightly-report" -o /dev/null -w "%{http_code}")
    echo "    DELETE 响应码: ${RC}（202=受理，删除是异步的，等 2s 再断言）"
    [ "$RC" = "202" ] || { echo "    [FAIL] DELETE 应返回 202" >&2; return 1; }
    sleep 2
    metrics_have 'pyshop_batch_last_success' \
        && { echo "    [FAIL] 删除后仍在场" >&2; return 1; } \
        || echo "    [ok] 删除后已消失"
    echo "对照结论：pushgateway 没有自动过期，清理责任在使用方；"
    echo "          DELETE 按 job/grouping-key 定向，响应 202 表示已受理。"
}

do_verify() {
    step "verify" "清单验收断言汇总（复跑三个演示的断言）"
    do_success_demo
    do_fail_demo
    echo ""
    echo "=====> [verify] 全部断言通过 [ok]（清理对照演示见 delete-demo）"
}

do_clean() {
    step "clean" "compose down -v 清场"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)           do_up ;;
        success-demo) do_success_demo ;;
        fail-demo)    do_fail_demo ;;
        delete-demo)  do_delete_demo ;;
        verify)       do_verify ;;
        clean)        do_clean ;;
        all)          do_up; do_success_demo; do_fail_demo; do_delete_demo; do_verify; do_clean ;;
        *) echo "可用: up | success-demo | fail-demo | delete-demo | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
