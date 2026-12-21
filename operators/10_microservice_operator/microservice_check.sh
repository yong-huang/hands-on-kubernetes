#!/usr/bin/env bash
# =============================================================================
# 10 · 毕业三件套 —— 主演示脚本
# 覆盖: 构建镜像(scratch 零拉取) → 预载 + 部署 → LeaderElection(双副本选主)
#       → webhook 拒绝/放行 → HPA 编排 → metrics 自监控 → 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="k8s-learn"
NS="platform-system"
IMAGE="microservice-operator:local"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

# ----------------------------- 1. 构建 + 预载 -----------------------------
do_build() {
    step "build" "宿主交叉编译 + FROM scratch 镜像(零基础镜像, 零拉取)"
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/manager-linux cmd/main.go
    rm -rf /tmp/msimg && mkdir -p /tmp/msimg
    cp bin/manager-linux /tmp/msimg/manager
    printf 'FROM scratch\nCOPY manager /manager\nUSER 65532:65532\nENTRYPOINT ["/manager"]\n' > /tmp/msimg/Dockerfile
    docker build -t $IMAGE /tmp/msimg 2>&1 | tail -1
    bash ../../scripts/load_images.sh $IMAGE 2>&1 | grep -E "\[skip\]|\[pull\]|就绪" | head -4
}

# ----------------------------- 2. 部署 -----------------------------
do_deploy() {
    step "deploy" "CRD + 证书 + 双副本部署"
    make manifests >/dev/null 2>&1   # controller-gen 重新生成 CRD(含 webhook marker)
    cp config/crd/bases/platform.example.com_microservices.yaml deploy/20-crds.yaml
    cp config/rbac/role.yaml deploy/11-clusterrole.yaml
    python3 -c "
s = open('deploy/11-clusterrole.yaml').read()
open('deploy/11-clusterrole.yaml', 'w').write(s.replace('name: manager-role', 'name: microservice-operator'))"

    # ⚠️ clean 刚删过 namespace: NotFound 则重建, Terminating 则等 Active 再 apply
    local w=0 phase=""
    while true; do
        phase=$(kubectl --context kind-$CLUSTER get ns $NS -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [ "$phase" = "Active" ] && break
        if [ -z "$phase" ]; then   # NotFound → 重建
            kubectl --context kind-$CLUSTER apply -f deploy/00-namespace.yaml >/dev/null 2>&1
        fi
        # Terminating → 等删除完成(循环里 NotFound 分支会自然重建)
        w=$((w+2)); [ $w -ge 180 ] && { echo "    [FAIL] ns $NS 180s 未 Active(phase=$phase)" >&2; return 1; }
        sleep 2
    done

    bash scripts/gen_certs.sh 2>&1 | tail -2

    cat > /tmp/ms_gate_bad.yaml <<EOF
apiVersion: platform.example.com/v1
kind: MicroService
metadata: { name: gate-bad, namespace: $NS }
spec: { image: "nginx:latest", replicas: 2 }
EOF
    kubectl --context kind-$CLUSTER apply -f deploy/ >/dev/null
    # ⚠️ 同 tag 镜像重载后 pod spec 无变化 → 不触发滚动更新, 旧二进制继续跑;
    # 显式 restart 让新 pod 解析节点上最新的镜像
    kubectl --context kind-$CLUSTER -n $NS rollout restart deploy/microservice-operator >/dev/null
    kubectl --context kind-$CLUSTER -n $NS rollout status deploy/microservice-operator --timeout=180s \
        || { echo "    [FAIL] operator 未就绪" >&2; return 1; }
    # webhook 配置同步门: gen_certs 刚 apply 的 VWC 在 apiserver 侧异步生效 ——
    # 用"坏 CR 是否被拒"作为同步完成的标志(直连 webhook probe 只测可达性,
    # 测不出 apiserver 的准入配置传播延迟)
    local w=0 denied=0
    while [ $w -le 60 ]; do
        if kubectl --context kind-$CLUSTER apply -f /tmp/ms_gate_bad.yaml 2>/tmp/gate.err; then
            :   # 未同步 → 放行 → 继续等
        else
            grep -q "denied\|不可复现" /tmp/gate.err && denied=1 && break
        fi
        w=$((w+3)); sleep 3
    done
    [ "$denied" -eq 1 ] && note "webhook 配置同步门通过(apiserver 侧已拒 latest)" \
        || { echo "    [FAIL] webhook 60s 内未完成同步" >&2; return 1; }
    note "双副本 operator 就绪"
}

# ----------------------------- 3. LeaderElection -----------------------------
do_leader() {
    step "leader" "毕业三件套 ②: 双副本租约选主"
    python3 - <<'PY' >&2
import json, subprocess
lease = subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                        "get", "leases", "-o", "json"], capture_output=True, text=True).stdout
leases = json.loads(lease)["items"]
holders = [(l["metadata"]["name"], l["spec"].get("holderIdentity", "")) for l in leases]
print(f"    Lease 数: {len(leases)} | 持有者: {holders}")
pods = subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                       "get", "pods", "-o", "json"], capture_output=True, text=True).stdout
pl = json.loads(pods)["items"]
op_pods = [p for p in pl
           if p["metadata"]["labels"].get("name") == "microservice-operator"
           and not p["metadata"].get("deletionTimestamp")]
