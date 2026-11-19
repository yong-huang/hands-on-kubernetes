#!/usr/bin/env bash
# =============================================================================
# 项目 03 · ImagePullBackOff 家族
# 全部注入跑在一次性 chaos-pull kind 集群 + 双 registry（匿名/认证）上，
# 不碰共享 k8s-learn——node 级 certs.d 配置属于侵入式操作（线约定）。
#
#   ensure           建 chaos-pull 集群（certs.d 预配）+ 起双 registry + 推镜像
#   inject MISS|AUTH|PROTO   注入三类 pull 故障
#   state / logs     现象与第一现场（events 指纹）
#   hint             分层提示
#   verify           修复验收: 拉 kubelet wait Pod Ready（三种修复路径通吃）
#   clean            删 chaos 集群与 registry 容器，宿主机无残留
#
# 三型指纹（生产中真实发生的三个病）:
#   MISS  anonreg:5000/private/victim-web:nope   tag 不存在     -> not found
#   AUTH  authreg:5000/private/victim-web:lab    认证源无凭证   -> 401 unauthorized
#   PROTO anonreg2:5000/...                      源未声明 http  -> server gave HTTP response to HTTPS client
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
step() { echo; echo "=====> [$1] $2"; }

CLUSTER="chaos-pull"
NODE="$CLUSTER-control-plane"
REG_IMG="docker.m.daocloud.io/library/registry:2"
CERTS_DIR="$PWD/.certs.d"
POD="pull-test"
REG_PASS="labpass"

chaos_up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

gen_certsd() {
    # 注意: anonreg2 故意不声明——③ PROTO 型测的就是"未声明的源"
    mkdir -p "$CERTS_DIR"/{anonreg:5000,authreg:5000}
    rm -rf "$CERTS_DIR/anonreg2:5000"
    for h in anonreg:5000 authreg:5000; do
        cat > "$CERTS_DIR/$h/hosts.toml" <<EOF
server = "http://$h"
[host."http://$h"]
  capabilities = ["pull", "resolve"]
EOF
    done
    cat > "$CERTS_DIR"/kind.yaml <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry]
    config_path = "/etc/containerd/certs.d"
nodes:
- role: control-plane
  extraMounts:
  - hostPath: $CERTS_DIR
    containerPath: /etc/containerd/certs.d
EOF
}

registry_up() {
    htpasswd -Bbn admin "$REG_PASS" 2>/dev/null > "$CERTS_DIR/htpasswd"
    # kind 所有集群共享 "kind" 网络: 从节点容器动态探测真实网络名
    NET="$(docker inspect "$NODE" --format '{{range $k,$_ := .NetworkSettings.Networks}}{{$k}}{{end}}')"
    echo "registry 接入网络: $NET"
    # 匿名源: 双别名(anonreg/anonreg2)，PROTO 型用第二个别名(不在 certs.d 白名单)
    docker rm -f anonreg >/dev/null 2>&1 || true
    docker run -d --name anonreg --network "$NET" \
      -p 15001:5000 -p 15002:5000 \
      --network-alias anonreg --network-alias anonreg2 \
      "$REG_IMG" >/dev/null
    # 认证源
    docker rm -f authreg >/dev/null 2>&1 || true
    docker run -d --name authreg --network "$NET" \
      -p 15000:5000 \
      --network-alias authreg \
      -v "$CERTS_DIR/htpasswd:/auth/htpasswd" \
      -e REGISTRY_AUTH=htpasswd \
      -e REGISTRY_AUTH_HTPASSWD_REALM="victim realm" \
      -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd \
      "$REG_IMG" >/dev/null
    sleep 2
    echo "registry 就绪: anonreg:5000(匿名) anonreg2:5000(别名) authreg:5000(需认证)"
}

push_images() {
    step "push" "向两个 registry 推送 victim-web:lab（宿主机端口走 loopback）"
    docker tag victim-web:lab localhost:15001/private/victim-web:lab
    docker push localhost:15001/private/victim-web:lab >/dev/null
    echo "$REG_PASS" | docker login localhost:15000 -u admin --password-stdin >/dev/null
    docker tag victim-web:lab localhost:15000/private/victim-web:lab
    docker push localhost:15000/private/victim-web:lab >/dev/null
    docker logout localhost:15000 >/dev/null
    echo "已推送: anonreg 与 authreg 的 private/victim-web:lab"
}

do_ensure() {
    step "ensure" "chaos-pull 集群与双 registry"
    gen_certsd
    if ! chaos_up; then
        kind create cluster --config "$CERTS_DIR/kind.yaml" --wait 60s 2>&1 | tail -1
    else
        echo "chaos-pull 已存在，复用"
    fi
    registry_up
    push_images
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    kubectl get nodes
}

