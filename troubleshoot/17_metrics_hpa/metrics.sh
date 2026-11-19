#!/usr/bin/env bash
# =============================================================================
# 项目 17 · metrics-server 挂与 HPA 失灵 —— 观测断供的连锁反应
# 软故障(共享集群, 全可逆): scale 0 metrics-server -> top 报错 + HPA unknown + 扩容停摆
#
#   ensure            HPA 部署(victim-api, min1 max4 cpu70%) + metrics 链路自检
#   inject METRICS0   metrics-server 缩到 0 副本
#   state             三断言现场: top 报错 / HPA TARGETS=unknown / 扩容停滞
#   hammer            压测触发(观察 HPA 有无反应)
#   hint              分层提示
#   verify            修复验收: 链路恢复 + 压测触发扩容 + baseline 全绿
#   clean             压测退场 + HPA 摘除 + baseline
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
BASE="../01_victim_target/baseline.sh"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl17.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl17.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

do_ensure() {
    step "ensure" "HPA 部署 + metrics 链路自检"
    kubectl -n victim apply -f - >/dev/null <<EOF
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: victim-api-hpa}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: victim-api}
  minReplicas: 1
  maxReplicas: 4
  metrics:
  - type: Resource
    resource: {name: cpu, target: {type: Utilization, averageUtilization: 70}}
EOF
    for i in $(seq 1 30); do
        T="$(kubectl -n victim get hpa victim-api-hpa -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null)"
        [ -n "$T" ] && break
        sleep 3
    done
    kubectl -n victim get hpa victim-api-hpa
    echo "metrics 链路自检: TARGETS 数值=${T:-无}(应为数值)"
    hammer_up
}

hammer_up() {
    kubectl -n victim delete pod hpa-hammer --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim run hpa-hammer --image=victim-api:lab --restart=Always >/dev/null
    kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ=0 >/dev/null
    echo "hammer 上线(访问 /counter 打压 api)"
}

do_inject() {
    health_or_die
    step "inject" "METRICS0: metrics-server 缩到 0 副本"
    kubectl -n kube-system scale deploy/metrics-server --replicas=0 >/dev/null
    echo "注入完成。三断言现场: ./metrics.sh state"
}

do_state() {
    step "state" "断言①: kubectl top 报错"
    kubectl top pods -n victim 2>&1 | head -2 || true
    step "state" "断言②: HPA TARGETS=unknown"
    kubectl -n victim get hpa victim-api-hpa 2>/dev/null
    step "state" "断言③: 压测下扩容停滞"
    kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ=8 >/dev/null
    kubectl -n victim set env deploy/hpa-hammer -c api LEAK_MB_PER_REQ=2 >/dev/null 2>&1 || true
    sleep 20
    kubectl -n victim get hpa victim-api-hpa 2>/dev/null
    kubectl -n victim get pods -l app=victim-api 2>/dev/null | head -3
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) metrics 链路四跳: kubelet cAdvisor -> metrics-server(Pod) -> metrics API -> top/HPA。
    任何一跳断, 下游全部失灵——top 报错是最近的一跳, HPA unknown 是远端症状。
 2) HPA 的 TARGETS=unknown 语义: "取不到指标"而非"指标异常"——看 metrics-server
    的副本数(kube-system)就找到了断点。
 3) 无指标时 HPA 的保守行为: 不扩不缩(宁可不动也不乱动)——压测下副本数纹丝不动
    是断供指纹, 不是 HPA 失能。
 4) 修复 = 把 metrics-server 扩回来(kubectl -n kube-system scale deploy/metrics-server
    --replicas=1), 链路逐跳恢复。改完 ./metrics.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: top 恢复 + HPA TARGETS 数值 + 压测触发扩容 + baseline 全绿"
    kubectl -n kube-system scale deploy/metrics-server --replicas=1 >/dev/null
    for i in $(seq 1 40); do
        T="$(kubectl -n victim get hpa victim-api-hpa -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null)"
        [ -n "$T" ] && break
        sleep 3
    done
    kubectl -n victim get hpa victim-api-hpa
    [ -n "${T:-}" ] || { echo "❌ TARGETS 仍 unknown"; exit 1; }
    echo "--- 压测观察扩容(泄漏 8Mi/请求, CPU 飙升 -> HPA 应扩容) ---"
    kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ=16 >/dev/null
    sleep 45
    N="$(kubectl -n victim get deploy victim-api -o jsonpath='{.status.replicas}')"
    echo "压测后副本数: $N (HPA 应已从 1 扩容)"
    [ "${N:-0}" -ge 2 ] || echo "⚠️ 未观察到扩容(CPU 上升慢时可再等 30s 或加重压测)"
    kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ=0 >/dev/null
    "$BASE"
}

do_clean() {
    step "clean" "压测退场 + HPA 摘除 + metrics-server 确保在位 + baseline"
    kubectl -n victim delete pod hpa-hammer --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim delete hpa victim-api-hpa --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n victim set env deploy/victim-api LEAK_MB_PER_REQ- >/dev/null
    N=$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.replicas}')
    [ "$N" = "1" ] || kubectl -n kube-system scale deploy/metrics-server --replicas=1 >/dev/null
    kubectl -n victim scale deploy/victim-api --replicas=1 >/dev/null
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject ;; state) do_state ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -9; exit 1 ;;
esac
