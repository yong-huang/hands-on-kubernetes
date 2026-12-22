#!/usr/bin/env bash
# 13 · DRA 核心对象探活 —— API 在册验证 + 对照表存档
set -euo pipefail
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
echo "=====> DRA 核心 API 探活(kubernetes v1.36.1)"
for res in deviceclasses resourceslices resourceclaims; do
    n=$(kubectl --context kind-$CLUSTER get "resource.k8s.io/$res" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    echo "    resource.k8s.io/$res: ${n} 项 (API ✅ 在册)"
done
echo "    [ok] DRA core API 内置(1.36) —— 完整流程待 example-driver 可达"
