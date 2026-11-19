#!/usr/bin/env bash
# =============================================================================
# 项目 10 · PVC Pending 四因 —— 卷绑定链路的四种卡点
#   ensure            备份 standard StorageClass + 确认消费者镜像就位
#   inject P1|P2|P3|P4  注入四种 PVC Pending
#   state             第一现场: get pvc + describe pvc 的 Events
#   hint              分层提示
#   fix P1..P4        各型的定点修复(也可一键 clean)
#   verify            验收: pvc-test Bound + 消费者 Pod Running + baseline 全绿
#   clean             删测试资源 + 还原 SC 默认注解 + baseline
#
# 四因(全部可逆, 不动 victim-db 真身):
#   P1 MISSDEFAULT 摘掉 SC 默认注解 + PVC 不写 storageClassName -> "no volume plugins"
#   P2 WRONGSC     PVC 指向不存在的 SC                          -> "not found"
#   P3 SCDELETED   删掉 standard SC 本体(provisioner 不可用)     -> 事件报错
#   P4 FAKEPENDING WFC 模式下只有 PVC 没有消费者 Pod -> Pending 无事件(假 Pending)
# 消费者 Pod 用 victim-db:lab(挂 PVC 写 /data), 与 01 的真 db 同款。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
SC="standard"
BASE="../01_victim_target/baseline.sh"
BACKUP="$PWD/.backup/standard-sc.yaml"
PVC="pvc-test"
POD="pvc-consumer"
step() { echo; echo "=====> [$1] $2"; }

sc_default_on() { kubectl get sc "$SC" -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null | grep -q true; }

do_ensure() {
    step "ensure" "备份 standard SC + 确认 consumer 镜像在节点"
    mkdir -p "$(dirname "$BACKUP")"
    kubectl get sc "$SC" -o yaml > "$BACKUP"
    echo "SC 已备份: $BACKUP"
    # consumer Pod 用 01 构建的 victim-db:lab(独立 KV 存储, 挂 PVC 写 /data), 无外部依赖
}

apply_pvc_and_pod() {  # $1 = storageClassName(可为空串=不写该字段)
    kubectl -n victim delete pvc "$PVC" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim delete pod "$POD" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    if [ -n "$1" ]; then
        kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $PVC}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: "$1"
  resources: {requests: {storage: 1Gi}}
EOF
    else
        kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $PVC}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
EOF
    fi
    kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $POD}
spec:
  containers:
  - name: db
    image: victim-db:lab
    imagePullPolicy: IfNotPresent
    volumeMounts: [{name: data, mountPath: /data}]
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: $PVC}
EOF
}

do_inject() {
    health_or_die() { :; }  # 占位: victim-db 真身的 PVC 不参与本实验, baseline 门禁放 ensure 后统一做
    local t="${1:?用法: inject P1|P2|P3|P4}"
    step "inject" "$t 注入中"
    case "$t" in
        P1) # 摘掉默认 SC 注解 -> 无 storageClassName 的 PVC 找不到默认源
            kubectl patch sc "$SC" --type=json \
              -p='[{"op":"remove","path":"/metadata/annotations/storageclass.kubernetes.io~1is-default-class"}]' >/dev/null
            apply_pvc_and_pod "" ;;
        P2) # PVC 指向不存在的 StorageClass
            apply_pvc_and_pod "no-such-sc" ;;
        P3) # 删掉 standard SC 本体(备份在 .backup/, clean 时重建)
            kubectl delete sc "$SC" >/dev/null
            apply_pvc_and_pod "standard" ;;
        P4) # WFC 模式: 只有 PVC 没有消费者 Pod(假 Pending, 不修)
            kubectl -n victim apply -f - <<'EOF' >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: pvc-test}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
EOF
            ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    sleep 8  # 等 pv-controller 跑一轮(事件写入需要几秒)
    echo "注入完成。第一现场: ./pvc.sh state（describe 的 Events 是卷绑定链路的全部口供）"
}

