#!/usr/bin/env bash
# =============================================================================
# 06 · 设备 ID 隔离与独占语义 —— 并发 8 单卡 Pod + 第 9 个 Pending + assert.sh ×3
# 前置: 01 的插件已部署(allocatable 全节点 8)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE="k8s-learn-worker"

step() { echo; echo "=====> [$1] $2"; }

# 用 Go 模板展开 8+1 个 Pod(kubectl 不支持 range, 先渲染再 apply)
step "deploy" "渲染 9 个单卡 Pod 清单并 apply"
# 钉到固定节点(k8s-learn-worker, 01 实验已验证 fakegpu=8 在场)
NODE_NAME="k8s-learn-worker"
echo "    钉到节点: $NODE_NAME"
python3 - <<PY > /tmp/ms06_pods.yaml
# 全部钉到同一节点 —— 3 节点各有 8 台设备, 不钉则第 9 个会跑到别的节点
node_name = "$NODE_NAME"
pods = []
for i in range(9):
    name = f"single-gpu-{i}" if i < 8 else "ninth-gpu"
    pods.append(f"""apiVersion: v1
kind: Pod
metadata: {{name: {name}}}
spec:
  nodeName: {node_name}
  restartPolicy: Never
  containers:
  - name: envprint
    image: dp-envprint:lab
    resources:
      limits:
        example.com/fakegpu: 1""")
print("\n---\n".join(pods))
PY
kubectl --context kind-$CLUSTER apply -f /tmp/ms06_pods.yaml >/dev/null
echo "    9 个单卡 Pod 已创建"

# 等 8 个 Succeeded
step "wait" "等 8 个 Pod Succeeded"
for i in $(seq 0 7); do
    kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/single-gpu-$i --timeout=60s >/dev/null
done
echo "    8/8 Succeeded"

# assert.sh ×3
step "assert" "断言 ×3 轮"
chmod +x assert.sh
for run in 1 2 3; do
    bash assert.sh $run
done
echo "=====> [done] 三轮全绿"
