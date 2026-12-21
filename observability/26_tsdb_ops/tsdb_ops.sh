#!/usr/bin/env bash
# =============================================================================
# 26 · TSDB 运维深入 —— 主演示脚本
# 覆盖: 起栈 -> 磁盘模型(差分法测边际字节/样本, 两窗 ±30% 自洽)
#       -> 基数炸弹预案三件套(sample_limit 兜底 + 告警检出 + API 可视化) -> 清理
# 磁盘模型口径: 边际字节/样本 B = Δdu(数据目录) / Δtsdb_head_samples_appended_total
#   —— 差分消掉预分配/固定开销; 理论锚点 WAL≈16B/样本, block 压缩后 1-2B/样本
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROM="http://localhost:9091"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

q() { curl -sf -m 5 "$PROM/api/v1/query" --data-urlencode "query=$1" | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else '')"; }

head_series() { curl -sf -m 5 "$PROM/api/v1/status/tsdb" | python3 -c "
import json, sys
print(json.load(sys.stdin)['data']['headStats']['numSeries'])"; }

# 精确口径: headStats.numSeries 含自监控 self-metrics(~700 条), 断言只用 cards 序列数
cards_series() { q 'count({__name__=~"synth_card_.*"})'; }

du_kb() { docker exec 26_tsdb_ops-prometheus-1 du -s -k /prometheus 2>/dev/null | awk '{print $1}'; }

snapshot() { # snapshot -> "D_kb A_samples" (数据目录KB, 累计追加样本数)
    local d a
    d=$(du_kb)
    a=$(q 'prometheus_tsdb_head_samples_appended_total' | awk '{print int($1)}')
    echo "$d $a"
}

wait_up() {
    local i=0
    until [ "$(q 'up{job="cards"}')" = "1" ]; do
        i=$((i+1)); [ $i -ge 30 ] && { echo "    [!] cards 30s 未 up" >&2; exit 1; }
        sleep 1
    done
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (300 series 基线)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 "$PROM/-/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Prometheus 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    wait_up
    local cs; cs=$(cards_series)
    echo "    cards series: $cs (期望 300) | head 总数(含自监控): $(head_series)"
    [ "$cs" = "300" ] \
        && echo "    [ok] 基线规模正确" \
        || { echo "    [FAIL] 基线异常" >&2; return 1; }
}

# ----------------------------- 2. 磁盘模型(差分两窗 ±30%) -----------------------------
do_diskmodel() {
    step "diskmodel" "差分法测边际字节/样本 —— 两窗各 60s, 自洽 ±30%"
    note "窗口1: 采样…"
    local s1; s1=$(snapshot); sleep 60
    local s2; s2=$(snapshot); sleep 60
    local s3; s3=$(snapshot)
    python3 - "$s1" "$s2" "$s3" <<'PY' >&2
import sys
D1, A1 = map(int, sys.argv[1].split())
D2, A2 = map(int, sys.argv[2].split())
D3, A3 = map(int, sys.argv[3].split())
b1 = (D2 - D1) * 1024 / max(A2 - A1, 1)
b2 = (D3 - D2) * 1024 / max(A3 - A2, 1)
avg = (b1 + b2) / 2
drift = abs(b1 - b2) / avg * 100
print(f"    窗口1: ΔD={D2-D1}KB ΔS={A2-A1} -> {b1:.1f} B/样本")
print(f"    窗口2: ΔD={D3-D2}KB ΔS={A3-A2} -> {b2:.1f} B/样本")
print(f"    两窗漂移: {drift:.1f}% (期望 ≤30%)")
band = 5 <= avg <= 60
ok = drift <= 30 and band
print(f"    [ok] 磁盘模型自洽(边际 {avg:.1f} B/样本, 量级合理: WAL≈16, block 压缩 1-2)"
      if ok else "    [FAIL] 模型不自洽或量级异常")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 基数炸弹预案三件套 -----------------------------
do_bomb() {
    step "bomb" "基数炸弹 5000 series → sample_limit 拒抓(响亮失败三件套)"
    docker compose exec -T cards-exporter python -c \
        "import urllib.request as u; print(u.urlopen('http://localhost:9101/control?series=5000', timeout=3).read().decode())" \
        >/dev/null 2>&1 || curl -sf -m5 "http://localhost:9101/control?series=5000" >/dev/null

    # 预案一(兜底): target 被拒抓 —— up==0 且 lastError 含 sample limit
    local i=0 err=""
    while [ $i -lt 30 ]; do
        err=$(curl -sf -m5 "$PROM/api/v1/targets" | python3 -c "
import json, sys
ts = json.load(sys.stdin)['data']['activeTargets']
c = next((t for t in ts if t['labels'].get('job') == 'cards'), {})
print(f\"{c.get('health','')}|{c.get('lastError','')}\")")
        case "$err" in
            down*sample\ limit\ exceeded*) break ;;
        esac
        i=$((i+1)); sleep 2
    done
    echo "    target: $err"
    case "$err" in
        down*sample\ limit\ exceeded*) echo "    [ok] 预案一: sample_limit 整批拒抓, 炸弹未入库" ;;
        *) echo "    [FAIL] sample_limit 未拦截" >&2; return 1 ;;
    esac

    # 预案二(检出): CardsTargetDown 告警 firing
    i=0
    while [ $i -lt 30 ]; do
        local st
        st=$(curl -sf -m5 "$PROM/api/v1/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['alerts']
a = next((x for x in d if x['labels'].get('alertname') == 'CardsTargetDown'), None)
print(a['state'] if a else '')")
        [ "$st" = "firing" ] && break
        i=$((i+1)); sleep 2
    done
    [ "$st" = "firing" ] && echo "    [ok] 预案二: CardsTargetDown 已 firing" \
        || { echo "    [FAIL] 告警未触发" >&2; return 1; }

    # 预案三(可视): cards series 未爆(拒抓样本不入库) + tsdb status API 可查
    local cs; cs=$(cards_series)
    echo "    cards series: $cs (炸弹 5000 若入库会变 5000)"
    [ "$cs" = "300" ] && echo "    [ok] 预案三: 基数未爆炸, /api/v1/status/tsdb 可视" \
        || { echo "    [FAIL] 基数异常膨胀" >&2; return 1; }

    # 复原
    curl -sf -m5 "http://localhost:9101/control?series=300" >/dev/null
    i=0
    while [ $i -lt 30 ]; do
        [ "$(q 'up{job="cards"}')" = "1" ] && break
        i=$((i+1)); sleep 2
    done
    [ "$(q 'up{job="cards"}')" = "1" ] && echo "    [ok] 复原: 300 series 恢复抓取" \
        || { echo "    [FAIL] 未复原" >&2; return 1; }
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
        up)        do_up ;;
        diskmodel) do_diskmodel ;;
        bomb)      do_bomb ;;
        clean)     do_clean ;;
        all)       do_up; do_diskmodel; do_bomb; do_clean ;;
        *) echo "可用: up | diskmodel | bomb | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
