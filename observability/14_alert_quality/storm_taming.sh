#!/usr/bin/env bash
# =============================================================================
# 14 · 告警质量治理 —— 主演示脚本
# 覆盖: 起栈(20 target) -> 风暴(停5个, group_by:[] → 5封独立通知)
#       -> 收口(切 group_by:[alertname] + restart AM → 1 封合并通知)
#       -> 告警质量 5 问 checklist -> 清理
#
# ⚠️ 确定性设计（踩坑换来的四件套）：
#   1. AM restart 而非 reload —— nflog(分组已通知记忆)在内存里，reload 保留，
#      同名分组 1h repeat_interval 内不重发，收口断言会拿到 0 批
#   2. AM 就绪后缓冲期 —— 启动后 ~1s 内到达的告警会丢 firing flush（实验13）
#   3. 到达驱动门控 wait_active —— 网络抖动让 POST 分批迟到，渐进 flush(1→3→6)
#      是分组正确语义；门控"全部进组"后再 reset，把渐进批次隔离在断言窗口外
#   4. 第 7 个 target 的强制 flush —— 新告警 join 绕过 repeat_interval，
#      且该 flush 必含组内全部成员 → 断言恒为 1 批 × 7 条
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

AM="http://localhost:9093"
PROM="http://localhost:9091"
MOCK="http://localhost:9094"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

mock_reset() { curl -sf -m 5 "$MOCK/reset" >/dev/null; }

am_active() { # AM 里 TargetDown 的 active 数
    curl -sf -m 5 "$AM/api/v2/alerts" | python3 -c "
import json, sys
d = json.load(sys.stdin)
if isinstance(d, dict): d = d.get('data', d)
if isinstance(d, dict): d = d.get('alerts', [])
print(sum(1 for a in d
          if a['labels'].get('alertname') == 'TargetDown'
          and a['status']['state'] == 'active'))"
}

wait_active() { # wait_active <期望条数> <超时s>
    local want="$1" timeout="$2" i=0 got
    while true; do
        got=$(am_active)
        [ "$got" = "$want" ] && return 0
        i=$((i+2)); [ $i -ge "$timeout" ] && {
            echo "    [FAIL] AM 里 TargetDown active=$got (期望 $want) 超时" >&2; return 1; }
        sleep 2
    done
}

assert_batches() { # assert_batches <标签> <期望批次> <期望批内告警总数>
    python3 - "$1" "$2" "$3" <<'PY' >&2
import json, sys
label, want_b, want_a = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
batches, alerts = 0, 0
try:
    for line in open("data/notifications.jsonl"):
        n = json.loads(line)
        if any(a["labels"].get("alertname") == "TargetDown" for a in n.get("alerts", [])):
            batches += 1
            alerts += len(n.get("alerts", []))
except FileNotFoundError:
    pass
print(f"    {label}: 通知批次={batches} (期望 {want_b}) | 告警总数={alerts} (期望 {want_a})")
ok = batches == want_b and alerts == want_a
print("    [ok]" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (20 个 nginx target + prometheus + am + mock)"
    cp configs/am/alertmanager-bad.yml configs/am/alertmanager.yml   # 自愈: 上轮 regroup 可能留下 good 配置
    docker compose up -d 2>&1 | tail -2
    docker compose restart alertmanager >/dev/null 2>&1   # AM 只在启动时读配置: 已运行则强制按 bad 配置重启(顺带清 nflog)
    local i=0
    for svc in "$AM/-/ready" "$PROM/-/ready" "$MOCK/dump"; do
        i=0
        until curl -sf -m 3 "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    # 等全部 20 个 target 抓取成功
    i=0
    until [ "$(curl -sf -m 5 "$PROM/api/v1/query" --data-urlencode \
        'query=count(up{job="storm-targets"} == 1)' | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1].split('.')[0] if r else 0)")" = "20" ]; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] 60s 内 20 个 target 未全部 up" >&2; exit 1; }
        sleep 2
    done
    sleep 10   # AM 调度器 settle（实验13 教训: 启动后立即到达的告警会丢 firing flush）
    note "20/20 target 就绪, AM 调度器已 settle"
}

