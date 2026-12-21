#!/usr/bin/env bash
# =============================================================================
# 19 · 三层下钻全景页 —— 主演示脚本
# 覆盖: 起栈(3 仪表盘 provisioned) -> 层级断言(overview→service→instance)
#       -> 链接断言(data link URL 模板携带下钻参数) -> 变量链断言 -> 清理
# 下钻三要素: ① 面板 data link ② ${__field.labels.*} 标签传参 ③ 目标页变量接收
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

GF="http://localhost:3000"
AUTH="admin:admin"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

get_dash() { python3 - "$1" <<'PY'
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
    step "up" "compose 起栈 + 3 个仪表盘 provisioning"
    docker compose up -d --build 2>&1 | tail -2
    local i=0
    until curl -sf -m 3 -u "$AUTH" "$GF/api/health" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 60 ] && { echo "    [!] Grafana 60s 未就绪" >&2; exit 1; }
        sleep 1
    done
    for uid in overview service-dash instance-dash; do
        i=0
        until curl -sf -m 3 -u "$AUTH" "$GF/api/dashboards/uid/$uid" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] $uid 30s 未加载" >&2; exit 1; }
            sleep 1
        done
    done
    note "三个层级仪表盘全部加载"
}

# ----------------------------- 2. 层级与链接断言 -----------------------------
do_links() {
    step "links" "断言三层结构 + data link 下钻参数"
    python3 - <<'PY' >&2
import json, urllib.request, base64
auth = base64.b64encode(b"admin:admin").decode()

def dash(uid):
    req = urllib.request.Request(f"http://localhost:3000/api/dashboards/uid/{uid}",
                                 headers={"Authorization": f"Basic {auth}"})
    return json.load(urllib.request.urlopen(req))["dashboard"]

ov, sv, ins = dash("overview"), dash("service-dash"), dash("instance-dash")

# ① overview 的面板 data link → /d/service-dash 且携带 endpoint 标签
links = [l for p in ov["panels"] for l in p.get("fieldConfig", {}).get("defaults", {}).get("links", [])]
l_ok = any("/d/service-dash" in l.get("url", "") and "${__field.labels.endpoint}" in l.get("url", "")
           for l in links)
print(f"    overview data link → service-dash 且传 endpoint: {'1' if l_ok else '0'} (links={len(links)})")

# ② service 的面板 data link → /d/instance-dash 且携带 instance 标签 + 上层变量
links2 = [l for p in sv["panels"] for l in p.get("fieldConfig", {}).get("defaults", {}).get("links", [])]
l2_ok = any("/d/instance-dash" in l.get("url", "") and "${__field.labels.instance}" in l.get("url", "")
            and "var-endpoint=$endpoint" in l.get("url", "") for l in links2)
print(f"    service data link → instance-dash 且传 instance+endpoint: {'1' if l2_ok else '0'}")

# ③ 目标页变量接收链: service 的 method 引用 endpoint; instance 的 instance 引用 endpoint
v_names = {d["uid"]: [v["name"] for v in d["templating"]["list"]] for d in (sv, ins)}
sv_q = sv["templating"]["list"][1]["query"]["query"]
ins_q = ins["templating"]["list"][1]["query"]["query"]
v_ok = ("$endpoint" in sv_q) and ("$endpoint" in ins_q)
print(f"    service 变量: {v_names['service-dash']} | instance 变量: {v_names['instance-dash']}")
print(f"    子变量 query 引用父级 $endpoint: {'1' if v_ok else '0'}")

ok = l_ok and l2_ok and v_ok
print("    [ok] 三层下钻链路完整" if ok else "    [FAIL] 下钻链路缺环")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 清理 -----------------------------
do_clean() {
    step "clean" "compose down -v 全清"
    docker compose down -v --remove-orphans
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)    do_up ;;
        links) do_links ;;
        clean) do_clean ;;
        all)   do_up; do_links; do_clean ;;
        *) echo "可用: up | links | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
