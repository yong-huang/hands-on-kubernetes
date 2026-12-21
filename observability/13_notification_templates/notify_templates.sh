#!/usr/bin/env bash
# =============================================================================
# 13 · 通知渠道与模板 —— 主演示脚本
# 覆盖: 收件人路由+主题模板(To/Subject) -> 正文变量展开(Body) -> 分组合并(×3)
#       -> 恢复邮件(send_resolved) -> 清理
# 邮件三要素断言全部通过 mailpit API 完成（mh_fetch 归一化 mailhog v2 形状）：
#   To      = 路由目标         (email_configs.to)
#   Subject = 状态+告警名+条数 (custom.subject 模板)
#   Body    = 逐条 labels/annotations 展开 (custom.body 模板)
# ⚠️ 每步用全新 alertname —— 同名告警 1h repeat_interval 内不重发，会破坏对照组
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

AM="http://localhost:9093"
MH="http://localhost:8025"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# mailpit 的 Web API 与 mailhog v2 形状差异极大，逐一归一：
#   列表 GET /api/v1/messages：无正文；Subject 是顶层字符串；To 是 [{Name,Address}] 对象数组
#   详情 GET /api/v1/message/{id}：无 Headers/Content 字段——正文在顶层 Text / HTML
# 输出统一为: {"total":N,"messages":[{"to":...,"subject":...,"body":...}]}
mh_fetch() {
    curl -sf -m 5 "$MH/api/v1/messages" | python3 -c '
import json, sys, urllib.request
d = json.load(sys.stdin)
out = []
for m in d["messages"]:
    full = json.load(urllib.request.urlopen(
        "http://localhost:8025/api/v1/message/" + m["ID"]))
    to_objs = m.get("To") or []
    out.append({
        "to": (to_objs[0].get("Address", "") if to_objs else ""),
        "subject": m.get("Subject") or "",
        "body": full.get("HTML") or full.get("Text") or "",
    })
print(json.dumps({"total": d["total"], "messages": out}))
'
}

mh_reset() { curl -sf -m 5 -X DELETE "$MH/api/v1/messages" >/dev/null; }

notify() { # notify <alertname> <severity> <team> <instance> <summary> <runbook>
    # ⚠️ 显式 endsAt=+1h：API 注入不带 endsAt 时，AM 按 global.resolve_timeout(1m)
    # 当默认过期——告警 60s 后自解析，会中途变 resolved、污染后续断言
    local payload
    payload=$(python3 - "$@" <<'PY'
import datetime, json, sys
name, sev, team, inst, summary, rb = sys.argv[1:7]
ends = (datetime.datetime.now(datetime.timezone.utc)
        + datetime.timedelta(hours=1)).isoformat()
print(json.dumps([{
    "labels": {"alertname": name, "severity": sev, "team": team, "instance": inst},
    "annotations": {"summary": summary, "runbook_url": rb},
    "endsAt": ends,
}]))
PY
)
    curl -sf -m 5 -X POST -H "Content-Type: application/json" \
        -d "$payload" "$AM/api/v2/alerts" >/dev/null
}

resolve() { # resolve <...同 notify> —— 过去时间戳的 endsAt 让 AM 立即标记 resolved
    local payload
    payload=$(python3 - "$@" <<'PY'
import json, sys
name, sev, team, inst, summary, rb = sys.argv[1:7]
print(json.dumps([{
    "labels": {"alertname": name, "severity": sev, "team": team, "instance": inst},
    "annotations": {"summary": summary, "runbook_url": rb},
    "endsAt": "1970-01-01T00:00:00.000Z",
}]))
PY
)
    curl -sf -m 5 -X POST -H "Content-Type: application/json" \
        -d "$payload" "$AM/api/v2/alerts" >/dev/null
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (alertmanager + mailpit)"
    docker compose up -d 2>&1 | tail -2
    # ⚠️ 重启 AM 清空调度器内存（分组"已通知"nflog / 静默）——上一轮运行的同名
    # 告警若仍在 repeat_interval 记忆里，本轮重发会被静默吞掉，对照组失效
    docker compose restart alertmanager >/dev/null 2>&1
    local i=0
    until curl -sf -m 3 "$AM/-/ready" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] Alertmanager 30s 未就绪" >&2; exit 1; }
        sleep 1
    done
    i=0
    until curl -sf -m 3 "$MH/api/v1/messages" >/dev/null 2>&1; do
        i=$((i+1)); [ $i -gt 30 ] && { echo "    [!] mailpit 30s 未就绪" >&2; exit 1; }
        sleep 1
    done
    # AM 能就绪即代表模板解析通过（模板语法错误会在配置加载时直接拒绝启动）
    # ⚠️ 就绪后必须再等 settle 期：实测 AM 启动后 ~1s 内注入的告警会丢 firing
    # flush（API 已能收告警，但调度器管线未就绪）——该组直到状态跃迁才补偿发
    # resolved 邮件，firing 邮件永远不来。等待后注入才可靠。
    sleep 10
    note "Alertmanager + mailpit 就绪(含 10s settle), 自定义模板已随配置加载"
}

