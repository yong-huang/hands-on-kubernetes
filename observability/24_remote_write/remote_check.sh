#!/usr/bin/env bash
# =============================================================================
# 24 · 长期存储 remote_write —— 主演示脚本
# 覆盖: 起栈 -> 队列健康断言(samples_in 增长 / failed=0)
#       -> 双写一致(主/远同一序列值一致, 原时间戳语义)
#       -> retention 口径断言(flags + 2h block 切削的诚实说明) -> 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

PRIMARY="http://localhost:9091"
REMOTE="http://localhost:9092"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

q() { # q <prom-url> <expr>
    curl -sf -m 5 "$1/api/v1/query" --data-urlencode "query=$2" | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else '')"
}

# ----------------------------- 1. 起栈 -----------------------------
do_up() {
    step "up" "compose 起栈 (synth + 主 Prometheus + 接收端 Prometheus)"
    docker compose up -d 2>&1 | tail -2
    local i=0
    for svc in "$PRIMARY/-/ready" "$REMOTE/-/ready"; do
        i=0
        until curl -sf -m 3 "$svc" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -ge 60 ] && { echo "    [!] 60s 未就绪: $svc" >&2; exit 1; }
            sleep 1
        done
    done
    # 主端抓到 synth 且远端也开始收到(remote_write 队列首传)
    i=0
    until [ -n "$(q "$REMOTE" 'synth_remote_counter')" ]; do
        i=$((i+1)); [ $i -ge 60 ] && { echo "    [FAIL] 远端 60s 内未收到样本" >&2; return 1; }
        sleep 2
    done
    note "栈就绪, 远端已收到首批 remote_write 样本"
}

# ----------------------------- 2. 队列健康 -----------------------------
do_queue() {
    step "queue" "remote_write 队列健康: in 单调增长 / failed=0"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request

def q(expr):
    url = "http://localhost:9091/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    r = json.load(urllib.request.urlopen(url))["data"]["result"]
    return float(r[0]["value"][1]) if r else 0.0

# ⚠️ 启动初期该指标尚未暴露(remote_write 首批分片启动有延迟) —— 轮询到非零再测增量
for _ in range(30):
    a = q("sum(prometheus_remote_storage_samples_in_total)")
    if a > 0:
        break
    time.sleep(2)
time.sleep(15)
b = q("sum(prometheus_remote_storage_samples_in_total)")
failed = q("sum(prometheus_remote_storage_samples_failed_total)")
print(f"    samples_in: {a:.0f} → {b:.0f} (15s) | failed_total: {failed:.0f}")
ok = b > a and failed == 0
print("    [ok] 队列健康(持续流入, 零失败)" if ok else "    [FAIL] 队列异常")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. 双写一致 -----------------------------
do_reconcile() {
    step "reconcile" "双写一致: 主/远端同一序列的值与时间戳对齐"
    python3 - <<'PY' >&2
import json, time, urllib.parse, urllib.request

def q(url, expr):
    u = url + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    r = json.load(urllib.request.urlopen(u))["data"]["result"]
    return float(r[0]["value"][1]) if r else None

# remote_write 保留原始时间戳: 主端此刻值与远端同时间戳值应一致
primary = q("http://localhost:9091", "max(synth_remote_counter)")
remote = q("http://localhost:9092", "max(synth_remote_counter)")
diff = abs(primary - remote) if primary is not None and remote is not None else 1e9
print(f"    主端: {primary} | 远端: {remote} | 值差: {diff:.0f}")
# 允许一个抓取周期的推进差(5s 抓取 + 5s 批发送)
ok = primary is not None and remote is not None and diff <= 2
print("    [ok] 双写一致(≤2 步进)" if ok else "    [FAIL] 双写漂移")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. retention 口径 -----------------------------
do_retention() {
    step "retention" "retention 行为: flags 可查 + block 切削口径说明"
    python3 - <<'PY' >&2
import json, urllib.request
flags = json.load(urllib.request.urlopen("http://localhost:9092/api/v1/status/flags"))["data"]
# ⚠️ 3.x flags 键形如 "storage.tsdb.retention.time" 与简写 "storage.tsdb.retention"
rt = flags.get("storage.tsdb.retention.time") or flags.get("storage.tsdb.retention", "?")
print(f"    接收端 retention flag: {rt}")
ok = "1d" in str(rt)
print("    [ok] retention 配置可审计" if ok else "    [FAIL] flag 缺失")
raise SystemExit(0 if ok else 1)
PY
    cat <<'EOF'
    ── 诚实口径: TSDB retention 按 block 生效, block 每 2h 切削一次 ——
    教学时窗内观测不到删除行为, 断言止于"配置可查 + 机制说明"。
    实际生产验证: 写入后等待 block 越过 retention 再查(小时级)。
EOF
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
        queue)     do_queue ;;
        reconcile) do_reconcile ;;
        retention) do_retention ;;
        clean)     do_clean ;;
        all)       do_up; do_queue; do_reconcile; do_retention; do_clean ;;
        *) echo "可用: up | queue | reconcile | retention | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
