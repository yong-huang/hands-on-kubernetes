#!/usr/bin/env bash
# =============================================================================
# 17 · 黄金四信号仪表盘 —— 主演示脚本
# 覆盖: 起栈 -> 四信号面板断言(流量/错误/延迟/饱和)
#       -> 字典一致性 diff=0(面板引用的指标全在字典白名单内)
#       -> annotation 事件回写(POST/GET 往返) -> 实时查询 -> 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

GF="http://localhost:3000"
AUTH="admin:admin"
DASH_UID="golden-signals"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

dash_json() { python3 - "$DASH_UID" <<'PY'
import json, sys, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request(
    f"http://localhost:3000/api/dashboards/uid/{sys.argv[1]}",
    headers={"Authorization": f"Basic {auth}"})
print(json.dumps(json.load(urllib.request.urlopen(req))["dashboard"]))
PY
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (pyshop + prometheus + traffic + grafana)"
    docker compose up -d --build 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/dashboards/uid/$DASH_UID" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] 仪表盘 30s 未加载" >&2; exit 1; }
        sleep 1
    done
    note "Grafana 就绪, 四信号仪表盘已加载"
}

# ----------------------------- 2. 四信号面板断言 -----------------------------
do_signals() {
    step "signals" "断言四信号面板齐备(流量/错误/延迟/饱和)"
    dash_json | python3 -c "
import json, sys
d = json.load(sys.stdin)
titles = [p['title'] for p in d['panels']]
need = ['流量', '错误', '延迟', '饱和']
have = {k: any(k in t for t in titles) for k in need}
print(f'    面板标题: {titles}')
for k, v in have.items():
    print(f'    {k}: {\"1\" if v else \"0\"}')
ok = len(d['panels']) == 4 and all(have.values())
print('    [ok] 四信号齐备' if ok else '    [FAIL] 信号缺漏')
raise SystemExit(0 if ok else 1)" >&2
}

# ----------------------------- 3. 字典一致性 diff=0 -----------------------------
do_dictionary() {
    step "dictionary" "面板引用指标 vs 字典白名单 —— diff 必须为 0"
    dash_json | python3 -c "
import json, re, sys, yaml
d = json.load(sys.stdin)
exprs = [t['expr'] for p in d['panels'] for t in p['targets']]
# 先剥离 label 值字符串('\"...\"')与区间选择器('[5m]')——它们的 token 不是指标名,
# 直接分词会把 failed/m 这类误报成未登记指标
cleaned = ' '.join(re.sub(r'\"[^\"]*\"', '', re.sub(r'\[[^\]]*\]', '', e)) for e in exprs)
tokens = set(re.findall(r'[a-zA-Z_:][a-zA-Z0-9_:]*', cleaned))
non_metric = {'sum','rate','increase','by','without','topk','bottomk','histogram_quantile',
              'absent','avg','count','min','max','irate','le','job','instance','status',
              'endpoint','method','and','or','unless','on','group_left','group_right',
              'bool','inf','nan','clamp','if'}
used = tokens - non_metric
dic = yaml.safe_load(open('configs/metric_dictionary.yml'))['metrics']
unknown = used - set(dic)
print(f'    面板引用指标: {sorted(used)}')
print(f'    字典登记指标: {sorted(dic)}')
print(f'    diff(未登记): {sorted(unknown)}')
ok = not unknown
print('    [ok] diff=0, 全部指标在字典登记' if ok else '    [FAIL] 存在未登记指标')
raise SystemExit(0 if ok else 1)" >&2
}

# ----------------------------- 4. annotation 事件回写 -----------------------------
do_annotation() {
    step "annotation" "POST/GET /api/annotations —— 事件写入面板时间轴"
    python3 - <<'PY' >&2
import json, time, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
H = {"Authorization": f"Basic {auth}", "Content-Type": "application/json"}
now_ms = int(time.time() * 1000)
body = json.dumps({
    "dashboardUID": "golden-signals",
    "time": now_ms,
    "tags": ["deploy", "lab17"],
    "text": "发布 v1.2.3 (教学事件)",
}).encode()
req = urllib.request.Request("http://localhost:3000/api/annotations",
                             data=body, method="POST", headers=H)
r = json.load(urllib.request.urlopen(req))
aid = r.get("id")
# 往返查询: 按 tag 检索, 必须能拿回刚写入的事件
req2 = urllib.request.Request(
    "http://localhost:3000/api/annotations?tags=deploy",
    headers={"Authorization": f"Basic {auth}"})
anns = json.load(urllib.request.urlopen(req2))
if isinstance(anns, dict): anns = anns.get("annotations", [])   # 兼容包一层/裸数组两种形状
found = any(a["id"] == aid for a in anns)
print(f"    写入 annotation id: {aid} | 按 tag 检索命中: {'1' if found else '0'}")
ok = aid is not None and found
print("    [ok] 事件可写可查, 时间轴可标注" if ok else "    [FAIL] annotation 往返失败")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 5. 实时查询 -----------------------------
do_live() {
    step "live" "四信号查询逐条 POST /api/ds/query —— 全部可执行"
    python3 - <<'PY' >&2
import json, time, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
now = int(time.time() * 1000)
exprs = [
    'sum by (endpoint) (rate(pyshop_http_requests_total[5m]))',
    'sum(rate(pyshop_http_requests_total{status!~"2.."}[5m])) / sum(rate(pyshop_http_requests_total[5m]))',
    'histogram_quantile(0.99, sum by (le) (rate(pyshop_request_duration_seconds_bucket[5m])))',
    'sum(increase(pyshop_payments_total{status="failed"}[5m]))',
]
allok = True
for i, e in enumerate(exprs, 1):
    body = json.dumps({
        "queries": [{"refId": "A", "datasource": {"type": "prometheus", "uid": "prometheus"},
                     "expr": e, "instant": True, "range": False, "queryType": "instant"}],
        "from": str(now - 15 * 60 * 1000), "to": str(now),
    }).encode()
    req = urllib.request.Request("http://localhost:3000/api/ds/query", data=body, method="POST",
                                 headers={"Authorization": f"Basic {auth}",
                                          "Content-Type": "application/json"})
    r = json.load(urllib.request.urlopen(req))
    frames = r["results"]["A"]["frames"]
    ok = "A" in r["results"] and isinstance(frames, list)
    allok = allok and ok
    print(f"    信号{i}: frames={len(frames)} {'ok' if ok else 'FAIL'}")
print("    [ok] 四信号查询全部可执行" if allok else "    [FAIL] 有信号查询失败")
raise SystemExit(0 if allok else 1)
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
        signals)    do_signals ;;
        dictionary) do_dictionary ;;
        annotation) do_annotation ;;
        live)       do_live ;;
        clean)      do_clean ;;
        all)        do_up; do_signals; do_dictionary; do_annotation; do_live; do_clean ;;
        *) echo "可用: up | signals | dictionary | annotation | live | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
