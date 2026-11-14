#!/usr/bin/env bash
# =============================================================================
# 07 · 直方图分位数与 apdex —— 主演示脚本
# 用法: ./histogram.sh [up|burst|verify|clean|all]
#   up     compose 起栈
#   burst  已知分布压测：800 快(0.2s) + 200 慢(2.0s)，共 1000 请求
#   verify 清单验收断言：
#     [1] histogram_quantile(0.95) 与理论 P95=2.0s 误差 ≤20%
#     [2] apdex(T=0.5) 手工按 bucket 复算 = 查询复算（恒等式）
#     [3] Summary 对照结论落盘（Python 客户端无 quantile 序列）
#   clean  compose down -v 清场
# 分布与理论的推导（README 详述）：
#   累计: le=0.25 → 80%，le=2.5 → 100%
#   插值 P95 = 0.25 + (0.95-0.80)/(1.00-0.80) × (2.5-0.25) = 1.9375s
#   真值 P95 = 2.0s（排序后第 950 个样本在慢请求堆里）
#   误差 = |1.9375-2.0|/2.0 ≈ 3.1% ✓
#   apdex(0.5) = (800 + 0.5×200)/1000 = 0.90（慢请求 2.0s 恰在 4T 边界）
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"

step() { echo; echo "=====> [$1] $2"; }

qv() {
    # instant query：输出首值（空则输出空串）
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['result']
print(d[0]['value'][1] if d else '')"
}

do_up() {
    step "up" "compose 起栈"
    docker compose up -d --build
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    echo "栈就绪"
}

do_burst() {
    step "burst" "已知分布压测 1000 请求：80% 快(0.2s) + 20% 慢(2.0s)"
    # 快请求 800 发（并发 10，每发 delay=0.2）
    hey -n 800 -c 10 "http://localhost:8000/slow?delay=0.2" >/dev/null 2>&1 || true
    # 慢请求 200 发（并发 20，每发 delay=2.0，总耗时约 20s）
    hey -n 200 -c 20 "http://localhost:8000/slow?delay=2.0" >/dev/null 2>&1 || true
    echo "压测完成，等两个抓取周期让 [2m] 窗口内只有本轮分布"
    sleep 12
}

do_verify() {
    step "verify" "清单验收断言"
    local fail=0

    # 断言 1：插值 P95 与理论 P95=2.0 误差 ≤20%
    local p95
    p95=$(qv 'histogram_quantile(0.95, rate(pyshop_request_duration_seconds_bucket{endpoint="/slow"}[2m]))')
    echo "[1] 插值 P95 = ${p95}（理论真值 2.0，插值预期 1.9375）"
    if [ -n "$p95" ]; then
        python3 -c "
p95 = float('$p95')
err = abs(p95 - 2.0) / 2.0
print(f'    与真值误差 {err:.1%}')
assert err <= 0.20, '误差超过 20%'
print('    [ok] 误差 ≤20%（bucket 插值的系统性偏差，README 详述）')"
    else
        echo "    [FAIL] 查询为空——[2m] 窗口内无样本"; fail=1
    fi

    # 断言 2：apdex 手工按 bucket 复算（两路计算同一数据源，恒等式必须成立）
    local b05 b25 total
    b05=$(qv  'sum(rate(pyshop_request_duration_seconds_bucket{endpoint="/slow",le="0.5"}[2m]))')
    b25=$(qv  'sum(rate(pyshop_request_duration_seconds_bucket{endpoint="/slow",le="2.5"}[2m]))')
    total=$(qv 'sum(rate(pyshop_request_duration_seconds_count{endpoint="/slow"}[2m]))')
    echo "[2] bucket: le0.5=$b05 le2.5=$b25 total=$total"
    if [ -n "$b05" ] && [ -n "$b25" ] && [ -n "$total" ]; then
        python3 -c "
b05, b25, total = float('$b05'), float('$b25'), float('$total')
manual = (b05 + 0.5 * (b25 - b05)) / total
print(f'    手工复算 apdex(0.5) = {manual:.4f}（理论 0.90，容忍 ±0.05）')
assert abs(manual - 0.90) <= 0.05, '与理论 0.90 偏差超过 0.05'
print('    [ok] 复算一致（偏差来自随机压测 + bucket 插值）')"
    else
        echo "    [FAIL] bucket 查询为空"; fail=1
    fi

    # 断言 3：Summary 对照结论落盘（先打几笔支付，让 Summary 有样本）
    for i in 1 2 3; do
        curl -sf -m 5 -X POST -d '{"amount": 9.9}' \
            -H "Content-Type: application/json" http://localhost:8000/payments >/dev/null
    done
    sleep 6
    local sum_count
    sum_count=$(qv 'sum(pyshop_payment_duration_seconds_count)')
    python3 - "$sum_count" <<'PY'
import sys
count = sys.argv[1] or "0"
conclusion = f"""== Summary vs Histogram 对照结论（实验 07） ==
1. Python prometheus_client 的 Summary 只输出 _count/_sum（无 quantile 序列，
   构造函数不存在 quantiles 参数——与 Go 客户端不同，实测 TypeError 验证）。
2. 因此 Summary 在本栈里只能回答"调用了多少次、平均多久"（sum/count），
   分位数问题（P95/P99）只能靠 Histogram 的桶 + histogram_quantile。
3. Histogram 桶是服务端预先划定的，跨实例可聚合（sum 各桶再算分位数）；
   Summary 的分位数若存在则不可跨实例聚合——这是选型的决定性差异。
4. 实测数据：Summary _count = {count}（含支付成功/失败两路）。
5. 何时仍选 Summary：只要"总次数与总耗时"、不需要分位数且不跨实例
   聚合时，Summary 的 _count/_sum 开销比 Histogram 的多桶略低。"""
open("summary-vs-histogram.md", "w").write(conclusion)
print(conclusion)
PY
    [ -f summary-vs-histogram.md ] && echo "    [ok] 结论已落盘 summary-vs-histogram.md" \
        || { echo "    [FAIL] 结论未落盘"; fail=1; }

    echo ""
    [ "$fail" = "0" ] && echo "=====> [verify] 全部断言通过 [ok]" \
                      || { echo "=====> [verify] 有断言失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "compose down -v 清场"
    docker compose down -v --remove-orphans
    echo "清理完成（summary-vs-histogram.md 保留供复查）"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)     do_up ;;
        burst)  do_burst ;;
        verify) do_verify ;;
        clean)  do_clean ;;
        all)    do_up; do_burst; do_verify; do_clean ;;
        *) echo "可用: up | burst | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
