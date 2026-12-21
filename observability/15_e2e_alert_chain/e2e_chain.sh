#!/usr/bin/env bash
# =============================================================================
# 15 · 端到端告警链路 —— 主演示脚本
# 覆盖: 起栈 -> 三类故障依次注入(宕机/指标劣化/指标消失) -> 全链路计时落盘
#       (MTTD=注入→检出, MTTN=检出→通知落地) -> 清理
# 计时锚点:
#   t0 = 故障注入完成时刻(脚本 date)
#   t1 = AM /api/v2/alerts 的 startsAt = Prometheus 侧条件首次满足(检出)
#   t2 = mock 通知批次的 received_at = 通知落地
#   MTTD = t1-t0 (抓取+评估延迟)   MTTN = t2-t1 (for 窗口+POST+分组投递)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROM="http://localhost:9091"
AM="http://localhost:9093"
MOCK="http://localhost:9094"
EXP="http://localhost:9101"
RECORDS="data/chain_records.jsonl"
OUT="data/mttd_mttn.json"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

mock_reset() { curl -sf -m 5 "$MOCK/reset" >/dev/null; }

now_epoch() { python3 -c "import time; print(f'{time.time():.3f}')"; }

am_starts_at() { # 输出指定 alertname 的 startsAt(epoch 秒); 未检出输出空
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

wait_am_seen() { # wait_am_seen <alertname> <timeout_s> -> 输出 startsAt epoch
    local name="$1" timeout="$2" i=0 out
    while true; do
        out=$(am_starts_at "$name")
        [ -n "$out" ] && { echo "$out"; return 0; }
        i=$((i+1)); [ $i -ge "$timeout" ] && { echo "    [FAIL] ${name} ${timeout}s 内未检出" >&2; return 1; }
        sleep 1
    done
}

mock_received_at() { # 输出指定 alertname 首个通知批次的 received_at; 无则空
    python3 -c "
import json
try:
    for line in open('data/notifications.jsonl'):
        n = json.loads(line)
        if any(a['labels'].get('alertname') == '$1' for a in n.get('alerts', [])):
            print(f\"{n['received_at']:.3f}\")
            break
except FileNotFoundError:
    pass"
}

wait_mock_seen() { # wait_mock_seen <alertname> <timeout_s> -> 输出 received_at epoch
    local name="$1" timeout="$2" i=0 out
    while true; do
        out=$(mock_received_at "$name")
        [ -n "$out" ] && { echo "$out"; return 0; }
        i=$((i+1)); [ $i -ge "$timeout" ] && { echo "    [FAIL] ${name} 通知 ${timeout}s 未落地" >&2; return 1; }
        sleep 1
    done
}

measure() { # measure <fault名> <alertname> <注入命令...> —— 注入/计时/断言/记档
    local fault="$1" alertname="$2"; shift 2
    mock_reset
    "$@" >/dev/null 2>&1                 # 注入
    local t0 t1 t2 mttd mttn
    t0=$(now_epoch)
    t1=$(wait_am_seen "$alertname" 60)
    t2=$(wait_mock_seen "$alertname" 60)
    mttd=$(python3 -c "print(f'{$t1-$t0:.1f}')")
    mttn=$(python3 -c "print(f'{$t2-$t1:.1f}')")
    echo "    ${fault}: MTTD=${mttd}s MTTN=${mttn}s (alertname=${alertname})"
    # ⚠️ 实测语义(P3.15+AM0.27): Prometheus 在 pending 期间就把告警 POST 给 AM,
    # AM 收到即投递 —— MTTN ≈ group_wait(1s)+投递余量, **通知不等 for 窗口**;
    # for 只影响 Prometheus 侧状态机。MTTD 含 scrape+eval+轮询粒度。
    python3 -c "
mttd, mttn = $mttd, $mttn
ok = 5 <= mttd <= 25 and 0.5 <= mttn <= 10
print('    [ok] 全链路贯通, 计时在界内' if ok else '    [FAIL] 计时越界(期望 MTTD∈[5,25] MTTN∈[0.5,10])')
raise SystemExit(0 if ok else 1)" >&2
    echo "{\"fault\":\"${fault}\",\"alertname\":\"${alertname}\",\"injected_at\":${t0},\"detected_at\":${t1},\"notified_at\":${t2},\"mttd_s\":${mttd},\"mttn_s\":${mttn}}" >> "$RECORDS"
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (synth-exporter + prometheus + am + mock)"
    rm -f "$RECORDS" "$OUT"
    docker compose up -d 2>&1 | tail -2
    local i=0
    for svc in "$PROM/-/ready" "$AM/-/ready" "$MOCK/dump"; do
        i=0
        until curl -sf -m 3 "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    i=0
    until [ "$(curl -sf -m 5 "$PROM/api/v1/query" --data-urlencode \
        'query=up{job="synth"}' | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1].split('.')[0] if r else 0)")" = "1" ]; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] synth target 30s 未 up" >&2; exit 1; }
        sleep 1
    done
    sleep 8   # AM 调度器 settle(实验13: 启动后 ~1s 内到达的告警会丢 firing flush)
    note "栈就绪, synth target 抓取正常, AM 已 settle"
}

# ----------------------------- 2. 三类故障全链路计时 -----------------------------
do_chain() {
    step "chain" "三类故障依次注入: 指标劣化 / 指标消失 / target 宕机"

    # fault1 指标劣化: synth_error_ratio 0.0 -> 0.9 (阈值 0.5)
    measure "指标劣化" SynthErrorRatioHigh curl -sf -m5 "$EXP/control?fault=1&state=on"
    curl -sf -m5 "$EXP/control?fault=1&state=off" >/dev/null   # 恢复

    # fault3 指标消失: synth_metric 停止输出 (absent 哨兵)
    measure "指标消失" SynthMetricMissing curl -sf -m5 "$EXP/control?fault=3&state=on"
    curl -sf -m5 "$EXP/control?fault=3&state=off" >/dev/null   # 恢复

    # fault2 target 宕机: up==0 (停容器)
    measure "target宕机" SynthTargetDown docker compose stop synth-exporter
    docker compose start synth-exporter >/dev/null 2>&1        # 恢复现场

    note "三类故障全链路贯通"
}

# ----------------------------- 3. 汇总落盘 -----------------------------
do_report() {
    step "report" "计时汇总 → data/mttd_mttn.json"
    python3 - "$RECORDS" "$OUT" <<'PY' >&2
import json, sys
from datetime import datetime, timezone
recs = [json.loads(l) for l in open(sys.argv[1])]
mttd = [r["mttd_s"] for r in recs]
mttn = [r["mttn_s"] for r in recs]
out = {
    "measured_at": datetime.now(timezone.utc).isoformat(),
    "chain": recs,
    "mttd_avg_s": round(sum(mttd) / len(mttd), 1),
    "mttn_avg_s": round(sum(mttn) / len(mttn), 1),
}
json.dump(out, open(sys.argv[2], "w"), ensure_ascii=False, indent=2)
print(f"    {'故障':<10} {'MTTD(s)':>8} {'MTTN(s)':>8}")
for r in recs:
    print(f"    {r['fault']:<10} {r['mttd_s']:>8} {r['mttn_s']:>8}")
print(f"    {'均值':<10} {out['mttd_avg_s']:>8} {out['mttn_avg_s']:>8}")
print(f"    [ok] 已落盘 {sys.argv[2]} (3 类故障, 全链路计时)" if len(recs) == 3 else "    [FAIL] 记录不足 3 条")
raise SystemExit(0 if len(recs) == 3 else 1)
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
        chain)  do_chain ;;
        report) do_report ;;
        clean)  do_clean ;;
        all)    do_up; do_chain; do_report; do_clean ;;
        *) echo "可用: up | chain | report | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
