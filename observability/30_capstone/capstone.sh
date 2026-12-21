#!/usr/bin/env bash
# =============================================================================
# 30 · 终极串联 —— 主演示脚本(镜像全本地, 单命令交付)
# 覆盖: 起栈 → 六场景演练(宕机/劣化/消失/慢抓取/基数炸弹/风暴降噪) → MTTD 报告落盘
# 计时锚点: t0 注入完成 → t1 AM startsAt(检出); 风暴场景计量 MTTN(通知合并)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROM="http://localhost:9091"
AM="http://localhost:9093"
MOCK="http://localhost:9094"
EXP="http://localhost:9101"
OUT="data/capstone_report.json"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

mock_reset() { curl -sf -m 5 "$MOCK/reset" >/dev/null; }
now_epoch() { python3 -c "import time; print(f'{time.time():.3f}')"; }

am_starts_at() { # am_starts_at <alertname> -> epoch / 空
    curl -sf -m 5 "$AM/api/v2/alerts" | python3 -c "
import json, sys
from datetime import datetime
name = '$1'
d = json.load(sys.stdin)
if isinstance(d, dict): d = d.get('data', d)
if isinstance(d, dict): d = d.get('alerts', [])
a = next((x for x in d if x['labels'].get('alertname') == name), None)
if a:
    s = a['startsAt'].replace('Z', '+00:00')
    print(f'{datetime.fromisoformat(s).timestamp():.3f}')"
}

wait_am_seen() {
    local name="$1" timeout="$2" i=0 out
    while true; do
        out=$(am_starts_at "$name")
        [ -n "$out" ] && { echo "$out"; return 0; }
        i=$((i+1)); [ $i -ge "$timeout" ] && { echo "    [FAIL] ${name} ${timeout}s 未检出" >&2; return 1; }
        sleep 1
    done
}

record() { # record <场景> <alertname> <t0> <t1> <指标名: mttd|mttn>
    echo "{\"scenario\":\"$1\",\"alert\":\"$2\",\"injected_at\":$3,\"detected_at\":$4,\"latency_s\":$5,\"metric\":\"$6\"}" >> "$RECORDS"
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "一键交付: compose 起全链路栈"
    rm -f data/chain_records.jsonl "$OUT"
    RECORDS="data/chain_records.jsonl"
    docker compose up -d 2>&1 | tail -2
    local i=0
    for svc in "$PROM/-/ready" "$AM/-/ready" "$MOCK/dump"; do
        i=0
        until curl -sf -m 3 "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -ge 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    sleep 10   # AM 调度器 settle(实验13 教训)
    note "全链路就绪(prom 抓取 + AM 路由 + mock 计时)"
}

