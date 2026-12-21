#!/usr/bin/env bash
# =============================================================================
# 11 · Alertmanager 路由、抑制与静默 —— 主演示脚本
# 覆盖: route 树分发(3/3) -> 分组合并(5→1) -> 抑制规则(critical 压 warning)
#       -> 静默(silence API) -> 清理
# 用法: ./alert_routing.sh [step]
#   不带参数则依次执行全部步骤; 传 step 名(如 silence)只执行该步骤
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

AM="http://localhost:9093"
MOCK="http://localhost:9094"
DATA="data/notifications.jsonl"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

am_api() { curl -sf -m 5 "$AM$1" "${@:2}"; }

mock_reset() { curl -sf -m 5 "$MOCK/reset" >/dev/null; }

clear_silences() { # 残留 silence 会把同名告警压成 suppressed, 污染后续断言 —— 每步开始清掉
    local ids
    ids=$(am_api "/api/v2/silences" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if isinstance(d, dict): d = d.get('data', [])
print(' '.join(s['id'] for s in d if s['status']['state'] != 'expired'))")
    for id in $ids; do curl -sf -m 5 -X DELETE "$AM/api/v2/silence/$id" >/dev/null || true; done
}


# 读取 mock 记录: 每行一个通知批次(JSON 数组), 供 jq/python 断言
mock_lines() {
    if [ -f "$DATA" ]; then wc -l < "$DATA" | tr -d ' '; else echo 0; fi
}

notify() { # notify <alertname> <severity> <team> [instance]
    local alert
    alert=$(cat <<EOF
[{"labels":{"alertname":"$1","severity":"$2","team":"$3","instance":"${4:-lab-test}"}}]
EOF
)
    curl -sf -m 5 -X POST -H "Content-Type: application/json" \
        -d "$alert" "$AM/api/v2/alerts" >/dev/null
}

resolve() { # resolve <alertname> <severity> <team> [instance]
    # 用过去时间戳的 endsAt 重发同名告警 → AM 标记 resolved。
    # 否则上一轮的告警永远 firing, repeat_interval (1h) 内同名不重发, 断言拿不到新通知
    local alert
    alert=$(cat <<EOF
[{"labels":{"alertname":"$1","severity":"$2","team":"$3","instance":"${4:-lab-test}"},"endsAt":"1970-01-01T00:00:00.000Z"}]
EOF
)
    curl -sf -m 5 -X POST -H "Content-Type: application/json" \
        -d "$alert" "$AM/api/v2/alerts" >/dev/null
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (alertmanager + webhook mock receiver)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 "$AM/api/v2/status" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] Alertmanager 30s 未就绪" >&2; exit 1; }
        sleep 1
    done
    mock_reset
    clear_silences
    note "Alertmanager 就绪, mock receiver 已重置"
}

# ----------------------------- 2. 路由树分发 (3/3) -----------------------------
do_route() {
    step "route" "注入三种 severity/team 的告警, 断言按路由树分发 3/3"
    clear_silences
    resolve DiskFull critical db db-01; resolve SlowQuery warning app app-01; resolve Heartbeat info ops inst-99
    sleep 1
    mock_reset
    notify DiskFull critical db db-01        # → critical-db (severity+team 双匹配)
    notify SlowQuery warning app app-01      # → app-warnings
    notify Heartbeat info ops inst-99        # → default-log (兜底)
    sleep 3   # group_wait 1s + 抓取/投递余量

    local got
    got=$(python3 - <<'PY'
import json
recvs = {}
for line in open("data/notifications.jsonl"):
    n = json.loads(line)   # webhook 载荷: {receiver, alerts:[...], ...}
    recvs[n["receiver"]] = recvs.get(n["receiver"], 0) + len(n.get("alerts", []))
print(len([r for r in recvs if r in ("critical-db", "app-warnings", "default-log")]))
PY
)
    echo "    命中预期 receiver: $got/3"
    [ "$got" = 3 ] && echo "    [ok] 路由树分发 3/3" || { echo "    [FAIL]" >&2; return 1; }
}

# ----------------------------- 3. 分组合并 (5→1) -----------------------------
do_group() {
    step "group" "同组 5 条并发告警 (同 alertname/team, 不同 instance) → 合并 1 次通知"
    for i in 1 2 3 4 5; do resolve QueueStall warning app "node-$i"; done
    sleep 1
    mock_reset
    for i in 1 2 3 4 5; do
        notify QueueStall warning app "node-$i"
    done
    sleep 3

    # 断言: mock 里 QueueStall 的通知批次数 == 1, 且该批内含 5 条告警
    local batches alerts
    read -r batches alerts <<<"$(python3 - <<'PY'
import json
batches, alerts = 0, 0
for line in open("data/notifications.jsonl"):
    n = json.loads(line)   # 通知对象: receiver 在批次层, alerts 是数组
    if any(a["labels"]["alertname"] == "QueueStall" for a in n.get("alerts", [])):
        batches += 1
        alerts += len(n.get("alerts", []))
print(batches, alerts)
PY
)"
    echo "    QueueStall 通知批次: $batches (期望 1) | 批内告警数: $alerts (期望 5)"
    [ "$batches" = 1 ] && [ "$alerts" = 5 ] \
        && echo "    [ok] 分组合并 5→1" \
        || { echo "    [FAIL]" >&2; return 1; }
}

