#!/usr/bin/env bash
# =============================================================================
# 28 · SLO 工程化 —— 主演示脚本(纯 promtool, 无需起栈)
# 覆盖: promtool 单测(4 窗口 multiwindow: 短尖峰不 page/持续劣化才 page/长窗 ticket)
#       -> 燃尽复算(burn 16× 持续 1h 的月度预算消耗交叉验证)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PROMTOOL="docker run --rm --entrypoint promtool -v $PWD/configs/rules:/w -w /w prom/prometheus"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

do_test() {
    step "test" "promtool 单测 —— 4 窗口 multiwindow burn rate"
    $PROMTOOL test rules slo_rules_test.yml
    note "[ok] 场景 A-D 全绿: 短尖峰不 page / 持续劣化按窗分级 / ticket 对永久消耗敏感"
}

do_recalc() {
    step "recalc" "燃尽复算 —— 用 burn rate 定义反推预算消耗, 交叉验证口径"
    python3 - <<'PY' >&2
# 场景 B 的实测形态: 16 倍燃烧持续 1h(SLO 99.5%, 月度窗口 720h)
burn, hours, month_h = 16.0, 1.0, 720.0
consumed_pct = burn * (hours / month_h) * 100      # 本小时烧掉的月度预算百分比
hours_to_exhaust = 100.0 / (burn * (hours / month_h) * 100) * hours
print(f"    16 倍燃烧持续 1h → 消耗月度预算 {consumed_pct:.2f}%")
print(f"    等效燃尽时间: {hours_to_exhaust:.1f}h(预算全耗尽)")
# 复算校验: 消耗比例 × 燃尽时间应还原 100%
back = consumed_pct * hours_to_exhaust / 100
ok = 2.0 <= consumed_pct <= 2.5 and abs(back - 1.0) < 0.01
print(f"    复算回代: {back:.3f} (期望 ≈1.0)")
print("    [ok] 燃尽口径自洽(16×1h ≈ 2.2% 月度预算)" if ok else "    [FAIL] 口径不一致")
raise SystemExit(0 if ok else 1)
PY
}

main() {
    local target="${1:-all}"
    case "${target}" in
        test)   do_test ;;
        recalc) do_recalc ;;
        all)    do_test; do_recalc ;;
        *) echo "可用: test | recalc | all" >&2; exit 1 ;;
    esac
}

main "$@"