ready = sum(1 for p in op_pods if all(c["ready"] for c in p["status"].get("containerStatuses", [])))
ok = len(leases) >= 1 and all(h for _, h in holders) and ready == 2
print(f"    operator 副本(过滤业务 pod): {ready}/{len(op_pods)}")
print(f"    双副本 Ready: {ready}/2 | 非_leader 副本处于待命")
print("    [ok] LeaderElection 生效" if ok else "    [FAIL] 租约/副本异常")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 4. webhook 拒绝/放行 -----------------------------
do_webhook() {
    step "webhook" "毕业三件套 ①: latest 镜像被拒, 合规 CR 放行"
    cat > /tmp/ms_bad.yaml <<EOF
apiVersion: platform.example.com/v1
kind: MicroService
metadata: { name: bad-service, namespace: $NS }
spec: { image: "nginx:latest", replicas: 2 }
EOF
    # 终点断言(传播窗口免疫): apiserver 的准入配置传播是异步的, 固定时点断言会
    # 撞窗口 —— 轮询直到 latest 被拒(被拒才断言信息, 被放行则删掉继续等)
    local denied=0 w=0 msg
    while [ $w -le 90 ]; do
        if kubectl --context kind-$CLUSTER apply -f /tmp/ms_bad.yaml 2>/tmp/ms_bad.err; then
            kubectl --context kind-$CLUSTER -n $NS delete microservice bad-service --wait=false >/dev/null 2>&1 || true
        else
            grep -q "denied" /tmp/ms_bad.err && denied=1 && break
        fi
        w=$((w+3)); sleep 3
    done
    if [ "$denied" -ne 1 ]; then
        echo "    [FAIL] 90s 内 latest 镜像始终被放行" >&2; return 1
    fi
    msg=$(grep -oE "denied the request.*" /tmp/ms_bad.err | head -1 | head -c 100)
    echo "    拒绝信息: $msg"

    # 正向: 合规 CR 放行, 四件套编排齐备(cm 因 sample 无 ConfigData 按设计跳过)
    kubectl --context kind-$CLUSTER apply -f config/samples/platform_v1_microservice.yaml >/dev/null
    python3 - <<'PY2' >&2
import subprocess, time
def get(kind, name):
    r = subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                        "get", kind, name, "-o", "json"], capture_output=True, text=True)
    return r.returncode == 0
ok = False
for _ in range(24):
    ok = get("deployments", "user-service") and get("services", "user-service") \
         and get("ingresses.networking.k8s.io", "user-service")
    if ok:
        break
    time.sleep(2.5)
print("    [ok] 合规 CR 放行, deploy/svc/ingress 编排齐备" if ok
      else "    [FAIL] 合规 CR 编排缺失(60s 未齐)")
raise SystemExit(0 if ok else 1)
PY2
}

