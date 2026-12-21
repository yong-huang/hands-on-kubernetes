#!/usr/bin/env bash
# =============================================================================
# 25 · 三支柱同屏 —— 主演示脚本
# 覆盖: 起栈 → 单 trace_id 三载体发射 → 三源时间轴对齐(≤2s)
#       → grafana 双数据源 + 互跳链接断言 → 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

GF="http://localhost:3000"
AUTH="admin:admin"
JAEGER="http://localhost:16686"
LOKI="http://localhost:3100"
PROM="http://localhost:9091"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (emitter + prometheus + loki/promtail + jaeger + grafana)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    for svc in "$JAEGER/api/services" "$GF/api/health" "$PROM/-/ready"; do
        i=0
        until curl -sf -m 3 "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -ge 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    local i2=0
    until curl -sf -m 3 "$LOKI/ready" >/dev/null 2>&1; do
        i2=$((i2+1)); [ $i2 -ge 60 ] && { echo "    [!] Loki 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    note "三支柱后端就绪"
}

# ----------------------------- 2. 三源时间轴对齐 -----------------------------
do_align() {
    step "align" "单事件三载体发射 → 三源时间戳对齐 ≤2s"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request
from datetime import datetime

tid = json.loads(urllib.request.urlopen("http://localhost:9101/emit").read())["trace_id"]
time.sleep(10)   # 等 promtail 批处理与 prometheus 抓取周期

# 源 1: jaeger span 开始时刻
spans = json.load(urllib.request.urlopen(f"http://localhost:16686/api/traces/{tid}"))["data"]
# ⚠️ jaeger trace API 返回 UI 模型: startTime 是"微秒"(非 OTLP 的纳秒字段名)
span_us = int(spans[0]["spans"][0]["startTime"]) if spans else 0
t_span = span_us / 1e6

# 源 2: loki 日志行 ts
url = ("http://localhost:3100/loki/api/v1/query_range?query=" +
       urllib.parse.quote('{job="pillarlogs"} | json | trace_id="' + tid + '"') +
       f"&start={int(time.time())-600}&end={int(time.time())}&limit=5")
d = json.load(urllib.request.urlopen(url))["data"]["result"]
t_log = 0.0
if d:
    vals = d[0].get("values") or []
    if vals:
        t_log = float(vals[0][0]) / 1e9   # loki 时间戳纳秒

# 源 3: prometheus exemplar ts
now = int(time.time())
u2 = ("http://localhost:9091/api/v1/query_exemplars?query=" +
      urllib.parse.quote('pyshop_trace_mark_total') + f"&start={now-600}&end={now}")
exs = json.load(urllib.request.urlopen(u2))["data"]
t_ex = 0.0
for e in exs:
    for x in e.get("exemplars", []):
        if x["labels"].get("trace_id") == tid:
            t_ex = float(x["timestamp"])
            break

print(f"    span={t_span:.3f} log={t_log:.3f} exemplar={t_ex:.3f}")
if all([t_span, t_log, t_ex]):
    spread = max(t_span, t_log, t_ex) - min(t_span, t_log, t_ex)
    print(f"    三源极差: {spread:.2f}s (期望 ≤2s)")
    ok = spread <= 2.0
else:
    print("    任一源缺失")
    ok = False
print("    [ok] 三源时间轴对齐" if ok else "    [FAIL] 对齐超界")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 互跳链接断言 -----------------------------
do_links() {
    step "links" "grafana 双数据源 + 面板互跳链接(jaeger/loki)"
    python3 - <<'PY' >&2
import json, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request("http://localhost:3000/api/dashboards/uid/pillars",
                             headers={"Authorization": f"Basic {auth}"})
d = json.load(urllib.request.urlopen(req))["dashboard"]
links = [l["url"] for p in d["panels"] for l in p.get("fieldConfig", {}).get("defaults", {}).get("links", [])]
jaeger_ok = any("/trace/" in u and "${trace_id}" in u for u in links)
loki_ok = any("explore" in u and "trace_id" in u for u in links)
ds = json.load(urllib.request.urlopen(urllib.request.Request(
    "http://localhost:3000/api/datasources", headers={"Authorization": f"Basic {auth}"})))
ds_names = sorted(x["uid"] for x in ds)
print(f"    data links: {len(links)} | jaeger 跳转: {'1' if jaeger_ok else '0'} | loki 跳转: {'1' if loki_ok else '0'}")
print(f"    数据源: {ds_names}")
ok = jaeger_ok and loki_ok and ds_names == ["loki", "prometheus"]
print("    [ok] 同屏互跳链路齐备" if ok else "    [FAIL] 链接/数据源缺漏")
raise SystemExit(0 if ok else 1)
PY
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
        up)    do_up ;;
        align) do_align ;;
        links) do_links ;;
        clean) do_clean ;;
        all)   do_up; do_align; do_links; do_clean ;;
        *) echo "可用: up | align | links | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
