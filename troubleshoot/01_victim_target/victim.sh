#!/usr/bin/env bash
# =============================================================================
# victim 靶场生命周期: build(本地构建+装镜像) -> deploy(分层部署+等首跑)
#                      -> baseline(10 项体检) -> clean(整删整净)
# 前置: kubectl 当前 context 指向 k8s-learn（排障线共享集群）
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
step() { echo; echo "=====> [$1] $2"; }

CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE_ARCH="$(docker version --format '{{.Server.Arch}}')"
BINS="victim-db victim-api victim-web victim-fetch"

do_build() {
    step "build" "静态编译四组件 (linux/${NODE_ARCH}) 并构建镜像装入 kind:$CLUSTER"
    mkdir -p .build
    for b in $BINS; do
        GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o ".build/$b" "./src/${b#victim-}"
        docker build -q --build-arg BIN="$b" -t "$b:lab" .
    done
    # kind load 一次可带多个 <镜像:tag>
    kind load docker-image victim-db:lab victim-api:lab victim-web:lab victim-fetch:lab --name "$CLUSTER"
    echo "  ^ scratch 底座本地构建: 避开镜像源 blob 残缺（线级 README 环境纪律）"
}

do_deploy() {
    step "deploy" "分层部署 victim 靶场 (tier=0..3)"
    for f in manifests/00_ns.yaml manifests/10_db.yaml manifests/20_api.yaml manifests/30_web.yaml manifests/40_cron.yaml; do
        kubectl apply -f "$f"
    done
    kubectl -n victim rollout status sts/victim-db --timeout=90s
    kubectl -n victim rollout status deploy/victim-api --timeout=90s
    kubectl -n victim rollout status deploy/victim-web --timeout=90s

    step "deploy" "等 cron 首跑成功（最长 150s, schedule=每分钟）"
    for i in $(seq 1 30); do
        T="$(kubectl -n victim get cronjob victim-fetch -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null)"
        [ -n "$T" ] && break
        sleep 5
    done
    [ -n "${T:-}" ] || { echo "  ❌ 150s 内 cron 无成功记录, 查: kubectl -n victim get job,pod -l app=victim-fetch"; exit 1; }
    echo "  cron 首跑成功: $T"
}

do_baseline() {
    step "baseline" "10 项体检断言"
    ./baseline.sh
}

do_clean() {
    step "clean" "删除 victim namespace 并确认无残留"
    kubectl delete ns victim --ignore-not-found --wait=true
    kubectl get ns victim >/dev/null 2>&1 \
      && { echo "  ❌ ns 仍存在"; exit 1; } || echo "  ns victim 已删除, 集群回到实验前"
}

case "${1:-all}" in
    build) do_build ;; deploy) do_deploy ;; baseline) do_baseline ;; clean) do_clean ;;
    all) do_build; do_deploy; do_baseline ;;
    *) echo "可用: build | deploy | baseline | clean | all" >&2; exit 1 ;;
esac
