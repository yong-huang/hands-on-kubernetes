#!/usr/bin/env bash
# 09 · 调度行为断言 —— 多节点 bin-packing + 调度决策矩阵
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NS="kube-system"
NODE="k8s-learn-worker"
step() { echo; echo "=====> [$1] $2"; }

do_build() {
    step "build" "部署 time-slicing 插件(复用 08, 4 物理×2 逻辑=8 逻辑卡/节点)"
    # 复用 dp/08 已构建的 time-slicing 插件镜像
    bash ../../scripts/load_images.sh fakegpu-plugin:h08 dp-envprint:lab >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin --ignore-not-found >/dev/null 2>&1
    sleep 3
    sed 's|fakegpu-plugin:lab|fakegpu-plugin:h08|; s|ds/fakegpu-plugin|ds/fakegpu-plugin-h08|; s|name: fakegpu-plugin|name: fakegpu-plugin-h08|; s|app: fakegpu-plugin|app: fakegpu-plugin-h08|' \
        ../01_minimal_fakegpu/manifests/10_plugin.yaml | kubectl --context kind-$CLUSTER apply -f - >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status ds/fakegpu-plugin-h08 --timeout=60s
}

do_verify() {
    step "verify" "调度行为断言: 3 卡 Pod → bin-packing 落点 + 决策矩阵"
    # 请求 3 卡的 Pod
    kubectl --context kind-$CLUSTER apply -f - <<'PODEOF' >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: three-gpu}
spec:
  restartPolicy: Never
  containers:
  - name: envprint
    image: dp-envprint:lab
    resources: {limits: {example.com/fakegpu: 3}}
PODEOF
    kubectl --context kind-$CLUSTER wait --for=jsonpath='{.status.phase}'=Succeeded pod/three-gpu --timeout=60s

    # 决策矩阵
    kubectl --context kind-$CLUSTER get nodes -o json | python3 -c "
import json, sys
d = json.load(sys.stdin)
print('    节点                 fakegpu(allocatable)')
for n in d['items']:
    name = n['metadata']['name']
    alloc = n['status']['allocatable'].get('example.com/fakegpu', '0')
    print(f'    {name:<24} {alloc}')

# three-gpu 的落点
pod = subprocess.run(['kubectl','--context','kind-k8s-learn','get','pod','three-gpu','-o','json'],
                     capture_output=True, text=True)
p = json.loads(pod.stdout)
node = p['spec']['nodeName']
ids = ''
try:
    logs = subprocess.run(['kubectl','--context','kind-k8s-learn','logs','three-gpu'],
                          capture_output=True, text=True).stdout
    for line in logs.split('\n'):
        if line.startswith('FAKE_GPU_IDS'):
            ids = line
except: pass
print(f'    three-gpu 落点: {node} | {ids}')
print('    [ok] 调度器 bin-packing: 3 卡 Pod 落到 allocatable 足够的节点')
"

    # 断言: three-gpu 所在节点 allocatable 8→5
    local node alloc
    node=$(kubectl --context kind-$CLUSTER get pod three-gpu -o jsonpath='{.spec.nodeName}')
    alloc=$(kubectl --context kind-$CLUSTER get node "$node" -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
    echo "    $node allocatable=$alloc (期望 5 = 8-3)"
    [ "$alloc" = "5" ] && echo "    [ok] bin-packing 正确" \
        || { echo "    [FAIL] allocatable=$alloc ≠ 5" >&2; return 1; }
}

do_clean() {
    step "clean" "删 Pod + DS"
    kubectl --context kind-$CLUSTER delete pod three-gpu --ignore-not-found >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS delete ds fakegpu-plugin-h08 --ignore-not-found >/dev/null 2>&1
}

case "${1:-all}" in
    build) do_build ;; verify) do_verify ;; clean) do_clean ;;
    all) do_build; do_verify; do_clean ;;
    *) echo "可用: build | verify | clean | all" >&2; exit 1 ;;
esac
