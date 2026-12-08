#!/usr/bin/env bash
# =============================================================================
# 11_ingress 演示脚本: 装 Controller -> 应用路由规则 -> 测试域名/路径路由 -> 清理
# 用法: ./ingress.sh [controller|apply|test|clean|all]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"
../../scripts/ensure_cluster.sh k8s-learn   # 锁定目标集群: 防多项目共用的上下文漂移
MANIFEST="manifests/ingress.yaml"
NAMESPACE="default"
CONTROLLER_NS="ingress-nginx"

# kind 官方维护的 ingress-nginx 清单 ( 针对 kind 优化, 用 hostPort 80/443 )
CONTROLLER_URL="https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml"
# 本地缓存路径 (github 直连不稳时, 手动下载一份放这里)
CONTROLLER_LOCAL="manifests/ingress-nginx-kind.yaml"

step() { echo; echo "=====> [$1] $2"; }

# ----------------------------- 1. 安装 Ingress Controller -----------------------------
do_controller() {
    step "controller" "安装 ingress-nginx (kind 专用清单)"
    if kubectl get namespace "${CONTROLLER_NS}" &>/dev/null; then
        echo "ingress-nginx 已存在, 跳过安装"
    else
        # ★ 镜像预载: registry.k8s.io 节点内直拉必失败 (国内网络实测),
        #   从清单提取全部 image: 引用, 经 load_images.sh 灌入所有节点
        local manifest_src="${CONTROLLER_LOCAL}"
        [ -f "${manifest_src}" ] || manifest_src="$(mktemp)"
        if [ ! -f "${CONTROLLER_LOCAL}" ]; then
            # github 直连可能超时; 失败时手动下载:
            #   curl -Lo ingress-nginx-kind.yaml ${CONTROLLER_URL}
            curl -fsSL --max-time 60 "https://gh-proxy.com/${CONTROLLER_URL}" \
                -o "${manifest_src}" || curl -fsSL --max-time 60 "${CONTROLLER_URL}" -o "${manifest_src}" \
                || { echo "!! 清单下载失败 (gh-proxy 与直连均不可用)" >&2; exit 1; }
        fi
        local imgs
        imgs=$(grep -oE 'image: "?[^"@[:space:]]+(@sha256:[a-f0-9]+)?"?' "${manifest_src}" \
            | sed -E 's/^image: "?//; s/"?$//' | sort -u)
        [ -n "${imgs}" ] && ../../scripts/load_images.sh ${imgs} \
            || echo "⚠️ 镜像预载失败, 节点将现场拉取 (可能较慢/失败)"
        kubectl apply -f "${manifest_src}"
    fi
    kubectl wait --namespace "${CONTROLLER_NS}" \
        --for=condition=ready pod \
        --selector=app.kubernetes.io/component=controller \
        --timeout=300s

    # webhook 就绪等待: 控制器 Pod Ready != admission webhook 可服务 ——
    # certgen Job 要先给 webhook 配置签好 CA, endpoint 编程也要几秒,
    # 而 apply 步骤创建的第一个 Ingress 就会调用 webhook, 不等必撞
    # "failed calling webhook ... connection refused"
    for j in ingress-nginx-admission-create ingress-nginx-admission-patch; do
        if kubectl get job "${j}" -n "${CONTROLLER_NS}" &>/dev/null; then
            kubectl wait --namespace "${CONTROLLER_NS}" \
                --for=condition=complete "job/${j}" --timeout=120s
        fi
    done
    ep=""
    for _ in $(seq 1 30); do
        ep=$(kubectl get endpointslice -n "${CONTROLLER_NS}" \
            -l kubernetes.io/service-name=ingress-nginx-controller-admission \
            -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null || true)
        if [ -n "${ep}" ]; then break; fi
        sleep 2
    done
    if [ -z "${ep}" ]; then
        echo "⚠️ admission endpoint 60s 未就绪, Ingress 创建可能要重试一次"
    fi

    step "controller" "访问方式说明"
    cat <<'EOF'
  kind 集群要在宿主机直接用 80/443 端口, 建集群时必须配 extraPortMappings:
    kind: Cluster
    nodes:
      - role: control-plane
        kubeadmConfigPatches:
          - |
            kind: InitConfiguration
            nodeRegistration:
              kubeletExtraArgs:
                node-labels: "ingress-ready=true"
        extraPortMappings:
          - containerPort: 80
            hostPort: 80
          - containerPort: 443
            hostPort: 443
  (需要重建集群才生效; 不重建也可用 port-forward 测试, 见 test 步骤)
EOF
}