wait_pull_fail() {
    # 等 Pod 进入 ErrImagePull/ImagePullBackOff（events 出现 Failed 并带具体原因）
    for i in $(seq 1 30); do
        TXT="$(kubectl get pod "$POD" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)"
        case "$TXT" in ErrImagePull|ImagePullBackOff)
            echo "现象成立: $TXT"; return 0 ;;
        esac
        sleep 3
    done
    echo "⚠️ 90s 内未进入 pull 失败态，当前: ${TXT:-未知}"; return 1
}

apply_pod() {  # $1 = 完整镜像引用
    kubectl delete pod "$POD" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    # imagePullPolicy 必须 Always：IfNotPresent 会命中节点缓存的旧镜像，pull 类故障就看不到了
    kubectl run "$POD" --image="$1" --restart=Never --overrides='{
      "spec":{"containers":[{"name":"pull-test","image":"'"$1"'","imagePullPolicy":"Always"}]}
    }' >/dev/null
}

do_inject() {
    local t="${1:?用法: inject MISS|AUTH|PROTO}"
    if ! chaos_up; then step "preflight" "chaos-pull 不存在，先自动 ensure"; do_ensure; fi
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    case "$t" in
        MISS)   IMG="anonreg:5000/private/victim-web:nope" ;;
        AUTH)   IMG="authreg:5000/private/victim-web:lab" ;;
        PROTO)  IMG="anonreg2:5000/private/victim-web:lab" ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    step "inject" "$t -> $IMG"
    apply_pod "$IMG"
    wait_pull_fail
    echo "开始排查: ./imagepull.sh state && ./imagepull.sh logs，卡住用 ./imagepull.sh hint"
}

do_state() {
    step "state" "Pod 状态（注意 RESTARTS 与 READY：pull 类故障 restartCount 恒为 0）"
    kubectl get pod "$POD" 2>/dev/null || true
    kubectl get pod "$POD" -o jsonpath='restarts={.status.containerStatuses[0].restartCount} lastState={.status.containerStatuses[0].lastState}{"\n"}' 2>/dev/null || true
}

do_logs() {
    step "logs" "第一现场: kubelet 的 pull 事件文本（ErrImagePull 首次 + BackOff 退避期）"
    kubectl describe pod "$POD" 2>/dev/null | sed -n '/Events:/,$p' | grep -E "Pulling|ErrImagePull|ImagePullBackOff|Failed|Back-off" | tail -6
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) pull 类故障的第一现场只有一处: describe 的 Events 文本。kubelet 会把 registry
    的原始应答抄进来——错误原文就是病因。
 2) 分流: 事件里 registry 说的是哪句话？
    - "not found"/"manifest unknown" -> 源应答了但没这个东西: 是 tag 写错还是 repo 写错？
      用 docker manifest inspect 对照"正确的名字"验证哪个环节错了
    - "unauthorized: authentication required" -> 源活着且认出了你，但你没带凭证:
      谁负责带凭证？（node 侧 hosts.toml 还是 Pod 侧 imagePullSecrets）
    - "server gave HTTP response to HTTPS client" -> 你的容器运行时根本没按对方
      期望的协议说话: 节点有没有把这个源声明成 http？（certs.d/hosts.toml）
 3) 修复验证的唯一标准: Pod Ready。三种病三种修法，都能到 Ready。
EOF
}

do_verify() {
    step "verify" "修复验收: Pod Ready（三种修复路径通吃——改对名字/配好凭证/声明 http 源）"
    for i in $(seq 1 20); do
        PHASE="$(kubectl get pod "$POD" -o jsonpath='{.status.containerStatuses[0].state.running}' 2>/dev/null)"
        [ "$PHASE" != "" ] && { echo "Pod Running，拉取成功"; ./chaos-ok; return 0; }
        sleep 3
    done
    echo "❌ 60s 内 Pod 未 Ready，检查 ./imagepull.sh logs"; exit 1
}

chaos-ok() { echo "chaos-pull 集群保留（./imagepull.sh clean 删除）"; }

do_clean() {
    step "clean" "删除 chaos 集群与 registry 容器"
    kind delete cluster --name "$CLUSTER" 2>&1 | tail -1 || true
    docker rm -f anonreg authreg >/dev/null 2>&1 || true
    echo "$REG_PASS" | docker logout localhost:15000 >/dev/null 2>&1 || true
    echo "宿主机残留检查:"; docker ps -a --format '{{.Names}}' | grep -E "authreg|anonreg" || echo "  无 registry 容器残留"
}

case "${1:-}" in
    ensure) do_ensure ;; registry) registry_up ;; push) push_images ;;
    inject) do_inject "${2:-}" ;; state) do_state ;; logs) do_logs ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -14; exit 1 ;;
esac
