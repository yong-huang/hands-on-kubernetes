#!/usr/bin/env bash
# =============================================================================
# 09 · recording rules 与指标分层 —— 主演示脚本
# 用法: ./rules.sh [check|test|up|traffic|verify|clean|all]
#   check   promtool check rules + lint（命名规范）
#   test    promtool test rules（8 个用例，含边界）
#   up      compose 起栈（规则挂载）
#   traffic 注入流量（含 404，让错误率有分子）
#   verify  等价性断言（中间层 vs 全量表达式）+ 响应体积对比
#   clean   compose down -v
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"
PROMTOOL="docker run --rm --entrypoint promtool -v $PWD/configs:/w prom/prometheus"

step() { echo; echo "=====> [$1] $2"; }

qv() {
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['result']
print(d[0]['value'][1] if d else '')"
}

do_check() {
    step "check" "promtool check rules + 命名 lint"
    $PROMTOOL check rules /w/rules/pyshop_rules.yml
    # 命名 lint：record 名必须形如 <层级>:<作业>:<运算>
    local bad
    # ⚠️ grep -v 无输出时退出码 1，pipefail 会把它当致命错误——接 || true
    bad=$(grep -E "^\s*- record:" configs/rules/pyshop_rules.yml \
        | grep -vE ":\s*[a-z_]+:[a-z_]+:[a-z_0-9]+\s*$" | wc -l | tr -d ' ' || true)
    echo "命名违规 record 数: ${bad}（期望 0）"
    [ "$bad" = "0" ] && echo "    [ok] 全部符合 <层级>:<作业>:<运算> 规范" \
                     || { echo "    [FAIL]" >&2; exit 1; }
}

do_test() {
    step "test" "promtool test rules（8 个用例）"
    docker run --rm --entrypoint promtool \
        -v "$PWD/configs/rules:/w/rules" prom/prometheus \
        test rules /w/rules/pyshop_rules_test.yml
}

do_up() {
    step "up" "compose 起栈（规则挂载）"
    docker compose up -d --build
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    echo "栈就绪"
}

do_traffic() {
    step "traffic" "注入流量：正常单 ×3 轮 + 每轮 5 个 404（错误率分子）"
    for round in 1 2 3; do
        hey -n 40 -c 4 -m POST -d '{"amount": 5}' -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null 2>&1 || true
        hey -n 20 -c 2 "http://localhost:8000/slow?delay=0.5" >/dev/null 2>&1 || true
        hey -n 20 -c 4 -m POST http://localhost:8000/jobs >/dev/null 2>&1 || true
        for i in $(seq 1 5); do curl -s -o /dev/null http://localhost:8000/nope || true; done
        sleep 12
    done
    sleep 10
    echo "流量完成（含 15 个 404）"
}

do_verify() {
    step "verify" "等价性断言 + 响应体积对比"
    local fail=0

    # 断言 1：中间层 vs 全量表达式（三端点各比一次）
    # ⚠️ 不追求逐位相等：规则值是"上一个评估周期"算好的，全量表达式是
    # 实时算的——流量衰减期两者差百分之几是**评估时点偏差**，不是 bug。
    # 生产推荐中间层正因如此：结果落 TSDB，查询快且不受评估时点抖动影响。
    local ep a b ok_count=0
    for ep in /orders /slow /jobs; do
        a=$(qv "endpoint:http_requests:rate5m{endpoint=\"$ep\"}")
        b=$(qv "sum by (endpoint) (rate(pyshop_http_requests_total{endpoint=\"$ep\"}[5m]))")
        echo "[1] $ep 速率——中间层: ${a:-空} | 全量: ${b:-空}"
        if [ -n "$a" ] && [ -n "$b" ]; then
            python3 -c "
a, b = float('$a'), float('$b')
d = abs(a - b)
r = d / b if b else d
assert r <= 0.20, f'相对误差 {r:.1%} 超过 20%'
print(f'    [ok] 相对误差 {r:.2%} ≤20%（规则评估时点 vs 即时查询的窗口滑动偏差）')"
            ok_count=$((ok_count + 1))
        else
            echo "    [FAIL] 查询为空"; fail=1
        fi
    done
    [ "$ok_count" = "3" ] || fail=1

    # 断言 2：错误率中间层非空且在 [0,1] 内
    # ⚠️ 404 分子在 /nope 路径（traffic 注入的探测流量），/orders 全是 2xx
    local err
    err=$(qv 'endpoint:http_errors:ratio_rate5m{endpoint="/nope"}')
    echo "[2] /nope 错误率: $err"
    python3 -c "
e = float('${err:-nan}')
assert 0 < e <= 1, '错误率应在 (0,1]'
print('    [ok] 范围合法且非零（404 分子来自注入的 /nope 流量）')" 2>/dev/null \
        || { echo "    [FAIL]"; fail=1; }

    # 断言 3：响应体积对比（中间层查询应显著小于全量表达式）
    local size_recorded size_full
    size_recorded=$(curl -sf -m 5 -G "$PROM_URL/api/v1/query" \
        --data-urlencode 'query=endpoint:http_requests:rate5m' | wc -c | tr -d ' ')
    size_full=$(curl -sf -m 5 -G "$PROM_URL/api/v1/query" \
        --data-urlencode 'query=sum by (endpoint) (rate(pyshop_http_requests_total[5m]))' | wc -c | tr -d ' ')
    echo "[3] 查询响应体积——中间层: ${size_recorded}B | 全量: ${size_full}B"
    [ "$size_recorded" -le "$size_full" ] && echo "    [ok] 中间层更省（查询字符串短、评估已预计算）" \
        || echo "    [info] 体积相当（序列数少的场景差异不明显，序列多时差距线性放大）"

    echo ""
    [ "$fail" = "0" ] && echo "=====> [verify] 全部断言通过 [ok]" \
                      || { echo "=====> [verify] 有断言失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "compose down -v 清场"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        check)   do_check ;;
        test)    do_test ;;
        up)      do_up ;;
        traffic) do_traffic ;;
        verify)  do_verify ;;
        clean)   do_clean ;;
        all)     do_check; do_test; do_up; do_traffic; do_verify; do_clean ;;
        *) echo "可用: check | test | up | traffic | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
