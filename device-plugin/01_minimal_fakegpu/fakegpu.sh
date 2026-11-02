#!/usr/bin/env bash
# =============================================================================
# Device Plugin 最小闭环: build(编译+装镜像) -> install(部署插件) -> verify(节点
#   出现假卡) -> run(Pod 申请 1 卡, 验证 Allocate 注入) -> pitfall(关流归零对照)
#   -> clean
# 前置: kind 集群已就绪(labs/01), kubectl 当前 context 指向它
# =============================================================================
set -euo pipefail

cd "$(dirname "$0")"   # 切到实验根目录, 使 manifests/ 相对路径生效
step() { echo; echo "=====> [$1] $2"; }

# 从当前 context 推导 kind 集群名: kind-xxx -> xxx (kind load 镜像时要用)
CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
NODE_ARCH="$(docker version --format '{{.Server.Arch}}')"   # kind 节点架构, 交叉编译目标

do_build() {
    step "build" "静态编译插件与测试负载 (linux/${NODE_ARCH}), 构建镜像并装入 kind"
    # 产物统一进 .build/：若放在仓库根，会与 envprint/ 目录同名，COPY 会复制目录而非文件
    mkdir -p .build
    GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o .build/deviceplugin .
    GOOS=linux GOARCH="${NODE_ARCH}" CGO_ENABLED=0 go build -o .build/envprint ./envprint
    docker build -q -t fakegpu-plugin:lab .
    docker build -q -f Dockerfile.envprint -t dp-envprint:lab .
    kind load docker-image fakegpu-plugin:lab dp-envprint:lab --name "$CLUSTER"
    echo "  ^ scratch 底座的本地构建镜像: 避开镜像源 blob 残缺导致的 load 失败"
}

do_install() {
    step "install" "部署插件 DaemonSet (tier=1)"
    kubectl apply -f manifests/10_plugin.yaml
    kubectl -n kube-system rollout status ds/fakegpu-plugin --timeout=60s

    step "install" "等插件完成注册与首次 ListAndWatch 上报"
    # 不裸 sleep 等猜测值: 轮询 allocatable 直到"每个节点"都到 8
    # (用 min 而非 sum: jq 的 add 对字符串做拼接; 且求和会被其他节点掩盖个别节点未刷新)
    for i in $(seq 1 45); do
        N="$(kubectl get node -o json | jq -r '[.items[].status.allocatable["example.com/fakegpu"] // 0 | tonumber] | min')"
        [ "$N" -ge 8 ] 2>/dev/null && break
        sleep 2
    done
    [ "${N:-0}" -ge 8 ] || { echo "  ❌ 90s 内未实现全节点 fakegpu=8, 查日志: kubectl -n kube-system logs ds/fakegpu-plugin"; exit 1; }
}

do_verify() {
    step "verify" "节点 allocatable 出现 8 张假卡"
    kubectl get nodes -o json | \
      jq -r '.items[] | "\(.metadata.name)\tfakegpu=\(.status.allocatable["example.com/fakegpu"] // 0)"'
    echo "  ^ 与 labs/31 直接 patch node status 不同: 这份数字由 kubelet 经 gRPC 从插件处取到"
}

do_run() {
    step "run" "部署申请 1 卡的验收 Pod (tier=2), 等 Succeeded"
    kubectl apply -f manifests/20_pod_gpu.yaml
    # 注意: Pod 没有 Succeeded 这个 condition(条件只有 Ready/PodScheduled 等),
    # 必须用 jsonpath 断言 phase, 否则永远超时
    kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/ask-one-gpu --timeout=120s

    step "run" "查看 Pod 环境变量: Allocate 注入的 FAKE_GPU_IDS"
    kubectl logs ask-one-gpu | grep '^FAKE_GPU_IDS='
    echo "  ^ 出现 [fakegpu-N] = kubelet 真实回调了插件的 Allocate 并注入了环境变量"
}

do_pitfall() {
    step "pitfall" "踩坑对照: STREAM_MODE=close (ListAndWatch 发完清单就关流)"
    kubectl -n kube-system set env ds/fakegpu-plugin STREAM_MODE=close
    kubectl -n kube-system rollout status ds/fakegpu-plugin --timeout=60s

    # 流关闭后 kubelet 清零容量需要 1-2 个 node status 周期, 轮询等待"所有节点"归零
    for i in $(seq 1 30); do
        N="$(kubectl get node -o json | jq -r '[.items[].status.allocatable["example.com/fakegpu"] // 0 | tonumber] | max')"
        [ "$N" -eq 0 ] 2>/dev/null && break
        sleep 2
    done
    kubectl get nodes -o json | \
      jq -r '.items[] | "\(.metadata.name)\tfakegpu=\(.status.allocatable["example.com/fakegpu"] // 0)"'
    echo "  ^ 容量归 0: kubelet 把'流已关闭'理解为插件已死——ListAndWatch 必须保持打开"

    step "pitfall" "恢复 hold 模式, 容量应自行回到 8"
    kubectl -n kube-system set env ds/fakegpu-plugin STREAM_MODE=hold
    kubectl -n kube-system rollout status ds/fakegpu-plugin --timeout=60s
    for i in $(seq 1 45); do
        N="$(kubectl get node -o json | jq -r '[.items[].status.allocatable["example.com/fakegpu"] // 0 | tonumber] | min')"
        [ "$N" -ge 8 ] 2>/dev/null && break
        sleep 2
    done
    echo "  恢复后全节点最小值 fakegpu=${N:-0} (预期 8)"
}

do_clean() {
    step "clean" "清理 Pod 与插件, 恢复节点状态"
    kubectl delete -f manifests/20_pod_gpu.yaml --ignore-not-found
    kubectl delete -f manifests/10_plugin.yaml --ignore-not-found
    # 插件删除后 kubelet 会把容量清到 0, 但资源键可能残留为 0 值——补一刀删掉键本身
    for n in $(kubectl get nodes -o name); do
        kubectl patch "$n" --subresource=status --type=json \
          -p='[{"op":"remove","path":"/status/allocatable/example.com~1fakegpu"}]' 2>/dev/null || true
        kubectl patch "$n" --subresource=status --type=json \
          -p='[{"op":"remove","path":"/status/capacity/example.com~1fakegpu"}]' 2>/dev/null || true
    done
    kubectl get nodes -o json | jq -r '.items[].status.allocatable | has("example.com/fakegpu")' | sort -u
    echo "  ^ 输出 false = 资源键已从节点状态移除, 集群回到实验前"
}

case "${1:-all}" in
    build) do_build ;; install) do_install ;; verify) do_verify ;;
    run) do_run ;; pitfall) do_pitfall ;; clean) do_clean ;;
    all) do_build; do_install; do_verify; do_run; do_pitfall ;;
    *) echo "可用: build | install | verify | run | pitfall | clean | all" >&2; exit 1 ;;
esac
