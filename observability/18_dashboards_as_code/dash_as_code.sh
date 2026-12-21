#!/usr/bin/env bash
# =============================================================================
# 18 · 面板即代码 —— 主演示脚本
# 覆盖: 起栈 -> 重建一致性(provisioning 哈希不变) -> UI 漂移(API 改仪表盘)
#       -> 漂移回归(删卷重建后回到代码态) -> 清理
# 核心命题: 仪表盘是代码不是状态 —— UI 上的一切改动都会被 provisioning 修复
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

GF="http://localhost:3000"
AUTH="admin:admin"
DASH_UID="pyshop-panels"
HASH1_FILE="data/hash_boot.txt"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# 仪表盘 API JSON 的规范化哈希(排序键后 sha256 —— 与 JSON 键序无关)
dash_hash() { python3 - "$DASH_UID" <<'PY'
import hashlib, json, sys, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()
req = urllib.request.Request(
    f"http://localhost:3000/api/dashboards/uid/{sys.argv[1]}",
    headers={"Authorization": f"Basic {auth}"})
d = json.load(urllib.request.urlopen(req))["dashboard"]
canon = json.dumps(d, sort_keys=True, ensure_ascii=False)
print(hashlib.sha256(canon.encode()).hexdigest()[:16])
PY
}

wait_dash() {
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/dashboards/uid/$DASH_UID" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] 仪表盘 60s 未加载" >&2; exit 1; }
        sleep 1
    done
}

# ----------------------------- 1. 起栈(首次) -----------------------------
do_up() {
    step "up" "首次起栈 —— provisioning 加载仪表盘, 记录基准哈希"
    rm -rf data; mkdir -p data
    docker compose up -d --build 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    wait_dash
    local h; h=$(dash_hash)
    echo "$h" > "$HASH1_FILE"
    note "基准哈希(首次启动): $h"
}

# ----------------------------- 2. 重建一致性 -----------------------------
do_rebuild() {
    step "rebuild" "整栈 down + 删卷 + 重建 —— 哈希必须不变"
    local h1; h1=$(cat "$HASH1_FILE")
    docker compose down -v --remove-orphans >/dev/null 2>&1
    docker volume prune -f --filter "label=com.docker.compose.project" >/dev/null 2>&1 || true
    docker compose up -d >/dev/null 2>&1
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 重建后 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    wait_dash
    local h2; h2=$(dash_hash)
    echo "    首次启动: $h1 | 删卷重建: $h2"
    [ "$h1" = "$h2" ] && echo "    [ok] provisioning 幂等 —— 仪表盘是代码, 与启动次数无关" \
        || { echo "    [FAIL] 重建后哈希漂移——provisioning 不可复现" >&2; return 1; }
}

# ----------------------------- 3. 漂移语义(UI 态) -----------------------------
do_drift() {
    # ⚠️ 实测: provisioned 仪表盘被 Grafana 原生保护 —— API 保存直接 400
    # (ProvisionedDashboardGuard)。所以"漂移"的真实形态是 UI/API 手建的仪表盘:
    # 它们活在 grafana 数据卷里, 删卷即逝 —— 与代码态形成生死对照。
    step "drift" "provisioned 保护断言(400) + 建 UI 态仪表盘(对照物)"
    python3 - <<'PY' >&2
import json, sys, urllib.request, urllib.error, base64
auth = base64.b64encode(b"admin:admin").decode()
H = {"Authorization": f"Basic {auth}", "Content-Type": "application/json"}

# ① 改 provisioned 仪表盘 —— 期望被 400 拒绝
try:
    req = urllib.request.Request(
        "http://localhost:3000/api/dashboards/uid/pyshop-panels",
        headers={"Authorization": f"Basic {auth}"})
    dash = json.load(urllib.request.urlopen(req))
    dash["dashboard"]["title"] = "【UI 漂移】手改过的标题"
    body = json.dumps({"dashboard": dash["dashboard"], "overwrite": True}).encode()
    urllib.request.urlopen(urllib.request.Request(
        "http://localhost:3000/api/dashboards/db", data=body, method="POST", headers=H))
    print("    [FAIL] provisioned 仪表盘竟被 API 改动——保护未生效")
    raise SystemExit(1)
except urllib.error.HTTPError as e:
    print(f"    provisioned 保存被拒: HTTP {e.code} —— Grafana 原生保护生效")
    ok_guard = e.code == 400

# ② 建 UI 态仪表盘(非 provisioned, 存在 grafana 数据卷里)
ui = {"dashboard": {"uid": "ui-drift", "title": "UI 手建仪表盘",
                    "schemaVersion": 39, "panels": []}, "overwrite": True}
req2 = urllib.request.Request("http://localhost:3000/api/dashboards/db",
                              data=json.dumps(ui).encode(), method="POST", headers=H)
r = json.load(urllib.request.urlopen(req2))
print(f"    UI 态仪表盘已创建: uid=ui-drift status={r['status']}")
ok = ok_guard and r["status"] == "success"
print("    [ok] 保护断言 + 漂移对照物就绪" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. 重建回归(代码态 vs UI 态) -----------------------------
do_heal() {
    step "heal" "删卷重建: 代码态哈希回归 + UI 态仪表盘消失"
    local h1; h1=$(cat "$HASH1_FILE")
    docker compose stop grafana >/dev/null 2>&1
    docker compose rm -sf grafana >/dev/null 2>&1
    docker volume rm 18_dashboards_as_code_grafana-data >/dev/null 2>&1 || true
    docker compose up -d grafana >/dev/null 2>&1
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    wait_dash
    local h4; h4=$(dash_hash)
    echo "    代码态: 回归后 $h4 (基准 $h1)"
    [ "$h4" = "$h1" ] && echo "    [ok] 代码态哈希回归 —— provisioning 永远重建同一状态" \
        || { echo "    [FAIL] 代码态哈希漂移" >&2; return 1; }
    local ui_gone
    ui_gone=$(curl -s -o /dev/null -w "%{http_code}" -u "$AUTH" "$GF/api/dashboards/uid/ui-drift")
    echo "    UI 态 ui-drift 检索: HTTP $ui_gone (期望 404)"
    [ "$ui_gone" = "404" ] && echo "    [ok] UI 态删卷即逝 —— 手建仪表盘不是交付物" \
        || { echo "    [FAIL] UI 态仪表盘竟然存活" >&2; return 1; }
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
        up)      do_up ;;
        rebuild) do_rebuild ;;
        drift)   do_drift ;;
        heal)    do_heal ;;
        clean)   do_clean ;;
        all)     do_up; do_rebuild; do_drift; do_heal; do_clean ;;
        *) echo "可用: up | rebuild | drift | heal | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