# ----------------------------- 5. HPA 断言 -----------------------------
do_hpa() {
    step "hpa" "HPA 接管副本数: Deployment replicas=nil"
    python3 - <<'PY' >&2
import json, subprocess, time
hpa = json.loads(subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                                 "get", "horizontalpodautoscalers", "user-service", "-o", "json"],
                                capture_output=True, text=True).stdout)
spec = hpa["spec"]
print(f"    HPA: min={spec['minReplicas']} max={spec['maxReplicas']} target={spec['scaleTargetRef']['name']}")
dep = json.loads(subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                                 "get", "deployments", "user-service", "-o", "json"],
                                capture_output=True, text=True).stdout)
replicas = dep["spec"].get("replicas")
# ⚠️ 确定性口径: HPA 启用时 operator 不固定 replicas(创建为 nil→API 默认 1),
# HPA 控制器随即做 min 边界钳制: 1 < min → 强制拉回 min(无需指标) ——
# replicas == minReplicas 即"HPA 已接管"的实证。轮询等 HPA 控制器动作。
ok = False
for _ in range(24):
    if replicas is not None and replicas == spec["minReplicas"]:
        ok = True
        break
    time.sleep(5)
    dep = json.loads(subprocess.run(["kubectl", "--context", "kind-k8s-learn", "-n", "platform-system",
                                     "get", "deployments", "user-service", "-o", "json"],
                                    capture_output=True, text=True).stdout)
    replicas = dep["spec"].get("replicas")
print(f"    HPA: min={spec['minReplicas']} max={spec['maxReplicas']} | Deployment replicas={replicas}(=min, HPA 边界钳制)")
ok = ok and spec["minReplicas"] == 2 and spec["maxReplicas"] == 5
print("    [ok] HPA 接管副本数(边界钳制生效)" if ok else "    [FAIL]")
raise SystemExit(0 if ok else 1)
PY
}

# ----------------------------- 6. metrics 自监控 -----------------------------
do_metrics() {
    step "metrics" "毕业三件套 ③: operator /metrics 自监控"
    # 兜底: ns 在(前段已建); 若单跑本段而 ns 缺失则自建后部署
    kubectl --context kind-$CLUSTER get ns $NS >/dev/null 2>&1 \
        || bash ./microservice_check.sh deploy >/dev/null 2>&1
    kubectl --context kind-$CLUSTER -n $NS port-forward svc/microservice-operator-metrics 18080:8080 >/dev/null 2>&1 &
    local pf=$!
    sleep 3
    # ⚠️ 双层坑: ① controller-runtime 0.24 metrics server 默认 secure serving(https)
    # ② 默认带 authn/authz 过滤 —— 必须 SA token(且 SA 有 metrics-reader 授权)
    local token total
    token=$(kubectl --context kind-$CLUSTER -n $NS create token microservice-operator)
    total=$(curl -sk -m 5 -H "Authorization: Bearer $token" \
        "https://localhost:18080/metrics" | grep -cE "^controller_runtime_reconcile_total")
    kill $pf 2>/dev/null || true
    [ "$total" -ge 1 ] && echo "    [ok] controller_runtime_reconcile_total 等 operator 指标可拉" \
        || { echo "    [FAIL] metrics 缺失" >&2; return 1; }
}

# ----------------------------- 7. 清理 -----------------------------
do_clean() {
    step "clean" "删除 CR/部署 + finalizer 级联"
    kubectl --context kind-$CLUSTER -n $NS delete microservice user-service --wait=false >/dev/null 2>&1 || true
    kubectl --context kind-$CLUSTER delete -f deploy/ --wait=false >/dev/null 2>&1 || true
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        build)    do_build ;;
        deploy)   do_deploy ;;
        leader)   do_leader ;;
        webhook)  do_webhook ;;
        hpa)      do_hpa ;;
        metrics)  do_metrics ;;
        clean)    do_clean ;;
        all)      do_build; do_deploy; do_leader; do_webhook; do_hpa; do_metrics; do_clean ;;
        *) echo "可用: build | deploy | leader | webhook | hpa | metrics | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
