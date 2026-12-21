#!/usr/bin/env bash
# =============================================================================
# 12 · 告警规则工程 —— 主演示脚本
# 覆盖: promtool 单元测试(10 规则 pending→firing 断言) -> 规则加载核对(10 条)
#       -> live 故障注入: 停 pyshop -> TargetDown 1m / MetricsMissing 3m
#          真实 pending→firing 时间窗断言 -> 清理
# 用法: ./alert_engineering.sh [step]
#   不带参数则依次执行全部步骤; 传 step 名(如 live)只执行该步骤
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROM="http://localhost:9091"
PROMTOOL="docker run --rm --entrypoint promtool -v $PWD/configs:/w -w /w/rules prom/prometheus"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

alerts_api() { # /api/v1/alerts 里取指定 alertname 的状态(state/activeAt), 无则空
    # ⚠️ Prometheus 响应是 data.alerts 嵌套，且告警对象用扁平 state 字段
    # （status.state 嵌套是 Alertmanager 的格式——两套 API 极易搞混）
    curl -sf -m 5 "$PROM/api/v1/alerts" | python3 -c "
import json, sys
name = '$1'
d = json.load(sys.stdin)
data = d.get('data', d) if isinstance(d, dict) else d
if isinstance(data, dict): data = data.get('alerts', [])
a = next((x for x in data if x['labels'].get('alertname') == name), None)
print(f\"{a['state']} {a.get('activeAt','')}\" if a else '')"
}

wait_state() { # wait_state <alertname> <state> <timeout_s> —— 轮询直到告警进入指定状态
    local name="$1" want="$2" timeout="$3" i=0 got
    while true; do
        got=$(alerts_api "$name" | awk '{print $1}')
        [ "$got" = "$want" ] && return 0
        i=$((i+2)); [ $i -ge "$timeout" ] && return 1
        sleep 2
    done
}

# ----------------------------- 1. promtool 单元测试 -----------------------------
do_test() {
    step "test" "promtool test rules —— 10 条规则的 pending→firing 离线断言"
    $PROMTOOL test rules pyshop_alerts_test.yml
    note "[ok] 单元测试全绿（时间推进模拟，不依赖真实集群）"
}

# ----------------------------- 2. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (pyshop-api + prometheus)"
    docker compose up -d --build 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 "$PROM/-/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Prometheus 60s 未就绪" >&2; exit 1; }
        sleep 1
    done

    # 核对规则加载: 2 组 recording + 1 组 alerting, alerting 恰好 10 条
    local n_alerts
    n_alerts=$(curl -sf -m 5 "$PROM/api/v1/rules" | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['groups']
alerts = [r for g in d for r in g['rules'] if r['type'] == 'alerting']
print(len(alerts))")
    echo "    已加载告警规则: $n_alerts 条 (期望 10)"
    [ "$n_alerts" = 10 ] || { echo "    [FAIL] 规则加载不全——check /api/v1/rules" >&2; exit 1; }

    # 等 up==1 落库(首个成功抓取)
    i=0
    until [ "$(curl -sf -m 5 "$PROM/api/v1/query" --data-urlencode 'query=up{job="pyshop-api"}' | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else '')")" = "1" ]; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] 30s 内未见 up==1" >&2; exit 1; }
        sleep 1
    done
    note "Prometheus 就绪, 10 条告警规则已加载, pyshop 抓取正常"
}

# ----------------------------- 3. live pending→firing -----------------------------
do_live() {
    step "live" "停 pyshop → TargetDown(for 1m) 与 MetricsMissing(for 3m) 真实时间窗"
    docker compose stop pyshop-api >/dev/null
    note "pyshop-api 已停止, 等待告警状态推进…"

    # TargetDown: up==0 → pending(下一次评估) → firing(1m 后)
    wait_state TargetDown pending 30 \
        || { echo "    [FAIL] TargetDown 30s 内未进入 pending" >&2; return 1; }
    local t_pending; t_pending=$(date +%s)
    note "TargetDown pending @ $t_pending"

    wait_state TargetDown firing 120 \
        || { echo "    [FAIL] TargetDown 120s 内未进入 firing" >&2; return 1; }
    local t_fire t1
    t_fire=$(date +%s); t1=$((t_fire - t_pending))
    echo "    pending→firing 实测 ${t1}s (期望 ≈60s, for: 1m + 评估间隔 5s 余量)"
    [ "$t1" -ge 40 ] && [ "$t1" -le 100 ] \
        && echo "    [ok] TargetDown 时间窗符合 for: 1m" \
        || { echo "    [FAIL] 时间窗越界" >&2; return 1; }

    # MetricsMissing: absent() 哨兵, for: 3m —— 更长的静默期才放行通知
    wait_state PyshopMetricsMissing firing 260 \
        || { echo "    [FAIL] MetricsMissing 260s 内未进入 firing" >&2; return 1; }
    note "[ok] PyshopMetricsMissing 已 firing (absent 哨兵 + for: 3m)"

    # API 视角: firing 告警自带注解 —— runbook_url 就是从这里到处置文档的路由
    local rb
    rb=$(curl -sf -m 5 "$PROM/api/v1/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)
data = d.get('data', d) if isinstance(d, dict) else d
if isinstance(data, dict): data = data.get('alerts', [])
a = next((x for x in data if x['labels'].get('alertname') == 'TargetDown'), {})
print(a.get('annotations', {}).get('runbook_url', ''))")
    echo "    TargetDown 注解 runbook_url: $rb (期望 runbooks/TargetDown.md)"
    [ "$rb" = "runbooks/TargetDown.md" ] \
        && echo "    [ok] 注解随告警透出, 可直达 runbook" \
        || { echo "    [FAIL] 注解缺失" >&2; return 1; }

    docker compose start pyshop-api >/dev/null   # 恢复现场, 便于后续步骤复用
}

# ----------------------------- 4. 清理 -----------------------------
do_clean() {
    step "clean" "compose down -v 全清"
    docker compose down -v --remove-orphans
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        test)    do_test ;;
        up)      do_up ;;
        live)    do_live ;;
        clean)   do_clean ;;
        all)     do_test; do_up; do_live; do_clean ;;
        *) echo "可用: test | up | live | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
