#!/usr/bin/env bash
# =============================================================================
# 监控栈部署与验证: install -> verify -> query -> alert -> clean
# =============================================================================
set -euo pipefail

cd "$(dirname "$0")"   # 切到实验根目录, 使 manifests/ 相对路径生效
../../scripts/ensure_cluster.sh k8s-learn   # 锁定目标集群: 防多项目共用的上下文漂移

step() { echo; echo "=====> [$1] $2"; }

# GitHub Pages front-matter (render_with_liquid) 会被 kubectl 当作无 apiVersion 的
# 第一个文档, 炸掉整个 apply —— 喂给 kubectl 前先剥掉头两行 front-matter
manifest_yaml() {
    awk '/^---$/{n++; if (n >= 2) print; next} n >= 2 {print}' manifests/monitoring.yaml
}

do_install() {
    step "install" "helm 安装 kube-prometheus-stack (含 Prometheus Operator/CRA/Grafana)"
    helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
    helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
        -n monitoring --create-namespace \
        --set grafana.adminPassword=admin \
        --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
        --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false --wait

    step "install" "部署示例应用 + ServiceMonitor + 告警规则"
    kubectl create ns monitoring-demo --dry-run=client -o yaml | kubectl apply -f -
    kubectl apply -f <(manifest_yaml)
}

do_verify() {
    step "verify" "组件就绪检查"
    kubectl -n monitoring get pods | grep -E 'prometheus|grafana|operator'
}

do_query() {
    step "query" "port-forward Prometheus 并查询 demo 指标"
    echo "  浏览器打开 http://localhost:9090"
    echo "  查询: demo_requests_total   /   up"
    echo "  (按 Ctrl-C 结束 port-forward 后继续 Grafana 步骤)"
    kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-prometheus 9090:9090

    step "query" "port-forward Grafana (admin/admin)"
    echo "  浏览器打开 http://localhost:3000 -> Dashboards 导入 1860 (Node Exporter Full)"
    echo "  (按 Ctrl-C 结束 port-forward, 脚本退出)"
    kubectl -n monitoring port-forward svc/prometheus-grafana 3000:80
}

do_alert() {
    step "alert" "查看已加载的告警/录制规则"
    kubectl -n monitoring-demo get prometheusrule metrics-demo-alerts -o yaml | grep -A3 'alert:\|record:' | head -12
    echo "  触发路径: PrometheusRule -> Operator 加载 -> Prometheus eval -> Alertmanager 路由"
}

do_clean() { kubectl delete ns monitoring-demo --ignore-not-found; }

case "${1:-all}" in
    install) do_install ;; verify) do_verify ;; query) do_query ;;
    alert)   do_alert   ;; clean)  do_clean ;;
    all)     do_install; do_verify ;;
esac