# ----------------------------- 4. 抑制规则 (critical 压 warning) -----------------------------
do_inhibit() {
    step "inhibit" "DB 宕机 critical 自动抑制同 instance 的派生 warning"
    resolve DBDown critical db db-01; resolve DBSlowQuery warning db db-01
    sleep 1
    mock_reset
    notify DBDown critical db db-01          # 源告警: critical 先在场
    sleep 2                                   # 等 critical 进入 active
    notify DBSlowQuery warning db db-01       # 同 instance 的 warning → 应被抑制
    sleep 3

    # 断言 ①: API 里 warning 处于 suppressed (inhibitedBy 指向 critical 指纹)
    local inh
    inh=$(am_api "/api/v2/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if isinstance(d, dict): d = d.get('data', [])
w = [a for a in d if a['labels'].get('alertname') == 'DBSlowQuery']
print(1 if w and w[0]['status']['state'] == 'suppressed' and w[0]['status'].get('inhibitedBy') else 0)")
    echo "    API: DBSlowQuery suppressed+inhibitedBy → $inh"
    [ "$inh" = 1 ] && echo "    [ok] 抑制生效" || { echo "    [FAIL] 未抑制" >&2; return 1; }

    # 断言 ②: mock 里没有 DBSlowQuery 的通知行 (被压掉的告警不进通知)
    local leaked
    leaked=$(grep -c "DBSlowQuery" "$DATA" || true)
    echo "    DBSlowQuery 通知行数: $leaked (期望 0)"
    [ "$leaked" = 0 ] && echo "    [ok] 被抑制的告警未进通知" || { echo "    [FAIL] 泄漏到通知" >&2; return 1; }
}

# ----------------------------- 5. 静默 (silence API) -----------------------------
do_silence() {
    # ⚠️ 用全新 alertname（SilenceDemo）：Heartbeat 已在 route 段进过 default-log 的
    # 分组记忆，1h repeat_interval 内重发同指纹不投递——对照组会失效（before=0）。
    step "silence" "建 silence → 该告警不再出通知, 且 API 可查"
    clear_silences
    resolve SilenceDemo info ops inst-77
    sleep 1
    mock_reset
    notify SilenceDemo info ops inst-77
    sleep 3
    local before
    before=$(grep -c "SilenceDemo" "$DATA" || true)
    echo "    静默前 SilenceDemo 通知: $before (期望 ≥1, 无静默时应能收到)"
    [ "$before" -ge 1 ] || { echo "    [FAIL] 静默前未收到通知——对照组失效" >&2; return 1; }

    # 建 silence: 匹配 SilenceDemo, 1 小时后过期 (am 要求 startsAt 与 endsAt 都给)
    local starts ends
    starts=$(python3 -c "import datetime; print(datetime.datetime.now(datetime.timezone.utc).isoformat())")
    ends=$(python3 -c "import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)).isoformat())")
    curl -sf -m 5 -X POST -H "Content-Type: application/json" \
        -d "{\"matchers\":[{\"name\":\"alertname\",\"value\":\"SilenceDemo\",\"isRegex\":false}],\"startsAt\":\"$starts\",\"endsAt\":\"$ends\",\"createdBy\":\"lab\",\"comment\":\"教学静默\"}" \
        "$AM/api/v2/silences" >/dev/null

    mock_reset
    notify SilenceDemo info ops inst-77      # 同名告警再来 → silence 吃掉
    sleep 3
    local after
    after=$(grep -c "SilenceDemo" "$DATA" || true)
    echo "    静默后 SilenceDemo 通知: $after (期望 0)"
    [ "$after" = 0 ] || { echo "    [FAIL] silence 未生效" >&2; return 1; }

    # API 可查: silence 列表里有这条 active 的静默
    local found
    found=$(am_api "/api/v2/silences" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if isinstance(d, dict): d = d.get('data', [])
print(1 if any(s['status']['state'] == 'active' and s['comment'] == '教学静默' for s in d) else 0)")
    echo "    silence API 可查: $found"
    [ "$found" = 1 ] && echo "    [ok] 静默生效且可查" || { echo "    [FAIL]" >&2; return 1; }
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
        up)      do_up ;;
        route)   do_route ;;
        group)   do_group ;;
        inhibit) do_inhibit ;;
        silence) do_silence ;;
        clean)   do_clean ;;
        all)     do_up; do_route; do_group; do_inhibit; do_silence; do_clean ;;
        *) echo "可用: up | route | group | inhibit | silence | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