# ----------------------------- 2. 风暴 (bad: 不分组) -----------------------------
do_storm() {
    step "storm" "停 5 个 target → 5 条 TargetDown → group_by:[] → 5 封独立通知"
    mock_reset
    docker compose stop nginx-1 nginx-2 nginx-3 nginx-4 nginx-5 >/dev/null 2>&1
    wait_active 5 90
    sleep 5   # flush: group_wait 1s + group_interval 2s 余量
    assert_batches "风暴模式(group_by: [])" 5 5
    note "5 条告警 = 5 封独立通知 —— 值班群被刷屏, 这就是要治理的风暴"
}

# ----------------------------- 3. 收口 (good: 按 alertname 合并) -----------------------------
do_regroup() {
    # ⚠️ 确定性设计（到达驱动门控）: 网络抖动下 Prometheus→AM 的 POST 会分批迟到，
    # 每次新到达都触发"渐进更新 flush"（1→3→6 是分组的正确语义）。因此：
    #   6 个故障先停好 → AM 干净启动 → wait_active 6 门控"全部进组"（期间的渐进
    #   flush 全部落在随后被清掉的窗口里）→ mock_reset → 停第 7 个 target 触发
    #   "新告警 join 强制 flush"——该 flush 必然包含组内全部成员，恒为 1 批 × 7 条。
    step "regroup" "切 group_by:[alertname] → 7 条告警合并 1 封完整通知"
    cp configs/am/alertmanager-good.yml configs/am/alertmanager.yml
    docker compose stop alertmanager >/dev/null 2>&1
    docker compose stop nginx-6 >/dev/null 2>&1   # 第 6 个故障先在场
    mock_reset
    docker compose start alertmanager >/dev/null 2>&1
    local i=0
    until curl -sf -m 3 "$AM/-/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] AM 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    sleep 5    # 启动竞态缓冲(实验13): 等"启动后1s内"的危险窗口过去
    wait_active 6 90        # 门控: 6 条全部进组(期间的渐进 flush 都会被下面 reset 清掉)
    mock_reset

    docker compose stop nginx-7 >/dev/null 2>&1   # 新告警 join → 绕过 repeat 强制 flush
    wait_active 7 60
    sleep 6
    assert_batches "收口模式(group_by: [alertname])" 1 7
    note "7 条告警合并成 1 封 —— 同样的故障, 值班只收到一条完整通知"
}

# ----------------------------- 4. 告警质量 5 问 -----------------------------
do_checklist() {
    step "checklist" "告警质量 5 问 —— 每条告警上线前逐条过"
    cat <<'EOF'
    [1] 能行动吗？      收到告警的人当下有明确的动作可做；否则降级为仪表盘/工单
    [2] 有 runbook 吗？ annotations.runbook_url 可达且步骤可执行；无 runbook 不上 page
    [3] 症状还是原因？  对用户可见的症状才 page（5xx率/延迟/不可用）；原因类（连接池满）
                        降级为 info 并用 inhibit_rules 挂到症状下
    [4] 阈值有依据吗？  能写出"为什么是这个数"——从 SLO/容量推导，不是拍脑袋
    [5] 通知收口了吗？  分组(group_by)/抑制(inhibit)/静默(silence)三层过后，
                        风暴时值班收到的通知数有上限——本实验实测 7→1
EOF
    note "本实验的 TargetDown 通过了 5 问: 可行动(重启/扩容)、有 runbook、症状类、
          阈值=0(不可用无依据争议)、收口已实测"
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
        storm)     do_storm ;;
        regroup)   do_regroup ;;
        checklist) do_checklist ;;
        clean)     do_clean ;;
        all)       do_up; do_storm; do_regroup; do_checklist; do_clean ;;
        *) echo "可用: up | storm | regroup | checklist | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
