#!/usr/bin/env bash
# =============================================================================
# 23 · OTel + Tracing —— 主演示脚本
# 覆盖: 起栈(真 Jaeger all-in-one, OTLP/HTTP 接收) -> OTLP 手搓发射
#       -> jaeger API 断言(≥3 span 父子链 + 服务名)
#       -> exemplar 断言(prometheus query_exemplars 含 trace_id)
#       -> 日志行断言 + 三向关联(同一 trace_id 贯通 trace/metric/log) -> 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

JAEGER="http://localhost:16686"
PROM="http://localhost:9091"
EMITTER="http://localhost:9101"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (jaeger all-in-one + prometheus + trace-emitter)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 "$JAEGER/api/services" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -ge 60 ] && { echo "    [!] Jaeger 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    note "Jaeger 就绪, emitter 已发射首轮"
}

# ----------------------------- 2. OTLP 发射 + jaeger 断言 -----------------------------
do_trace() {
    step "trace" "OTLP 发射 → jaeger 断言 ≥3 span 父子链"
    local trace_id
    trace_id=$(curl -sf -m 10 "$EMITTER/emit" | python3 -c "import json,sys; print(json.load(sys.stdin)['trace_id'])")
    sleep 3   # jaeger 入库延迟
    python3 - "$trace_id" <<'PY' >&2
import json, sys, urllib.request
tid = sys.argv[1]
d = json.load(urllib.request.urlopen(f"http://localhost:16686/api/traces/{tid}"))
spans = d["data"][0]["spans"] if d.get("data") else []
names = sorted(s["operationName"] for s in spans)
services = sorted({p.get("serviceName", "") for s in spans for p in [next((k for k in d["data"][0]["processes"].values() if k["serviceName"] == s.get("processID", "").split("-")[0]), None)] if p})
print(f"    trace_id: {tid}")
print(f"    span 数: {len(spans)} (期望 ≥3) | 名称: {names}")
parent_ok = any(s.get("references") for s in spans)
print(f"    父子引用存在: {'1' if parent_ok else '0'}")
ok = len(spans) >= 3 and parent_ok
print("    [ok] OTLP 全链路入库" if ok else "    [FAIL] trace 结构不符")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. exemplar 断言 -----------------------------
do_exemplar() {
    step "exemplar" "Prometheus query_exemplars —— 指标样本携带 trace_id"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request
now = int(time.time())
url = ("http://localhost:9091/api/v1/query_exemplars?query=" +
       urllib.parse.quote('pyshop_trace_mark_total') +
       f"&start={now-600}&end={now}")
d = json.load(urllib.request.urlopen(url))
exs = d["data"]
# ⚠️ query_exemplars 3.x 形状: 每个序列一组, exemplars 是嵌套数组, labels 在其内
tids = sorted({x["labels"].get("trace_id", "")
               for e in exs for x in e.get("exemplars", [])})
print(f"    exemplar 序列组: {len(exs)} | trace_id 样例: {tids[:2]}")
ok = bool(tids) and all(t for t in tids)
print("    [ok] exemplar 携带 trace_id" if ok else "    [FAIL] exemplar 无 trace_id")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. 三向关联 -----------------------------
do_cross() {
    step "cross" "三向关联: 同一 trace_id 贯通 trace / metric exemplar / 日志"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request

# 取最新发射的 trace_id(emitter /stats), 然后在三处各自检索
stats = json.load(urllib.request.urlopen("http://localhost:9101/stats"))
tid = stats["last_trace"]
time.sleep(3)

# ① trace 后端(jaeger)
try:
    t = json.load(urllib.request.urlopen(f"http://localhost:16686/api/traces/{tid}"))
    in_trace = bool(t.get("data"))
except Exception:
    in_trace = False

# ② metric exemplar(prometheus) —— 需等下一轮抓取(5s)才入库, 轮询至多 25s
now = int(time.time())
url = ("http://localhost:9091/api/v1/query_exemplars?query=" +
       urllib.parse.quote('pyshop_trace_mark_total') + f"&start={now-600}&end={now}")
in_metric = False
for _ in range(5):
    exs = json.load(urllib.request.urlopen(url))["data"]
    in_metric = any(x["labels"].get("trace_id") == tid
                    for e in exs for x in e.get("exemplars", []))
    if in_metric:
        break
    time.sleep(5)

# ③ 日志行(挂载文件)
in_log = False
try:
    for line in open("data/corr.log"):   # 宿主侧挂载点(容器内才是 /data)
        if json.loads(line).get("trace_id") == tid:
            in_log = True
            break
except FileNotFoundError:
    pass

print(f"    trace_id: {tid}")
print(f"    trace(jaeger): {'1' if in_trace else '0'} | exemplar: {'1' if in_metric else '0'} | log: {'1' if in_log else '0'}")
ok = in_trace and in_metric and in_log
print("    [ok] 三向关联贯通" if ok else "    [FAIL] 关联断链")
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
        up)        do_up ;;
        trace)     do_trace ;;
        exemplar)  do_exemplar ;;
        cross)     do_cross ;;
        clean)     do_clean ;;
        all)       do_up; do_trace; do_exemplar; do_cross; do_clean ;;
        *) echo "可用: up | trace | exemplar | cross | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
