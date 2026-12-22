#!/usr/bin/env bash
set -euo pipefail
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
ok=0; total=2
for i in 0 1; do
    ids=$(kubectl --context kind-$CLUSTER logs train-$i 2>/dev/null | grep '^FAKE_GPU_IDS=' | head -1)
    phys=$(kubectl --context kind-$CLUSTER logs train-$i 2>/dev/null | grep '^FAKE_PHYSICAL_IDS=' | head -1)
    [ -n "$ids" ] && [ -n "$phys" ] && ok=$((ok+1))
    echo "    train-$i: $ids | $phys"
done
alloc=$(kubectl --context kind-$CLUSTER get node k8s-learn-worker -o json | python3 -c "import json,sys; print(json.load(sys.stdin)['status']['allocatable'].get('example.com/fakegpu','0'))")
echo "    allocatable=$alloc (期望 6 = 8-2)"
[ "$ok" = "$total" ] && [ "$alloc" = "6" ] && echo "    ✅ 毕业断言通过" || echo "    ❌ 断言未全通过"
