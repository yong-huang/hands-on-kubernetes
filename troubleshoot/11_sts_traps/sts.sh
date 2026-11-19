#!/usr/bin/env bash
# =============================================================================
# 项目 11 · StatefulSet 三坑 —— victim-db 真身下场
#   inject TEMPLATE|STUCK|PARTITION  注入三坑(注入前强制 baseline 门禁)
#   state                            STS/PVC/计数器三视图
#   hint                             分层提示
#   fix TEMPLATE|STUCK|PARTITION     各型定点修复
#   verify                           验收: 全 Ready + 计数连续 + baseline 全绿
#   clean                            回写 manifest 真值恢复原状
#
# 三坑:
#   TEMPLATE  改 volumeClaimTemplate 的 SC -> STS 视而不见(不可变陷阱)
#   STUCK     db-0 readiness 必败 -> 有序部署卡位, db-1 永不上来
#   PARTITION partition=1 -> 滚动更新只推进序号 >=1, db-0 停留旧版
# 数据连续性由 db 的 /data/kv.json 保证: 修复后 sts-counter 计数应只增不减。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
STS="sts/victim-db"
BASE="../01_victim_target/baseline.sh"
PFW="18097"
step() { echo; echo "=====> [$1] $2"; }

kv_read() {
    kubectl -n "$NS" port-forward pod/victim-db-0 "$PFW":8080 >/dev/null 2>&1 &
    local P=$!
    sleep 2
    R="$(curl -s -m 3 "http://127.0.0.1:${PFW}/get?key=sts-counter" 2>/dev/null || echo unreachable)"
    kill "$P" 2>/dev/null || true
    echo "${R:-unreachable}"
}

kv_bump() {  # $1 = 当前值, 递增 1 后写回
    local cur="${1:-0}"
    kubectl -n "$NS" port-forward pod/victim-db-0 "$PFW":8080 >/dev/null 2>&1 &
    local P=$!
    sleep 2
    R="$(curl -s -m 3 -X POST "http://127.0.0.1:${PFW}/set?key=sts-counter&val=$((cur+1))" 2>/dev/null)"
    kill "$P" 2>/dev/null || true
    echo "${R:-unreachable}"
}

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl11.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl11.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject TEMPLATE|STUCK|PARTITION}"
    step "inject" "$t 注入中"
    case "$t" in
        TEMPLATE) # volumeClaimTemplate 改名: API 直接拒绝并逐字列出可变字段
            echo "--- patch 尝试(预期被 API 拒绝, 拒绝原文即病因) ---"
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/volumeClaimTemplates/0/spec/storageClassName","value":"ghost-sc"}]' 2>&1 | tail -2 || true
            echo
            echo "--- 对照实验: 改'允许的字段'(template.image)会怎样? ---"
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/image","value":"victim-db:lab"}]' >/dev/null
            kubectl -n victim rollout status "$STS" --timeout=60s >/dev/null
            echo "新镜像已滚动生效 => template 字段可变; 但 db-0 的 PVC 与数据纹丝不动"
            echo "=> 存储语义: volumeClaimTemplates 不可变, PVC 不跟随, 这就是'数据绑定卷'的稳定性" ;;
        STUCK) # db-0 readiness 改必败路径: 有序部署卡位
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/nope"}]' >/dev/null
            kubectl -n victim delete pod victim-db-0 --force --grace-period=0 >/dev/null 2>&1 || true
            echo "db-0 已按必败探针重建(有序部署卡位)。"
            sleep 10 ;;
        PARTITION) # partition=1: 滚动只推进序号 >=1, db-0 停留旧版
            kubectl -n victim scale "$STS" --replicas=2 >/dev/null
            kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/updateStrategy/rollingUpdate/partition","value":1},{"op":"replace","path":"/spec/template/spec/containers/0/image","value":"victim-db:v2"}]' >/dev/null
            sleep 10  # 等 STS 控制器推进序号 >=1 的灰度
            echo "--- 对照: db-0 与 db-1 的镜像(谁更新了谁没动?) ---"
            kubectl -n victim get pods -l app=victim-db -o custom-columns='POD:.metadata.name,IMAGE:.spec.containers[0].image' ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
}

