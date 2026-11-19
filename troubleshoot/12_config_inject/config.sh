#!/usr/bin/env bash
# =============================================================================
# 项目 12 · 配置注入三坑 —— 静默故障(ConfigMap/Secret 的"改了但没生效")
#   inject MISSKEY|BADB64|OVERRIDE  三种静默注入(门禁+真相保全)
#   state                           容器内实测 vs 声明值 比对
#   hint                            分层提示
#   verify                          修复验收: api 读到正确配置 + baseline 全绿
#   clean                           回写 manifest 真值
#
# 三坑(全部零事件零崩溃——只能靠 exec 比对定位):
#   MISSKEY   ConfigMap key 拼错      -> 挂载目录里没有期望文件, env 读到默认值
#   BADB64    Secret 双重 base64      -> 解出来是乱码, 程序行为诡异
#   OVERRIDE  env 与 volume 同名注入  -> env 优先级覆盖挂载文件(语义打架)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
BASE="../01_victim_target/baseline.sh"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl12.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl12.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject MISSKEY|BADB64|OVERRIDE}"
    step "inject" "$t 注入中"
    case "$t" in
        MISSKEY) # ConfigMap 的 key 拼错(API_MODE 写成 API_MOOD), volume 挂载后目录里没有期望文件
            kubectl -n victim apply -f - <<'EOF' >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: api-config}
data:
  API_MOOD: happy
EOF
            # volumeMounts/volumes 字段可能为 null(未挂载过), add /- 对 null 会 422——整路径 add 数组
            # volumeMounts 与 volumes 必须同一原子 patch——分开提交时 mount 引用悬空会被 422
            kubectl -n victim patch deploy/victim-api --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/containers/0/volumeMounts","value":[{"name":"cfg","mountPath":"/etc/app"}]},{"op":"add","path":"/spec/template/spec/volumes","value":[{"name":"cfg","configMap":{"name":"api-config"}}]}]' >/dev/null
            echo "声明: 挂载 /etc/app 期望读到 API_MODE。实际: 目录里只有 API_MOOD(key 拼错)" ;;
        BADB64) # Secret 值双重 base64(把已编码的字符串再编码一次), 程序读到乱码
            D2=$(printf 'supersecret' | base64 | base64 | tr -d '\n')
            kubectl -n victim apply -f - <<EOF >/dev/null
apiVersion: v1
kind: Secret
metadata: {name: api-secret}
type: Opaque
data:
  API_TOKEN: $D2
EOF
            kubectl -n victim patch deploy/victim-api --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/containers/0/envFrom","value":[{"secretRef":{"name":"api-secret"}}]}]' >/dev/null
            echo "声明: API_TOKEN 解码后应为 supersecret。实际: 双重编码解一次仍是乱码" ;;
        OVERRIDE) # 同名注入: env 显式设 APP_MODE=fast, 但卷挂载的文件写 slow——env 赢
            kubectl -n victim apply -f - <<'EOF' >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: mode-cm}
data:
  APP_MODE: |
    slow
EOF
            kubectl -n victim patch deploy/victim-api --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"APP_MODE","value":"fast"}}]' >/dev/null
            kubectl -n victim patch deploy/victim-api --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/containers/0/volumeMounts","value":[{"name":"mode","mountPath":"/etc/mode"}]},{"op":"add","path":"/spec/template/spec/volumes","value":[{"name":"mode","configMap":{"name":"mode-cm"}}]}]' >/dev/null
            echo "声明: env 说 fast, 挂载文件说 slow。实际: env 优先级覆盖文件——两处声明打架" ;;
        *) echo "未知类型: $t"; exit 1 ;;
    esac
    sleep 8
}

do_state() {
    step "state" "第一现场: 进容器实测(零事件零崩溃——比对法是唯一路径)"
    POD="$(kubectl -n victim get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    echo "--- 容器内实测（scratch 无 shell, 用 /proc/1/environ 读 env） ---"
    kubectl -n victim exec "$POD" -- sh -c 'true' 2>/dev/null || echo "  (无 shell, exec 不可用——本型的现实约束)"
    echo "--- 声明侧: ConfigMap/Secret 清单 ---"
    kubectl -n victim get cm,secret 2>/dev/null | grep -E "api-config|api-secret|mode-cm" || true
    echo "--- env 实况（jsonpath 从 spec 读） ---"
    kubectl -n victim get deploy victim-api -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{.valueFrom.secretKeyRef.name}{"/"}{.valueFrom.secretKeyRef.key}{"\n"}{end}' 2>/dev/null
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) 这类故障 events 干净、Pod 健康——因为配置"合法但错"。唯一的路是比对:
    声明(YAML)与实际(容器内)逐项对照。
 2) MISSKEY: 挂载目录是 ConfigMap keys 的目录——期望的文件名不在目录里,
    就是 key 拼错了。文件名 = key, 文件内容 = value。
 3) BADB64: Secret 的 data 字段要求"一次 base64"。如果你把 kubectl create secret
    的输出又 base64 了一次, 解码出来就是乱码——用 stringData 可免手工编码。
 4) OVERRIDE: env 与 volume 同名注入时, env 变量优先级高于挂载文件(容器启动时
    env 已定, 程序读 env 就读到 env 的值)。两处声明必须一致。
EOF
}

do_verify() {
    step "verify" "修复验收: 声明与实际一致 + baseline 十项全绿"
    POD="$(kubectl -n victim get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    kubectl -n victim wait --for=condition=Ready "pod/$POD" --timeout=90s >/dev/null
    echo "声明侧现值:"
    kubectl -n victim get deploy victim-api -o jsonpath='env={.spec.template.spec.containers[0].env[*].name}{"\n"}' 2>/dev/null
    "$BASE"
}

do_clean() {
    step "clean" "删除注入的 cm/secret/volumeMount/env, 回写 manifest 真值"
    kubectl -n victim delete cm api-config mode-cm --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n victim delete secret api-secret --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n victim apply -f ../01_victim_target/manifests/20_api.yaml >/dev/null
    kubectl -n victim rollout status deploy/victim-api --timeout=90s >/dev/null
    "$BASE"
}

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; hint) do_hint ;;
    verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -11; exit 1 ;;
esac
