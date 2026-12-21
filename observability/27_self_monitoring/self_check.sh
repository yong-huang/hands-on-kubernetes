#!/usr/bin/env bash
# =============================================================================
# 27 · 自监控与容量 —— 主演示脚本
# 覆盖: 起栈 -> 8 项健康断言(面板数/规则数/表达式同源)
#       -> 慢 target 实测(抓取超时仍记 duration, SlowTargetScrape firing)
#       -> 健康面板 live 查询 -> 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROM="http://localhost:9091"
GF="http://localhost:3000"
AUTH="admin:admin"
DASH_UID="self-health"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (prometheus 自监控 + 慢 target + grafana)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    for svc in "$PROM/-/ready" "$GF/api/health"; do
        i=0
        until curl -sf -m 3 -u "$AUTH" "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/dashboards/uid/$DASH_UID" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] 健康面板 30s 未加载" >&2; exit 1; }
        sleep 1
    done
    note "栈就绪, 8 项健康面板已加载"
}

# ----------------------------- 2. 8 项健康同源断言 -----------------------------
do_health() {
    step "health" "面板数=规则数=8, 且 expr 集合一致(面板即告警同源)"
    python3 - <<'PY' >&2
import json, urllib.request, base64

def get(url, auth=None):
    h = {}
    if auth:
        h["Authorization"] = "Basic " + base64.b64encode(b"admin:admin").decode()
    return json.load(urllib.request.urlopen(urllib.request.Request(url, headers=h)))

req = urllib.request.Request("http://localhost:9091/api/v1/rules")
rules = json.load(urllib.request.urlopen(req))["data"]["groups"]
alerts = [r for g in rules for r in g["rules"] if r["type"] == "alerting"]
req2 = urllib.request.Request("http://localhost:3000/api/dashboards/uid/self-health",
                              headers={"Authorization": "Basic " + base64.b64encode(b"admin:admin").decode()})
panels = json.load(urllib.request.urlopen(req2))["dashboard"]["panels"]

rule_exprs = sorted(r["query"] for r in alerts)
panel_exprs = sorted(p["targets"][0]["expr"] for p in panels)
same = rule_exprs == panel_exprs
print(f"    告警规则数: {len(alerts)} | 面板数: {len(panels)} | expr 集合一致: {'1' if same else '0'}")
ok = len(alerts) == 8 and len(panels) == 8 and same
print("    [ok] 8 项健康, 面板与告警同源" if ok else "    [FAIL] 数量或同源性不符")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 慢 target 实测 -----------------------------
do_slow() {
    step "slow" "慢 target(2.5s 响应 vs 2s 超时): duration 仍被记录, 慢抓取告警 firing"
    local i=0 dur=0 st=""
    while [ $i -lt 30 ]; do
        read -r dur st <<<"$(curl -sf -m5 "$PROM/api/v1/query" --data-urlencode \
            'query=scrape_duration_seconds{job="slow-target"}' | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(f\"{float(r[0]['value'][1]):.1f}\" if r else '0 0')") $(curl -sf -m5 "$PROM/api/v1/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['alerts']
a = next((x for x in d if x['labels'].get('alertname') == 'SlowTargetScrape'), None)
print(a['state'] if a else 'inactive')")"
        [ "$st" = "firing" ] && break
        i=$((i+1)); sleep 2
    done
    echo "    scrape_duration: ${dur}s (超时阈值 2s, 慢告警线 1s) | SlowTargetScrape: $st"
    python3 -c "
dur, st = $dur, '$st'
ok = dur > 1 and st == 'firing'
print('    [ok] 慢 target 被检出——超时抓取的 duration 也进指标' if ok else '    [FAIL]')
raise SystemExit(0 if ok else 1)" >&2

    # 对照: 健康的自监控不应误报
    local bad
    bad=$(curl -sf -m5 "$PROM/api/v1/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['alerts']
print(any(x['labels'].get('alertname') == 'SelfScrapeDown' and x['state'] == 'firing' for x in d))")
    [ "$bad" = "False" ] && echo "    [ok] 对照: 自监控自身健康, 无误报" \
        || { echo "    [FAIL] 自监控误报" >&2; return 1; }
}

# ----------------------------- 4. 健康面板 live -----------------------------
do_live() {
    step "live" "8 个面板表达式逐条可查询"
    python3 - <<'PY' >&2
import json, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request("http://localhost:3000/api/dashboards/uid/self-health",
                             headers={"Authorization": f"Basic {auth}"})
panels = json.load(urllib.request.urlopen(req))["dashboard"]["panels"]
bad = []
for p in panels:
    expr = p["targets"][0]["expr"]
    u = "http://localhost:9091/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    try:
        r = json.load(urllib.request.urlopen(u))
        if r["status"] != "success":
            bad.append(p["title"])
    except Exception:
        bad.append(p["title"])
ok = not bad
print(f"    可查询: {len(panels)-len(bad)}/8" + (f" | 失败: {bad}" if bad else ""))
print("    [ok] 全部面板表达式可执行" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 5. 清理 -----------------------------
do_clean() {
    step "clean" "compose down -v 全清"
    docker compose down -v --remove-orphans
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)     do_up ;;
        health) do_health ;;
        slow)   do_slow ;;
        live)   do_live ;;
        clean)  do_clean ;;
        all)    do_up; do_health; do_slow; do_live; do_clean ;;
        *) echo "可用: up | health | slow | live | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