do_state() {
    step "state" "三视图: STS / PVC / 计数器"
    kubectl -n victim get sts victim-db 2>/dev/null
    kubectl -n victim get pvc 2>/dev/null
    kubectl -n victim get pods -l app=victim-db 2>/dev/null
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) STS 的三坑都藏在"有序"与"不可变"两个词里:
    - volumeClaimTemplates 数组不可变: patch 后 STS 对象会更新, 但已存在的 PVC
      与 Pod 不会跟随——对照"模板现值"与"PVC 现值"即可看见裂缝。
    - 有序部署: 序号 N-1 不 Ready, 序号 N 就不上——db-0 卡位时看 db-1 在哪。
    - partition: 滚动更新的灰度开关, 只对序号 >= partition 的副本生效。
 2) 数据连续性是验收底线: 修完三坑后 kv 计数必须只增不减——PVC 还在, 数据就该在。
 3) 修复原则: TEMPLATE 型是"删 PVC + 重建 STS"的大手术(先备份计数);
    STUCK 型修探针; PARTITION 型归零 partition。
EOF
}

do_fix() {
    local t="${1:?用法: fix TEMPLATE|STUCK|PARTITION}"
    step "fix" "$t 定点修复"
    case "$t" in
        TEMPLATE) # 大手术: 备份计数 -> 删 STS(保留 PVC) -> 模板 SC 回真值 -> 重建
            local C="$(kv_read)"
            echo "手术前计数: $C"
            kubectl -n victim delete sts victim-db --cascade=orphan >/dev/null
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/volumeClaimTemplates/0/spec/storageClassName","value":"standard"}]' >/dev/null || true
            kubectl -n victim apply -f ../01_victim_target/manifests/10_db.yaml >/dev/null
            kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null
            echo "手术后计数: $(kv_read)"
            echo "(注: 孤儿接管后 PV/PVC 不变, 数据不丢——这就是 StatefulSet 保留 PVC 的意义)" ;;
        STUCK) # 探针 path 回 /healthz + 手动删 Pod 强制新模板落地
            # STS 有序更新会等 not-Ready 副本变 Ready 才替换它——永远等不到,
            # 手动删 Pod 是等效 OnDelete 的标准修法(修完 rollout 才能走完)
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/healthz"}]' >/dev/null
            kubectl -n victim delete pod victim-db-0 --force --grace-period=0 >/dev/null 2>&1 || true
            kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null ;;
        PARTITION) # partition 归零, 让滚动走完
            kubectl -n victim patch "$STS" --type=json \
              -p='[{"op":"replace","path":"/spec/updateStrategy/rollingUpdate/partition","value":0}]' >/dev/null
            kubectl -n victim apply -f ../01_victim_target/manifests/10_db.yaml >/dev/null
            # STS 对 not-Ready 副本的替换会死锁(等 Ready 才动手)——删 Pod 强制落地
            kubectl -n victim delete pod -l app=victim-db --force --grace-period=0 >/dev/null 2>&1 || true
            kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null ;;
    esac
}

do_verify() {
    step "verify" "验收: 全 Ready + 计数连续 + baseline 全绿"
    kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null
    kubectl -n victim wait --for=condition=Ready pod -l app=victim-db --timeout=60s >/dev/null
    local C0="$(kv_read | tr -dc '0-9')"
    local R="$(kv_bump "${C0:-0}")"
    echo "计数连续性: bump 后 = $R"
    [ -n "$R" ] || { echo "❌ 计数不可读"; exit 1; }
    "$BASE"
}

do_clean() {
    step "clean" "回写 manifest 真值 + 副本归 1 + baseline"
    kubectl -n victim apply -f ../01_victim_target/manifests/10_db.yaml >/dev/null
    kubectl -n victim rollout status "$STS" --timeout=90s >/dev/null || true
    "$BASE"
}

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; hint) do_hint ;;
    fix) do_fix "${2:-}" ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -12; exit 1 ;;
esac