# ----------------------------- 2. To + Subject -----------------------------
do_subject() {
    step "subject" "注入 1 条告警 → 断言收件人路由与主题模板"
    mh_reset
    notify SubjectDemo warning app node-1 "队列堆积超过阈值" "runbooks/SubjectDemo.md"
    sleep 3
    local mf; mf=$(mktemp); mh_fetch > "$mf"
    python3 - "$mf" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
m = d["messages"][0] if d["messages"] else {}
to, subj = m.get("to", ""), m.get("subject", "")
print(f"    邮件数: {d['total']} (期望 1)")
print(f"    To: {to} (期望 oncall@pyshop.dev)")
print(f"    Subject: {subj} (期望 [firing] SubjectDemo ×1)")
ok = d["total"] == 1 and to == "oncall@pyshop.dev" and subj == "[firing] SubjectDemo ×1"
print("    [ok] 收件人路由 + 主题模板(状态/告警名/条数)" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
rm -f "$mf"
}

# ----------------------------- 3. Body 变量展开 -----------------------------
do_body() {
    step "body" "注入 1 条告警 → 断言正文里 labels/annotations 逐项展开"
    mh_reset
    notify BodyDemo critical db db-01 "DB 连接池耗尽" "runbooks/BodyDemo.md"
    sleep 3
    local mf; mf=$(mktemp); mh_fetch > "$mf"
    python3 - "$mf" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
m = d["messages"][0] if d["messages"] else {}
body = m.get("body", "")
checks = {
    "$labels.instance 展开": "db-01" in body,
    "$annotations.summary 展开": "DB 连接池耗尽" in body,
    "$annotations.runbook_url 展开": "runbooks/BodyDemo.md" in body,
    "GroupLabels 展开": "BodyDemo" in body,
}
for name, got in checks.items():
    print(f"    {name}: {'1' if got else '0'}")
ok = d["total"] == 1 and all(checks.values())
print("    [ok] 正文模板变量全部展开" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
rm -f "$mf"
}

# ----------------------------- 4. 分组合并 ×3 -----------------------------
do_group() {
    step "group" "同组 3 条并发告警 (同 alertname, 不同 instance) → 1 封邮件 ×3"
    mh_reset
    for i in 1 2 3; do
        notify GroupDemo critical pyshop "node-$i" "支付网关超时" "runbooks/GroupDemo.md"
    done
    sleep 3
    local mf; mf=$(mktemp); mh_fetch > "$mf"
    python3 - "$mf" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
n = d["total"]
m = d["messages"][0] if d["messages"] else {}
subj, body = m.get("subject", ""), m.get("body", "")
print(f"    邮件数: {n} (期望 1 —— 3 条告警合并成 1 封)")
print(f"    Subject: {subj} (期望 [firing] GroupDemo ×3)")
instances = [f"node-{i}" in body for i in (1, 2, 3)]
print(f"    正文逐条列出 instance: {sum(instances)}/3")
ok = n == 1 and subj == "[firing] GroupDemo ×3" and all(instances)
print("    [ok] 分组合并进单封邮件并逐条展开" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
rm -f "$mf"
}

# ----------------------------- 5. 恢复邮件 -----------------------------
do_resolved() {
    step "resolved" "告警恢复 → send_resolved=true 收到 [resolved] 邮件"
    mh_reset
    notify ResolveDemo critical pyshop db-01 "支付网关超时" "runbooks/ResolveDemo.md"
    sleep 3   # 等 firing 邮件送达后清空, 保证下面断言只看到恢复邮件
    mh_reset
    resolve ResolveDemo critical pyshop db-01 "支付网关超时" "runbooks/ResolveDemo.md"
    sleep 4   # group_interval 2s 的下一个 tick 投递恢复邮件
    local mf; mf=$(mktemp); mh_fetch > "$mf"
    python3 - "$mf" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
m = d["messages"][0] if d["messages"] else {}
subj = m.get("subject", "")
print(f"    恢复邮件数: {d['total']} (期望 1)")
print(f"    Subject: {subj} (期望 [resolved] ResolveDemo ×1)")
ok = d["total"] == 1 and subj == "[resolved] ResolveDemo ×1"
print("    [ok] 恢复邮件按模板投递" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
rm -f "$mf"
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
        up)       do_up ;;
        subject)  do_subject ;;
        body)     do_body ;;
        group)    do_group ;;
        resolved) do_resolved ;;
        clean)    do_clean ;;
        all)      do_up; do_subject; do_body; do_group; do_resolved; do_clean ;;
        *) echo "可用: up | subject | body | group | resolved | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
