#!/usr/bin/env bash
# =============================================================================
# 10 · ⛓️ 指标字典与黄金四信号 —— 主演示脚本
# 用法: ./dictionary.sh [up|traffic|diff|signals|clean|all]
#   diff     字典 ↔ /metrics 实际暴露集合 diff（多/少都报错，硬验收）
#   signals  黄金四信号（延迟/流量/错误/饱和度）各 3 条查询，结果落盘
#   clean    compose down -v 清场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"
REPORT_DIR="reports"

step() { echo; echo "=====> [$1] $2"; }

do_up() {
    step "up" "compose 起栈"
    # ⚠️ 宿主 8000 若被其他项目的进程占用 (如 Historia dev server), pyshop-api
    # 会起不来而 prometheus 正常 —— 后续 diff 拿到的就是别人家的 404, 无从排查。
    # 这里必须响亮失败。
    if ! docker compose up -d --build; then
        echo "!! compose up 失败: 检查 8000 端口占用 (lsof -i :8000)" >&2
        exit 1
    fi
    docker compose ps --status=running pyshop-api | grep -q pyshop-api \
        || { echo "!! pyshop-api 未在运行 (8000 端口被占?)" >&2; exit 1; }
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    echo "栈就绪"
}

do_traffic() {
    step "traffic" "四信号全覆盖流量：正常单+被拒单+支付+后台任务"
    for round in 1 2 3; do
        hey -n 30 -c 3 -m POST -d '{"amount": 8}' -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null 2>&1 || true
        curl -s -X POST -d '{"amount": -1}' -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null                   # 被拒单（错误信号）
        curl -s -X POST -d '{"amount": 5}' -H "Content-Type: application/json" \
            http://localhost:8000/payments >/dev/null                 # Summary 样本
        curl -s -X POST http://localhost:8000/jobs >/dev/null         # 队列深度
        curl -s -o /dev/null http://localhost:8000/nope || true       # 4xx（错误信号分子）
        curl -s -o /dev/null http://localhost:8000/nope || true
        hey -n 10 -c 2 "http://localhost:8000/slow?delay=0.5" >/dev/null 2>&1 || true
        sleep 8
    done
    sleep 8
    echo "流量完成（含 3 张被拒单与 3 个后台任务）"
}

do_diff() {
    step "diff" "字典 ↔ /metrics 实际暴露集合一致性（多/少都报错）"
    python3 - <<'PY'
import re, urllib.request, yaml

# 字典侧：YAML 里的指标名
dict_names = {m["name"] for m in yaml.safe_load(open("configs/dictionary/metric_dictionary.yaml"))["metrics"]}

# 实际侧：/metrics 的 HELP 行解析出指标基名。
# ⚠️ 治理口径（本实验的教学点之一）：exposition 里有两类"非业务"序列——
#   a) 平台自动注入：process_* / python_gc_* / python_info（客户端自带）
#   b) _created 后缀序列（OpenMetrics 语义，prometheus_client 自动附加）
# 字典治理的对象是业务指标，两者均过滤；字典条目本身登记了 6 个业务名。
text = urllib.request.urlopen("http://localhost:8000/metrics", timeout=5).read().decode()
actual = {n for n in re.findall(r"^# HELP (\S+)", text, re.M)
          if not n.startswith(("process_", "python_"))
          and not n.endswith("_created")}

missing_in_dict = sorted(actual - dict_names)   # 暴露了但字典没有 → 文档失控
missing_in_metrics = sorted(dict_names - actual)  # 字典有但没暴露 → 文档骗人

print(f"字典条目: {len(dict_names)} | 实际暴露: {len(actual)}")
if missing_in_dict:
    print("  [FAIL] 暴露了但字典未登记:", missing_in_dict)
if missing_in_metrics:
    print("  [FAIL] 字典登记了但未暴露:", missing_in_metrics)
assert not missing_in_dict and not missing_in_metrics, "diff != 0"
print("[ok] diff = 0（字典与实际暴露完全一致）")
PY
}

do_signals() {
    step "signals" "黄金四信号各 3 条查询（结果落盘 reports/）"
    mkdir -p "$REPORT_DIR"
    python3 - <<'PY'
import json, time, urllib.parse, urllib.request

PROM = "http://localhost:9091"

def q(expr):
    url = PROM + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    d = json.load(urllib.request.urlopen(url, timeout=5))
    result = d["data"]["result"]
    return {"expr": expr, "series": len(result),
            "sample": result[0]["value"][1] if result else None}

signals = {
    "延迟 latency": [
        'histogram_quantile(0.5, rate(pyshop_request_duration_seconds_bucket[5m]))',
        'histogram_quantile(0.9, rate(pyshop_request_duration_seconds_bucket[5m]))',
        'histogram_quantile(0.99, rate(pyshop_request_duration_seconds_bucket[5m]))',
    ],
    "流量 traffic": [
        'rate(pyshop_http_requests_total[5m])',
        'sum by (endpoint) (rate(pyshop_http_requests_total[5m]))',
        'sum(rate(pyshop_http_requests_total[5m]))',
    ],
    "错误 errors": [
        'sum(rate(pyshop_http_requests_total{status=~"4.."}[5m]))',
        'pyshop_orders_total{status="rejected"}',
        'sum by (status) (rate(pyshop_http_requests_total[5m]))',
    ],
    "饱和度 saturation": [
        'pyshop_jobs_queue_depth',
        'avg_over_time(pyshop_jobs_queue_depth[5m])',
        'max_over_time(pyshop_jobs_queue_depth[5m])',
    ],
}

report = {"generated_at": time.strftime("%Y-%m-%d %H:%M:%S"), "signals": {}}
fail = 0
for name, queries in signals.items():
    rows = []
    for expr in queries:
        r = q(expr)
        rows.append(r)
        ok = r["series"] >= 1 and r["sample"] not in (None, "")
        print(f"  [{'ok' if ok else 'FAIL'}] {name}: {expr[:60]}... → {r['series']} 条")
        if not ok:
            fail += 1
    report["signals"][name] = rows

json.dump(report, open(f"reports/four_golden_signals.json", "w"),
          ensure_ascii=False, indent=1)
print(f"落盘: reports/four_golden_signals.json（失败查询 {fail} 条）")
assert fail == 0
PY
}

do_clean() {
    step "clean" "compose down -v 清场（reports/ 保留）"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)      do_up ;;
        traffic) do_traffic ;;
        diff)    do_diff ;;
        signals) do_signals ;;
        clean)   do_clean ;;
        all)     do_up; do_traffic; do_diff; do_signals; do_clean ;;
        *) echo "可用: up | traffic | diff | signals | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