# ----------------------------- 2. 六场景演练 -----------------------------
do_drill() {
    step "drill" "六场景依次注入(每场景独立 alertname, 互不污染)"

    mock_reset
    # ── 1 宕机: 停 synth ──
    local t0 t1
    t0=$(now_epoch)
    docker compose stop synth >/dev/null 2>&1
    t0=$(now_epoch)
    t1=$(wait_am_seen SynthTargetDown 60)
    python3 -c "print(f'    1 宕机:    MTTD={$t1-$t0:.1f}s')"
    record "宕机" SynthTargetDown "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttd
    docker compose start synth >/dev/null 2>&1
    sleep 20   # 等恢复 + 告警 resolve, 不污染下轮

    # ── 2 劣化 ──
    curl -sf -m5 "$EXP/control?ratio=0.9" >/dev/null
    t0=$(now_epoch)
    t1=$(wait_am_seen SynthErrorRatioHigh 60)
    python3 -c "print(f'    2 劣化:    MTTD={$t1-$t0:.1f}s')"
    record "劣化" SynthErrorRatioHigh "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttd
    curl -sf -m5 "$EXP/control?ratio=0.05" >/dev/null
    sleep 20

    # ── 3 消失 ──
    curl -sf -m5 "$EXP/control?missing=on" >/dev/null
    t0=$(now_epoch)
    t1=$(wait_am_seen SynthMetricMissing 60)
    python3 -c "print(f'    3 消失:    MTTD={$t1-$t0:.1f}s')"
    record "消失" SynthMetricMissing "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttd
    curl -sf -m5 "$EXP/control?missing=off" >/dev/null
    sleep 20

    # ── 4 慢抓取 ──
    curl -sf -m5 "$EXP/control?delay=on" >/dev/null
    t0=$(now_epoch)
    t1=$(wait_am_seen SynthScrapeSlow 60)
    python3 -c "print(f'    4 慢抓取:  MTTD={$t1-$t0:.1f}s')"
    record "慢抓取" SynthScrapeSlow "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttd
    curl -sf -m5 "$EXP/control?delay=off" >/dev/null
    sleep 20

    # ── 5 基数炸弹: series 5000 > sample_limit 2000 → 拒抓 → TargetDown ──
    curl -sf -m5 "$EXP/control?series=5000" >/dev/null
    t0=$(now_epoch)
    t1=$(wait_am_seen SynthTargetDown 60)
    python3 -c "print(f'    5 炸弹:    MTTD={$t1-$t0:.1f}s')"
    record "基数炸弹" SynthTargetDown "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttd
    curl -sf -m5 "$EXP/control?series=50" >/dev/null
    sleep 20

    # ── 6 风暴降噪: API 注入 5 条同名告警 → 合并 1 批通知(MTTN) ──
    mock_reset
    t0=$(now_epoch)
    local i
    for i in 1 2 3 4 5; do
        curl -sf -m5 -X POST -H "Content-Type: application/json" -d \
            "[{\"labels\":{\"alertname\":\"StormDemo\",\"severity\":\"critical\",\"team\":\"pyshop\",\"instance\":\"node-$i\"},\"annotations\":{\"summary\":\"风暴演练\"}}]" \
            "$AM/api/v2/alerts" >/dev/null
    done
    t1=$(now_epoch)
    local got=0
    i=0
    while [ $i -lt 20 ]; do
        got=$(python3 -c "
import json
try:
    n = sum(1 for line in open('data/notifications.jsonl') if 'StormDemo' in line)
    print(n)
except FileNotFoundError:
    print(0)")
        [ "$got" -ge 1 ] && break
        i=$((i+1)); sleep 2
    done
    t1=$(now_epoch)
    python3 -c "print(f'    6 风暴降噪: MTTN={$t1-$t0:.1f}s (5→1 批次)')"
    record "风暴降噪" StormDemo "$t0" "$t1" "$(python3 -c "print(f'{$t1-$t0:.1f}')")" mttn
    [ "$got" -ge 1 ] && echo "    [ok] 风暴合并通知落地" || { echo "    [FAIL] 风暴通知未落地" >&2; return 1; }

    note "六场景演练完成"
}

# ----------------------------- 3. MTTD 报告 -----------------------------
do_report() {
    step "report" "MTTD/MTTN 报告 → data/capstone_report.json"
    python3 - "$RECORDS" "$OUT" <<'PY' >&2
import json, sys
from datetime import datetime, timezone
recs = [json.loads(l) for l in open(sys.argv[1])]
mttd = [r["latency_s"] for r in recs if r["metric"] == "mttd"]
out = {
    "measured_at": datetime.now(timezone.utc).isoformat(),
    "chain": recs,
    "mttd_avg_s": round(sum(mttd) / max(len(mttd), 1), 1),
}
json.dump(out, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
print(f"    {'场景':<8} {'告警':<22} {'延迟(s)':>8}")
for r in recs:
    print(f"    {r['scenario']:<8} {r['alert']:<22} {r['latency_s']:>8}")
print(f"    MTTD 均值: {out['mttd_avg_s']}s (5 类故障检出)")
print(f"    [ok] 报告已落盘 {sys.argv[2]}" if len(recs) == 6 else "    [FAIL] 场景不足 6 条")
raise SystemExit(0 if len(recs) == 6 else 1)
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
        up)     do_up ;;
        drill)  do_drill ;;
        report) do_report ;;
        clean)  do_clean ;;
        all)    do_up; do_drill; do_report; do_clean ;;
        *) echo "可用: up | drill | report | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