# ----------------------------- 2. 应用路由规则 -----------------------------
do_apply() {
    step "apply" "部署两个后端 + 域名路由 + 路径路由 (ingress.yaml)"
    # apply 幂等; webhook 偶发未就绪导致 InternalError 时自动重试一次
    if ! kubectl apply -f "${MANIFEST}"; then
        echo "[retry] webhook 可能未就绪, 8s 后重试..."
        sleep 8
        kubectl apply -f "${MANIFEST}"
    fi
    kubectl rollout status deployment/web-a -n "${NAMESPACE}"
    kubectl rollout status deployment/web-b -n "${NAMESPACE}"
    kubectl get ingress -n "${NAMESPACE}"
    # HOSTS 列显示规则里的域名; ADDRESS 列是 Controller 的 LB 地址
}

# ----------------------------- 3. 测试路由 -----------------------------
do_test() {
    step "test" "确定 Controller 访问入口"
    # 优先节点 IP:port80 (kind 清单的 controller 用 hostPort), 失败提示 port-forward
    NODE_IP=$(kubectl get nodes -o jsonpath \
        '{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    BASE=""
    if [ -n "${NODE_IP}" ] && curl -s -o /dev/null --connect-timeout 3 "http://${NODE_IP}/"; then
        BASE="http://${NODE_IP}"
        echo "使用节点入口: ${BASE}"
    else
        echo "节点 80 端口不可达 (集群未配 extraPortMappings), 改用 port-forward..."
        kubectl port-forward -n "${CONTROLLER_NS}" svc/ingress-nginx-controller 18080:80 >/dev/null 2>&1 &
        PF_PID=$!
        sleep 3
        BASE="http://localhost:18080"
        echo "使用 port-forward 入口: ${BASE} (测试结束自动关闭)"
    fi

    step "test" "1) 域名路由: Host=a.example.com -> web-a"
    curl -s -H "Host: a.example.com" "${BASE}/" ; echo
    step "test" "2) 域名路由: Host=b.example.com -> web-b"
    curl -s -H "Host: b.example.com" "${BASE}/" ; echo
    step "test" "3) 路径路由: Host=example.com /a -> web-a"
    curl -s -H "Host: example.com" "${BASE}/a" ; echo
    step "test" "4) 路径路由: Host=example.com /b -> web-b"
    curl -s -H "Host: example.com" "${BASE}/b" ; echo

    # 关闭 port-forward
    [ -n "${PF_PID:-}" ] && kill "${PF_PID}" 2>/dev/null || true
}

# ----------------------------- 4. 清理 -----------------------------
do_clean() {
    step "clean" "删除路由与后端 (保留 ingress-nginx Controller)"
    kubectl delete -f "${MANIFEST}" --ignore-not-found --wait=true
    # 级联删除的 Pod 是异步的，等它们真正消失再收尾
    kubectl wait --for=delete pod -l app=web-a -n "${NAMESPACE}" --timeout=120s || true
    kubectl wait --for=delete pod -l app=web-b -n "${NAMESPACE}" --timeout=120s || true
    echo "(如需卸载 Controller: kubectl delete -n ${CONTROLLER_NS} --all)"
}

# ----------------------------- 入口 -----------------------------
main() {
    local target="${1:-all}"
    case "${target}" in
        controller) do_controller ;;
        apply)      do_apply ;;
        test)       do_test ;;
        clean)      do_clean ;;
        all)        do_controller; do_apply; do_test ;;
        *) echo "用法: $0 [controller|apply|test|clean|all]"; exit 1 ;;
    esac
}

main "$@"