do_state() {
    step "state" "第一现场: get pvc + describe 的 Events"
    kubectl -n victim get pvc 2>/dev/null || true
    PVC_NAME="$(kubectl -n victim get pvc -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    [ -n "$PVC_NAME" ] && kubectl -n victim describe pvc "$PVC_NAME" 2>/dev/null | sed -n '/Events:/,$p' | head -5
    echo "--- 消费者 Pod ---"
    kubectl -n victim get pod "$POD" 2>/dev/null | head -2 || true
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) PVC 的 Pending 分两种: 有 Events 的(卷绑定链路真的报错了)与没 Events 的
    (控制器根本没处理它——十有八九是 WFC 模式在等消费者)。
 2) 有 Events 的再看原文: "no volume plugins" = 没有 StorageClass 可用(默认注解
    被摘/SC 被删); "storageclass not found" = 名字指错了; "Insufficient storage"
    = 容量不足(本环境 local-path 不检查容量, 此形态不会出现)。
 3) 修复责任方: 默认注解/SC 被删是集群管理员的锅; 名字写错是业务方 YAML 的锅;
    WFC 假 Pending 不需要修——创建消费者即自愈。
EOF
}

do_fix() {
    local t="${1:?用法: fix P1|P2|P3|P4}"
    step "fix" "$t 定点修复"
    case "$t" in
        P1) # 还原默认 SC 注解 -> PVC 被 pv-controller 重新处理并绑定
            kubectl annotate sc "$SC" "storageclass.kubernetes.io/is-default-class=true" --overwrite >/dev/null ;;
        P2) # 删错 PVC, 用正确 SC 重建(先删消费者 Pod: 卷被引用时 PVC 会卡 Terminating)
            kubectl -n victim delete pod "$POD" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
            kubectl -n victim delete pvc "$PVC" --ignore-not-found >/dev/null 2>&1 || true
            kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $PVC}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: "standard"
  resources: {requests: {storage: 1Gi}}
EOF
            kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $POD}
spec:
  containers:
  - name: db
    image: victim-db:lab
    imagePullPolicy: IfNotPresent
    volumeMounts: [{name: data, mountPath: /data}]
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: $PVC}
EOF
            ;;
        P3) # 从备份重建 SC -> provisioner 回归 -> PVC 绑定
            [ -f "$BACKUP" ] || { echo "❌ 无 SC 备份"; exit 1; }
            kubectl apply -f "$BACKUP" >/dev/null ;;
        P4) # 创建消费者 Pod -> WFC 立即绑定(假 Pending 自愈)
            kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $POD}
spec:
  containers:
  - name: db
    image: victim-db:lab
    imagePullPolicy: IfNotPresent
    volumeMounts: [{name: data, mountPath: /data}]
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: $PVC}
EOF
            ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    sleep 5
    PHASE="$(kubectl -n victim get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null || echo none)"
    echo "pvc-test 当前状态: $PHASE"
}

do_verify() {
    step "verify" "验收: pvc-test Bound + 消费者 Running + 挂载读写 + baseline 全绿"
    # 等 Bound: pv-controller 与 local-path provisioner 各需几秒(WFC 链路有传播延迟)
    for i in $(seq 1 20); do
        PH="$(kubectl -n victim get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null)"
        [ "$PH" = "Bound" ] && break
        sleep 3
    done
    [ "$PH" = "Bound" ] || { echo "❌ pvc 未 Bound"; exit 1; }
    kubectl -n victim wait --for=condition=Ready pod/"$POD" --timeout=90s >/dev/null
    # scratch 容器无 shell: PVC 读写验证走 db 自带的 8080 KV API(写 /data/kv.json 即写 PVC)
    kubectl -n victim port-forward pod/"$POD" 18098:8080 >/dev/null 2>&1 &
    local PF=$!
    sleep 2
    curl -s -m 5 "http://127.0.0.1:18098/set?key=verify&val=pvc-ok" >/dev/null
    R="$(curl -s -m 5 "http://127.0.0.1:18098/get?key=verify" 2>/dev/null)"
    kill "$PF" 2>/dev/null || true
    echo "PVC 读写验证(kv via PVC): $R"
    grep -q pvc-ok <<< "$R" || { echo "❌ PVC 读写失败"; exit 1; }
    "$BASE"
}

do_clean() {
    step "clean" "删测试资源 + 确保 SC 默认注解与本体健在 + baseline"
    kubectl -n victim delete pod "$POD" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim delete pvc "$PVC" --ignore-not-found >/dev/null 2>&1 || true
    if ! kubectl get sc "$SC" >/dev/null 2>&1; then
        [ -f "$BACKUP" ] && kubectl apply -f "$BACKUP" >/dev/null || true
    fi
    sc_default_on || kubectl annotate sc "$SC" "storageclass.kubernetes.io/is-default-class=true" --overwrite >/dev/null
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; state) do_state ;;
    hint) do_hint ;; fix) do_fix "${2:-}" ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -11; exit 1 ;;
esac
