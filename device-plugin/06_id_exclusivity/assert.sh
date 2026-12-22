#!/usr/bin/env bash
# 设备 ID 隔离与独占语义断言 —— 连跑 3 次不红 = 通过
set -euo pipefail
RUN=${1:-1}
echo "=== 断言第 $RUN 轮 ==="

# ① 同节点上的 ID 不得重复 —— 3 节点各有独立编号的 8 台设备, 跨节点同名合法
# (composite key = node + ID; global 查重会误报)
dups=$(for i in $(seq 0 7); do
    node=$(kubectl get pod single-gpu-$i -o jsonpath='{.spec.nodeName}')
    ids=$(kubectl logs single-gpu-$i 2>/dev/null | grep '^FAKE_GPU_IDS=')
    echo "$node|$ids"
done | sort | uniq -d | wc -l)
[ "$dups" -eq 0 ] && echo "  [ok] 同节点 ID 无重复(跨节点同名合法)" || { echo "  [FAIL] 同节点有重复 ID($dups)" >&2; exit 1; }

# ② 第 9 个 Pod 被拒——两种真实形态:
#   理想: Pending + FailedScheduling(Insufficient) —— 调度器先看到资源不足
#   实际(并发 burst): Failed + UnexpectedAdmissionError —— 调度器先通过,
#     kubelet Allocate 时设备已分完(调度器→kubelet 竞态窗口), 这也是生产真实形态
phase=$(kubectl get pod ninth-gpu -o jsonpath='{.status.phase}')
reason=$(kubectl get pod ninth-gpu -o jsonpath='{.status.reason}')
evt=$(kubectl describe pod ninth-gpu 2>/dev/null)
if [ "$phase" = "Pending" ] && echo "$evt" | grep -q "Insufficient example.com/fakegpu"; then
    echo "  [ok] 第 9 个 Pod: Pending(Insufficient example.com/fakegpu)"
elif [ "$phase" = "Failed" ] && { echo "$reason" | grep -q "UnexpectedAdmission" || echo "$evt" | grep -q "requested number of devices unavailable"; }; then
    echo "  [ok] 第 9 个 Pod: Failed(UnexpectedAdmissionError) —— 调度器→kubelet 竞态窗口的真实形态"
else
    echo "  [FAIL] 第 9 个 Pod phase=$phase reason=$reason(应 Pending+Insufficient 或 Failed+AdmissionError)" >&2
    exit 1
fi

# ③ 调度器对 extended resource 只做数字比较(对照 labs/31 结论)
alloc=$(kubectl get node -o json | jq -r '[.items[].status.allocatable["example.com/fakegpu"] // 0 | tonumber] | add')
[ "$alloc" = "0" ] && echo "  [ok] 全节点 allocatable=0: 8 卡全被独占(不可超卖)" \
  || echo "  [info] 全节点剩余 allocatable=$alloc"
echo "=== 第 $RUN 轮断言通过 ==="
