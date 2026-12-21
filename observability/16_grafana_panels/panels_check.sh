#!/usr/bin/env bash
# =============================================================================
# 16 · Grafana 面板工程 —— 主演示脚本
# 覆盖: 起栈(provisioning 全自动) -> 面板结构断言(6 种面板)
#       -> 变量联动断言(3 个链式变量, 子变量引用父变量)
#       -> 数据源断言 -> 实时查询断言(/api/ds/query 有真实数据)
# 断言全走 Grafana HTTP API(admin/admin), 不进 UI —— 面板工程的可验收形态
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

GF="http://localhost:3000"
AUTH="admin:admin"
DASH_UID="pyshop-panels"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (pyshop + prometheus + traffic + grafana)"
    docker compose up -d --build 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    # 等 provisioning 完成(仪表盘文件被加载)
    i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/dashboards/uid/$DASH_UID" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] 仪表盘 30s 未加载——检查 provisioning 日志" >&2; exit 1; }
        sleep 1
    done
    note "Grafana 就绪, 仪表盘已由 provisioning 自动加载"
}

# ----------------------------- 2. 面板结构断言 -----------------------------
do_panels() {
    step "panels" "断言 6 种面板类型全部就位"
    python3 - "$DASH_UID" <<'PY' >&2
import json, sys, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request(
    f"http://localhost:3000/api/dashboards/uid/{sys.argv[1]}",
    headers={"Authorization": f"Basic {auth}"})
d = json.load(urllib.request.urlopen(req))["dashboard"]
panels = d["panels"]
types = sorted(p["type"] for p in panels)
want = ["bargauge", "gauge", "heatmap", "stat", "table", "timeseries"]
print(f"    面板数: {len(panels)} (期望 6)")
print(f"    类型: {types}")
ok_types = types == want
ds_ok = all(p["datasource"]["uid"] == "prometheus" and p["targets"] for p in panels)
print(f"    每面板数据源/查询: {'1' if ds_ok else '0'}")
ok = len(panels) == 6 and ok_types and ds_ok
print("    [ok] 6 种面板全部就位" if ok else "    [FAIL] 面板结构不符")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 变量联动断言 -----------------------------
do_vars() {
    step "vars" "断言 3 个链式变量(子变量 query 引用父变量)"
    python3 - "$DASH_UID" <<'PY' >&2
import json, sys, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request(
    f"http://localhost:3000/api/dashboards/uid/{sys.argv[1]}",
    headers={"Authorization": f"Basic {auth}"})
d = json.load(urllib.request.urlopen(req))["dashboard"]
vs = d["templating"]["list"]
names = [v["name"] for v in vs]
print(f"    变量: {names} (期望 [endpoint, method, status])")
m_q = vs[1]["query"]["query"] if len(vs) > 1 else ""
s_q = vs[2]["query"]["query"] if len(vs) > 2 else ""
link1 = "$endpoint" in m_q      # method 的 query 引用 endpoint
link2 = "$endpoint" in s_q and "$method" in s_q   # status 引用前两个
print(f"    method 引用 $endpoint: {'1' if link1 else '0'}")
print(f"    status 引用 $endpoint+$method: {'1' if link2 else '0'}")
ok = names == ["endpoint", "method", "status"] and link1 and link2
print("    [ok] 三级链式联动成立" if ok else "    [FAIL] 变量联动不符")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. 数据源断言 -----------------------------
do_datasource() {
    step "datasource" "断言 provisioning 的 prometheus 数据源"
    python3 - <<'PY' >&2
import json, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request(
    "http://localhost:3000/api/datasources/uid/prometheus",
    headers={"Authorization": f"Basic {auth}"})
ds = json.load(urllib.request.urlopen(req))
print(f"    type: {ds['type']} | url: {ds['url']}")
ok = ds["type"] == "prometheus" and ds["url"] == "http://prometheus:9090"
print("    [ok] 数据源 provisioning 正确" if ok else "    [FAIL] 数据源不符")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 5. 实时查询断言 -----------------------------
do_live() {
    step "live" "POST /api/ds/query —— 面板查询真实返回数据"
    python3 - <<'PY' >&2
import json, time, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
now = int(time.time() * 1000)
body = json.dumps({
    "queries": [{
        "refId": "A",
        "datasource": {"type": "prometheus", "uid": "prometheus"},
        "expr": 'sum(up{job="pyshop-api"})',
        "instant": True,
        "range": False,
        "queryType": "instant",
    }],
    # ⚠️ /api/ds/query 的时间字段是 epoch 毫秒字符串; "now-15m" 是前端记法,
    # API 会静默解析失败返回空帧
    "from": str(now - 15 * 60 * 1000),
    "to": str(now),
}).encode()
req = urllib.request.Request(
    "http://localhost:3000/api/ds/query", data=body, method="POST",
    headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"})
r = json.load(urllib.request.urlopen(req))
frames = r["results"]["A"]["frames"]
vals = frames[0]["data"]["values"] if frames else []
ok = len(vals) >= 2 and any(v is not None for v in vals[-1])
print(f"    frames: {len(frames)} | values: {vals}")
print("    [ok] 数据源连通, 查询真实返回" if ok else "    [FAIL] 查询无数据")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 6. 清理 -----------------------------
do_clean() {
    step "clean" "compose down -v 全清"
    docker compose down -v --remove-orphans
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)         do_up ;;
        panels)     do_panels ;;
        vars)       do_vars ;;
        datasource) do_datasource ;;
        live)       do_live ;;
        clean)      do_clean ;;
        all)        do_up; do_panels; do_vars; do_datasource; do_live; do_clean ;;
        *) echo "可用: up | panels | vars | datasource | live | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
