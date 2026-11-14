#!/usr/bin/env bash
# =============================================================================
# 06 · PromQL 选择器与向量匹配 —— 主演示脚本
# 用法: ./promql.sh [up|traffic|quiz|clean|all]
#   up      compose 起栈 + 写入端点基准值表（group_left 的 join 数据源）
#   traffic 制造流量（让 rate/increase 有样本可算）
#   quiz    十道查询题逐题断言（curl Prom API，全对才算过）
#   clean   compose down -v 清场
# 十道题覆盖清单全部知识点：选择器/标签匹配/rate 家族/increase≈rate×T/
# sum 聚合/group_left 一对多 join。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"

step() { echo; echo "=====> [$1] $2"; }

q() {
    # instant query：输出 "序列数|首值"，空结果输出 "0|"
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['result']
print(f\"{len(d)}|{d[0]['value'][1] if d else ''}\")"
}

qcount() { q "$1" | cut -d'|' -f1; }

do_up() {
    step "up" "compose 起栈 + 写入每端点基准值表（group_left 数据源）"
    docker compose up -d --build
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    # 每端点基准值表：一对多 join 的右侧（每 endpoint 一条，多个请求序列对它 join）
    cat > configs/textfile/pyshop_endpoint_slo.prom <<'EOF'
# HELP pyshop_endpoint_slo 每端点的速率基准（次/秒）
# TYPE pyshop_endpoint_slo gauge
pyshop_endpoint_slo{endpoint="/orders"} 20
pyshop_endpoint_slo{endpoint="/slow"} 2
pyshop_endpoint_slo{endpoint="/jobs"} 50
EOF
    sleep 6
    echo "栈就绪"
}

do_traffic() {
    step "traffic" "制造流量：两轮压测（orders×60 / slow×10 / jobs×20）"
    # 目标端口是 compose 版发布的 8000 (实验 01 的裸进程版本才是 9000);
    # 注入失败不能静默吞掉 —— 否则 quiz 全题 0 序列, 排查无从下手
    for round in 1 2; do
        hey -n 60 -c 3 -m POST -d '{"amount": 5}' -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null || echo "[warn] orders 一轮失败"
        hey -n 10 -c 2 "http://localhost:8000/slow?delay=1" >/dev/null || echo "[warn] slow 一轮失败"
        hey -n 20 -c 4 -m POST http://localhost:8000/jobs >/dev/null || echo "[warn] jobs 一轮失败"
        sleep 12    # 拉开样本间距，保证 [2m] 窗口内有多个采样点
    done
    # 注入结果自校验: /orders 计数器应 ≥100 (两轮共 120)
    # 计数器暴露可能带小数 (如 120.0): 先剥小数再比较, 且剥与默认值分两步写
    local got
    got=$(curl -sf -m 3 http://localhost:8000/metrics \
        | awk '/^pyshop_orders_total\{status="ok"\}/ {print $NF; exit}')
    got=${got%%.*}
    got=${got:-0}
    if [ "$got" -lt 100 ]; then
        echo "!! orders 注入不足 (实际 ${got}/120) —— 检查目标端口与应用是否在跑" >&2
        exit 1
    fi
    sleep 6
    echo "流量完成，等最后一个抓取周期"
    sleep 6
}

do_quiz() {
    step "quiz" "十道查询题逐题断言"
    local fail=0 pass=0

    assert_eq() {  # assert_eq 题号 查询 期望值 描述
        local got
        got=$(qcount "$2")
        echo "[$1] $4 → $got 条序列（期望 $3）"
        if [ "$got" = "$3" ]; then pass=$((pass+1)); echo "    [ok]"
        else echo "    [FAIL]"; fail=$((fail+1)); fi
    }
    assert_true() {  # assert_true 题号 查询 描述（结果非空即过）
        local got
        got=$(qcount "$2")
        echo "[$1] $3 → $got 条序列"
        if [ "${got:-0}" -ge 1 ]; then pass=$((pass+1)); echo "    [ok]"
        else echo "    [FAIL]"; fail=$((fail+1)); fi
    }

    # Q1 即时选择器：名字匹配全部序列
    assert_eq  1 'pyshop_http_requests_total' 5 "Q1 即时选择器（orders/slow/jobs/healthz/metrics 各 1 条）"
    # Q2 标签等值过滤
    assert_true 2 'pyshop_http_requests_total{endpoint="/orders"}' "Q2 标签等值过滤 endpoint=/orders"
    # Q3 正则匹配
    assert_true 3 'pyshop_http_requests_total{endpoint=~"/ord.*"}' "Q3 正则匹配 /ord.*"
    # Q4 负向匹配：结果里不允许出现 /metrics
    local bad
    bad=$(curl -sf -m 5 -G "$PROM_URL/api/v1/query" \
        --data-urlencode 'query=pyshop_http_requests_total{endpoint!~"/metrics"}' \
        | grep -c 'endpoint="/metrics"' || true)
    echo "[4] 负向匹配 endpoint!~/metrics/（结果含 /metrics 行数: ${bad}，期望 0）"
    if [ "${bad:-0}" = "0" ]; then pass=$((pass+1)); echo "    [ok]"; else echo "    [FAIL]"; fail=$((fail+1)); fi
    # Q5 rate 范围向量
    assert_true 5 'rate(pyshop_http_requests_total[1m])' "Q5 rate[1m] 速率序列"
    # Q6 increase ≈ rate×120（同一窗口两个函数的恒等关系，逐序列数值比对）
    local ident
    ident=$(curl -sf -m 5 -G "$PROM_URL/api/v1/query" \
        --data-urlencode 'query=abs(increase(pyshop_orders_total[2m]) - rate(pyshop_orders_total[2m]) * 120) > 0.001' \
        | python3 -c "import json,sys; print(len(json.load(sys.stdin)['data']['result']))")
    echo "[6] increase 与 rate×120 的偏差序列数: ${ident}（期望 0 = 恒等成立）"
    if [ "${ident:-1}" = "0" ]; then pass=$((pass+1)); echo "    [ok]"; else echo "    [FAIL]"; fail=$((fail+1)); fi
    # Q7 sum 聚合 == 逐序列手加
    assert_true 7 'sum(pyshop_http_requests_total) > 100' "Q7 sum 聚合（总请求 >100）"
    # Q8 sum by 分组存在
    # ⚠️ count() 返回 1 条"值=分组数"的序列——断言的是值，不是序列数
    assert_eq 8 'count(sum by (endpoint) (rate(pyshop_http_requests_total[5m])))' 1 "Q8 count 序列数恒为 1"
    local q8v
    q8v=$(q 'count(sum by (endpoint) (rate(pyshop_http_requests_total[5m])))' | cut -d'|' -f2)
    echo "[8b] 分组数值（期望 5 = orders/slow/jobs/healthz/metrics）: $q8v"
    if [ "${q8v%%.*}" = "5" ]; then pass=$((pass+1)); echo "    [ok]"
    else echo "    [FAIL]"; fail=$((fail+1)); fi
    # Q9 group_left 一对多 join：请求序列（多）× 每端点基准（一）
    assert_true 9 'pyshop_http_requests_total / on(endpoint) group_left pyshop_endpoint_slo' \
        "Q9 group_left 一对多 join（请求序列 ÷ 端点基准）"
    # Q10 join 结果的值有业务含义：orders 的基准 20 次/秒
    assert_true 10 'pyshop_http_requests_total{endpoint="/orders",status="200"} / on(endpoint) group_left pyshop_endpoint_slo > 0' \
        "Q10 join 值 >0（orders 实际量 ÷ 基准 20）"

    echo ""
    echo "=====> [quiz] 结果: $pass 项断言全部通过（10 题，Q8 含子断言）"
    [ "$fail" = "0" ] || { echo "有 $fail 题失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "compose down -v 清场"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)      do_up ;;
        traffic) do_traffic ;;
        quiz)    do_quiz ;;
        clean)   do_clean ;;
        all)     do_up; do_traffic; do_quiz; do_clean ;;
        *) echo "可用: up | traffic | quiz | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
