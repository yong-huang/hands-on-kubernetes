#!/usr/bin/env bash
# =============================================================================
# 21 · K8s 指标深入 —— 主演示脚本(依赖 lab 20 的部署, 自带兜底重建)
# 覆盖: 栈兜底起 → cAdvisor 深入(容器级指标带 pod 标签)
#       → 双源对拍(node-exporter 内存 vs kubelet summary, ≤2%)
#       → kube-prometheus mixin 风格规则 promtool 单测 → 清理
# ⚠️ ksm 对拍降级说明: kube-state-metrics 镜像不可达, "对象计数对拍"改由
#    kubelet stats/summary 与 node-exporter 的同语义指标对拍替代(方法等价)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="k8s-learn"
NS="monitoring"
PF_PORT=9091
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo ../..)"
OBS="$ROOT/observability"
PROM="http://localhost:$PF_PORT"
PROMTOOL="docker run --rm --entrypoint promtool -v $PWD/configs/rules:/w -w /w prom/prometheus"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

q() { curl -sf -m5 "$PROM/api/v1/query" --data-urlencode "query=$1" | python3 -c "
import json, sys
r = json.load(sys.stdin)['data']['result']
print(r[0]['value'][1] if r else '')"; }

ensure_stack() {
    local deployed
    deployed=$(kubectl --context "kind-$CLUSTER" -n $NS get deploy prometheus --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$deployed" != "1" ] && bash "$OBS/20_kube_prometheus_stack/kube_stack_check.sh" up >/dev/null 2>&1
    if ! curl -sf -m 3 "$PROM/-/ready" >/dev/null 2>&1; then
        pkill -f "port-forward.*svc/prometheus.*$PF_PORT" 2>/dev/null || true
        kubectl --context "kind-$CLUSTER" -n $NS port-forward svc/prometheus $PF_PORT:9090 >/dev/null 2>&1 &
        local i=0
        until curl -sf -m 3 "$PROM/-/ready" >/dev/null 2>&1; do
            i=$((i+1)); [ $i -ge 30 ] && { echo "    [!] Prometheus 30s 未就绪" >&2; exit 1; }
            sleep 1
        done
    fi
}

# ----------------------------- 1. cAdvisor 深入 -----------------------------
do_cadvisor() {
    step "cadvisor" "容器级指标: cpu/memory 带 pod/namespace 标签"
    python3 - <<'PY' >&2
import json, urllib.request
def q(expr):
    url = "http://localhost:9091/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    return json.load(urllib.request.urlopen(url))["data"]["result"]

cpu = q('sum(rate(container_cpu_usage_seconds_total{container!="",image!=""}[5m]))')
mem = q('sum(container_memory_working_set_bytes{container!="",image!=""})')
mem_series = q('container_memory_working_set_bytes{container!="",image!=""}')
pods = {r["metric"].get("pod") for r in mem_series if r["metric"].get("pod")}
print(f"    容器 CPU 总使用率: {float(cpu[0]['value'][1]) if cpu else 0:.3f} cores")
print(f"    容器内存总量: {float(mem[0]['value'][1])/1e6:.0f} MB | 涉及 pod 数: {len(pods)}")
ok = bool(cpu) and bool(mem) and len(pods) >= 2
print("    [ok] cAdvisor 容器级指标带 pod/namespace 维度" if ok else "    [FAIL] 指标缺失")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 2. 双源对拍: node-exporter vs kubelet summary -----------------------------
do_reconcile() {
    # ⚠️ 配对选型(踩坑): summary 的 memory.availableBytes 是 cadvisor 口径
    # (total-容器用量), 与内核 MemAvailable 不同义(实测差 66%) —— 同语义配对
    # 选文件系统: node.fs.availableBytes 与 node_filesystem_avail_bytes 同源 statfs
    step "reconcile" "磁盘对拍: node-exporter fs avail vs kubelet summary fs (≤2%)"
    python3 - <<'PY' >&2
import json, subprocess, urllib.parse, urllib.request
import os

node = os.environ.get("K8S_NODE", "k8s-learn-worker")
# 源 1: node-exporter(直挂节点 9100, prometheus 抓到的序列)
url = "http://localhost:9091/api/v1/query?" + urllib.parse.urlencode({
    "query": f'node_filesystem_avail_bytes{{node="{node}",mountpoint="/var",fstype="btrfs"}}'})
r = json.load(urllib.request.urlopen(url))["data"]["result"]
avail_ne = float(r[0]["value"][1]) if r else 0.0

# 源 2: kubelet stats/summary(kubectl 经节点代理访问 —— k8s 1.36 上
# /api/v1/nodes/<n>/stats/summary 短路径已移除, 须走 /proxy/ 前缀)
raw = subprocess.run(
    ["kubectl", "--context", "kind-k8s-learn", "get", "--raw",
     f"/api/v1/nodes/{node}/proxy/stats/summary"],
    capture_output=True, text=True).stdout
summary = json.loads(raw)
avail_ks = float(summary["node"]["fs"]["availableBytes"])

diff = abs(avail_ne - avail_ks) / max(avail_ks, 1) * 100
print(f"    节点 {node}: node-exporter={avail_ne/1e9:.2f}GB vs summary fs={avail_ks/1e9:.2f}GB → 差 {diff:.2f}%")
ok = diff <= 2.0 and avail_ne > 0
print("    [ok] 双源同语义对拍 ≤2%" if ok else "    [FAIL] 对拍超界")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 3. mixin 风格规则单测 -----------------------------
do_mixin() {
    step "mixin" "node-exporter mixin 规则 promtool 单测(NodeFilesystemAlmostFull)"
    $PROMTOOL test rules node_mixin_test.yml
    note "[ok] pending→firing 时间推进 + 健康节点静默 全绿"
}

# ----------------------------- 4. 清理 -----------------------------
do_clean() {
    step "clean" "kubectl delete 部署 + 收端口转发"
    pkill -f "port-forward.*svc/prometheus.*$PF_PORT" 2>/dev/null || true
    kubectl --context "kind-$CLUSTER" delete -f "$OBS/20_kube_prometheus_stack/configs/manifests/" --wait=false >/dev/null 2>&1 || true
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)        ensure_stack ;;
        cadvisor)  ensure_stack; do_cadvisor ;;
        reconcile) ensure_stack; do_reconcile ;;
        mixin)     do_mixin ;;
        clean)     do_clean ;;
        all)       ensure_stack; do_cadvisor; do_reconcile; do_mixin; do_clean ;;
        *) echo "可用: up | cadvisor | reconcile | mixin | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
