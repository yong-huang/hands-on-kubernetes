#!/usr/bin/env bash
# ============================================================
# 通用镜像预载脚本(离线兜底): 仅当 containerd 镜像源不可用时使用
# 说明: 集群创建时已通过 scripts/kind-cluster.sh 注入 containerd 镜像源,
#       节点可直接拉镜像, 正常情况下无需本脚本。
# 流程: 宿主机从镜像源拉取 -> docker save | ctr import 灌入所有节点
#       -> 逐节点校验, 有缺失则以非零码退出
# 用法: ./load_images.sh [image1 image2 ...]   (无参数时加载下面默认列表)
# ============================================================
set -euo pipefail

CLUSTER_NAME="k8s-learn"
MIRROR="docker.m.daocloud.io"

# 系列所有项目用到的镜像 (library/ 前缀可省)
DEFAULT_IMAGES=(
    nginx:alpine
    nginx:1.25
    nginx:1.25-alpine
    nginx:1.26
    nginx:1.27
    busybox:1.36
    busybox:1.37
    perl:5.34
    mysql:8.0
    curlimages/curl:8.8.0
)

IMAGES=("$@")
[ ${#IMAGES[@]} -eq 0 ] && IMAGES=("${DEFAULT_IMAGES[@]}")

# ---- docker context 自适应 -------------------------------
# kind 集群跑在哪个 daemon 里 (OrbStack / Docker Desktop / colima ...),
# 就用哪个 context 操作; 当前 context 看不到集群容器时自动探测 orbstack
SEED_NODE="${CLUSTER_NAME}-control-plane"
DOCKER=(docker)
if ! docker ps --format '{{.Names}}' | grep -qx "${SEED_NODE}"; then
    if docker --context orbstack ps --format '{{.Names}}' 2>/dev/null | grep -qx "${SEED_NODE}"; then
        DOCKER=(docker --context orbstack)
        echo "[info] 当前 docker context 看不到集群, 已自动切换到 orbstack context"
    else
        echo "[error] 当前 docker context 与 orbstack 里都找不到集群 ${CLUSTER_NAME}, 请先创建" >&2
        exit 1
    fi
fi

# 镜像源路径: nginx:1.25 -> docker.m.daocloud.io/library/nginx:1.25
#             curlimages/curl:8.8.0 -> docker.m.daocloud.io/curlimages/curl:8.8.0
#             registry.k8s.io/x/y -> k8s.m.daocloud.io/x/y (daocloud 专用 K8s 源)
#             ghcr.io/x/y -> ghcr.m.daocloud.io/x/y; quay.io/x/y -> quay.m.daocloud.io/x/y
mirror_ref() {
    local img="$1"
    if [[ "$img" == registry.k8s.io/* ]]; then
        echo "k8s.m.daocloud.io/${img#registry.k8s.io/}"
    elif [[ "$img" == ghcr.io/* ]]; then
        echo "ghcr.m.daocloud.io/${img#ghcr.io/}"
    elif [[ "$img" == quay.io/* ]]; then
        echo "quay.m.daocloud.io/${img#quay.io/}"
    elif [[ "$img" == */* ]]; then
        echo "${MIRROR}/${img}"
    else
        echo "${MIRROR}/library/${img}"
    fi
}

# ctr 内的完整引用: nginx:1.25 -> docker.io/library/nginx:1.25
#                  curlimages/curl -> docker.io/curlimages/curl
#                  registry.k8s.io/x/y、reg.kyverno.io/x/y、mirror.gcr.io/x/y -> 原样保留
# 判据: 没有斜杠 = 官方镜像 (补 library); 有斜杠时第一段含 ./: 才是 registry 域名
# (注意: nginx:1.14.2 这类"名字里带版本号点号"的串里没有斜杠, 走第一分支)
cri_ref() {
    local img="$1" host
    if [[ "$img" != */* ]]; then
        echo "docker.io/library/${img}"
        return
    fi
    host="${img%%/*}"
    if [[ "$host" == *.* || "$host" == *:* || "$host" == "localhost" ]]; then
        echo "${img}"
    else
        echo "docker.io/${img}"
    fi
}

FAILED=()

echo "==== 1. 宿主机拉取镜像 (镜像源 ${MIRROR}) ===="
for img in "${IMAGES[@]}"; do
    if "${DOCKER[@]}" image inspect "${img}" >/dev/null 2>&1; then
        echo "[skip] ${img} 已存在"
        continue
    fi
    ref="$(mirror_ref "${img}")"
    echo "[pull] ${ref}"
    if "${DOCKER[@]}" pull -q "${ref}"; then
        "${DOCKER[@]}" tag "${ref}" "${img}"
    else
        echo "[warn] ${img} 拉取失败" >&2
        FAILED+=("${img}")
    fi
done

echo "==== 2. 获取集群节点 ===="
# 节点列表按 CLUSTER_NAME 的上下文取, 不受当前 kubectl 上下文漂移影响
# (多项目共用本机 daemon 时, 当前上下文可能正指向别的集群 —— 2026-10-28 实测踩过:
#  预载跑着跑着上下文被切走, 镜像灌进了别人的集群)
NODES=$(kubectl --context "kind-${CLUSTER_NAME}" get nodes \
    -o jsonpath='{.items[*].status.addresses[?(@.type=="Hostname")].address}' 2>/dev/null || true)
[ -z "$NODES" ] && { echo "[error] 拿不到集群 ${CLUSTER_NAME} 的节点 (上下文 kind-${CLUSTER_NAME} 不可用?), 集群是否在运行?"; exit 1; }
echo "节点: ${NODES}"

echo "==== 3. 导入镜像到所有节点 ===="
for img in "${IMAGES[@]}"; do
    "${DOCKER[@]}" image inspect "${img}" >/dev/null 2>&1 || continue
    echo "[load] ${img}"
    for n in ${NODES}; do
        "${DOCKER[@]}" save "${img}" | "${DOCKER[@]}" exec --privileged -i "${n}" \
            ctr --namespace=k8s.io images import - >/dev/null 2>&1 \
            && echo "  -> ${n} OK" || { echo "  -> ${n} FAILED" >&2; FAILED+=("${img}@${n}"); }
    done
done

echo "==== 4. 逐节点校验 ===="
MISSING=()
for n in ${NODES}; do
    refs=$("${DOCKER[@]}" exec "${n}" ctr --namespace=k8s.io images list -q 2>/dev/null)
    for img in "${IMAGES[@]}"; do
        grep -qx "$(cri_ref "${img}")" <<<"$refs" || MISSING+=("${img}@${n}")
    done
done
if [ ${#MISSING[@]} -gt 0 ]; then
    echo "[error] 以下镜像在节点上缺失:" >&2
    printf '  %s\n' "${MISSING[@]}" >&2
    exit 1
fi
echo "全部镜像在所有节点就绪"

# 宿主机拉取失败但镜像已在节点上的情况不算失败 (例如之前已灌过)
if [ ${#FAILED[@]} -gt 0 ]; then
    echo "[warn] 宿主机拉取/导入失败过: ${FAILED[*]} (节点已齐全则无碍)" >&2
fi
