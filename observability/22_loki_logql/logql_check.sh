#!/usr/bin/env bash
# =============================================================================
# 22 · Loki LogQL 进阶 —— 主演示脚本
# 覆盖: 起栈 -> 双源对拍(总量/错误量, LogQL vs 发生器自报, ≤5%)
#       -> LogQL 进阶(带 json 解析的过滤计数 + per-endpoint 聚合)
#       -> 基数治理断言(trace_id 非 label / endpoint 是 label) -> 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

LOKI="http://localhost:3100"
WRITER="http://localhost:9102"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

loki_query() { # loki_query <logql-instant> -> 输出数值(可能为空)
    # ⚠️ Loki 即时查询的 resultType 是 streams: 每条用 values 数组(末个点为当前值),
    # 不是 vector 的 value 字段 —— 解析错形状会拿到空值
    curl -sf -m 10 -G "$LOKI/loki/api/v1/query" \
        --data-urlencode "query=$1" --data-urlencode "time=$(date +%s)" | python3 -c "
import json, sys
d = json.load(sys.stdin)
res = d['data']['result']
total = 0.0
for r0 in res:
    vals = r0.get('values') or ([r0['value']] if 'value' in r0 else [])
    if vals:
        total += float(vals[-1][1])
print(total if res else '')"
}

wait_loki_ready() {
    local i=0
    until curl -sf -m 3 "$LOKI/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -ge 60 ] && { echo "    [!] Loki 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
}

stats() { curl -sf -m 5 "$WRITER/stats"; }

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (loki + promtail + 确定性日志源)"
    docker compose up -d 2>&1 | tail -2
    wait_loki_ready
    note "Loki 就绪, 日志源 1 行/秒 开始写入(约 2 分钟积累样本)"
}

# ----------------------------- 2. 双源对拍 -----------------------------
do_reconcile() {
    step "reconcile" "双源对拍: LogQL count vs 发生器自报计数 (≤5%)"
    # 等 LogQL 总量 ≥100(至少 100s 样本), 再取双源数字
    local i=0 total
    while true; do
        total=$(loki_query 'count_over_time({job="synthlogs"}[24h])')
        [ -n "$total" ] && [ "${total%%.*}" -ge 100 ] 2>/dev/null && break
        i=$((i+1)); [ $i -ge 60 ] && { echo "    [FAIL] 120s 内 LogQL 样本不足 100" >&2; return 1; }
        sleep 2
    done

    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request

# 双源对拍的时序陷阱与解法:
#   陷阱 ① promtail 批处理滞后 —— 查询"现在"时最近几秒还没进库
#   陷阱 ② 统计不对称 —— 先取 /stats 再查 Loki, writer 又写了新行
#   解法: writer 每 30 行把计数检查点写进日志流; 取 T_c=now-30s 的检查点做
#   地面真值, LogQL 用同一 T_c 为查询终点(滞后远小于 30s, 窗口自然闭合)
T_C = int(time.time()) - 30

def loki(query, at=None):
    url = ("http://localhost:3100/loki/api/v1/query?query=" +
           urllib.parse.quote(query) + f"&time={at or int(time.time())}")
    d = json.load(urllib.request.urlopen(url))
    total = 0.0
    for r0 in d["data"]["result"]:
        vals = r0.get("values") or ([r0["value"]] if "value" in r0 else [])
        if vals:
            total += float(vals[-1][1])
    return total

def loki_latest_checkpoint(at):
    # query_range: 最近检查点行(≤T_c), 从行内 JSON 取 emitted/errors
    url = ("http://localhost:3100/loki/api/v1/query_range?query=" +
           urllib.parse.quote('{job="synthlogs"} | json | kind="checkpoint"') +
           f"&start={at-86400}&end={at}&limit=10&direction=backward")
    d = json.load(urllib.request.urlopen(url))
    for stream in d["data"]["result"]:
        for ts, line in stream["values"]:
            cp = json.loads(line)
            return cp["emitted"], cp["errors"], cp["ts"]
    return None

truth = loki_latest_checkpoint(T_C)
if truth is None:
    print("    [FAIL] 无检查点(等待不足 30s?)", file=sys.stderr)
    raise SystemExit(1)
t_emit, t_err, cp_ts = truth
# ⚠️ 计数窗终点 = 检查点自身的 ts(而非 T_c): 检查点的 emitted 只覆盖它之前
# 的行, 窗口错位会把"检查点之后、T_c 之前"的行多算进来(实测 +8)
from datetime import datetime  # noqa: E402
cp_epoch = int(datetime.fromisoformat(cp_ts.replace("Z", "+00:00")).timestamp())
total_l = loki('count_over_time({job="synthlogs"} | json | kind!="checkpoint" [24h])', cp_epoch)
err_l = loki('count_over_time({job="synthlogs"} | json | kind!="checkpoint" | status >= 500 [24h])', cp_epoch)
print(f"    检查点@T_c: emitted={t_emit} errors={t_err}")
print(f"    LogQL:     total={total_l:.0f} errors={err_l:.0f}")
for name, logql, val in (("总量", total_l, t_emit), ("错误量", err_l, t_err)):
    diff = abs(logql - val) / max(val, 1) * 100
    print(f"    {name} 差: {diff:.1f}%")
ok = abs(total_l - t_emit) / max(t_emit, 1) <= 0.05 \
     and abs(err_l - t_err) / max(t_err, 1) <= 0.05
print("    [ok] 双源对拍 ≤5%" if ok else "    [FAIL] 对拍超界")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. LogQL 进阶 -----------------------------
do_logql() {
    step "logql" "进阶查询: per-endpoint 错误计数 + 错误率提取"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request

def loki(query):
    url = ("http://localhost:3100/loki/api/v1/query?query=" +
           urllib.parse.quote(query) + f"&time={int(time.time())}")
    d = json.load(urllib.request.urlopen(url))
    return d["data"]["result"]

# per-endpoint 5xx 计数(管道解析 json 字段 → 指标聚合)
res = loki('sum by (endpoint) (count_over_time({job="synthlogs"} | json | status >= 500 [24h]))')
per = {r["metric"]["endpoint"]: float(r["value"][1]) for r in res}
total = sum(per.values())
print(f"    per-endpoint 5xx: {per} | 合计 {total:.0f}")
ok = total > 0 and set(per) <= {"/orders", "/payments", "/items"}
print("    [ok] json 管道解析 + 聚合可用" if ok else "    [FAIL] 查询异常")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. 基数治理断言 -----------------------------
do_cardinality() {
    step "cardinality" "基数治理: trace_id 不做 label, endpoint 做 label"
    python3 - <<'PY' >&2
import json, urllib.request
labels = json.load(urllib.request.urlopen(
    "http://localhost:3100/loki/api/v1/labels"))["data"]
print(f"    全部索引 label: {labels}")
ok = "endpoint" in labels and "trace_id" not in labels
print("    [ok] 基数治理生效(高基数字段留 json, 低基数字段做 label)" if ok
      else "    [FAIL] label 集不合预期")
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
        up)          do_up ;;
        reconcile)   do_reconcile ;;
        logql)       do_logql ;;
        cardinality) do_cardinality ;;
        clean)       do_clean ;;
        all)         do_up; do_reconcile; do_logql; do_cardinality; do_clean ;;
        *) echo "可用: up | reconcile | logql | cardinality | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
