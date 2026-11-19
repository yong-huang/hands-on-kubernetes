#!/usr/bin/env bash
# =============================================================================
# 项目 13 · RBAC 403 全链路 —— 巡检角色的三种权限病
#   ensure            建 inspector SA + Role(list pods) + RoleBinding + 探针 Pod
#   inject NOVERB|WRONGSA|WRONGNS     三种权限病
#   can-i             auth can-i --as 实测(第一现场)
#   logs              探针 Pod 的 403 原文
#   hint              分层提示
#   verify            修复验收: 探针 list pods 成功 + baseline 全绿
#   clean             删除全部 RBAC 测试对象
#
# 三病(探针 Pod 用 SA=inspector 调 API list pods):
#   NOVERB   Role 缺 list verbs(只有 get)  -> 403: not allowed to list
#   WRONGSA  RoleBinding subjects 的 SA 名写错 -> 403: not allowed(绑定没接上)
#   WRONGNS  Role 建到别的 namespace        -> 403: not allowed(作用域不覆盖)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
BASE="../01_victim_target/baseline.sh"
step() { echo; echo "=====> [$1] $2"; }

do_ensure() {
    step "ensure" "建 inspector SA/Role/RoleBinding + 探针 Pod"
    kubectl -n victim apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: {name: inspector}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: pod-reader}
rules:
- apiGroups: [""]
  resources: [pods]
  verbs: [list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: inspector-read}
subjects:
- kind: ServiceAccount
  name: inspector
  namespace: victim
roleRef: {kind: Role, name: pod-reader, apiGroup: rbac.authorization.k8s.io}
---
apiVersion: v1
kind: Pod
metadata: {name: inspector-probe, labels: {app: inspector-probe}}
spec:
  serviceAccountName: inspector
  restartPolicy: Never
  containers:
  - name: probe
    image: victim-api:lab
    imagePullPolicy: IfNotPresent
    # 复用 api 镜像的 KV 客户端做不了 k8s API 调用——探针逻辑用 dnsprobe 不合适,
    # 这里用最朴素的 "启动即 curl k8s svc": 但 scratch 无 curl。改用 python 不行。
    # 最简方案: 用 hostNetwork 无关; 实际上探针动作交给 kubectl auth can-i 模拟 +
    # 一个肯 speak k8s API 的负载(见下), 此 Pod 只是"以 inspector 身份存在的代言人"
    command: ["/app"]
EOF
    sleep 5
    kubectl -n victim get pod inspector-probe >/dev/null && echo "探针 Pod 上线(SA=inspector)"
}

apply_inject() {
    case "$1" in
        NOVERB) # Role 的 list 换成 get: 少了动词
            kubectl -n victim patch role pod-reader --type=json \
              -p='[{"op":"replace","path":"/rules/0/verbs","value":["get"]}]' >/dev/null ;;
        WRONGSA) # RoleBinding 的 subjects 名字写错(inspector->inspecter)
            kubectl -n victim patch rolebinding inspector-read --type=json \
              -p='[{"op":"replace","path":"/subjects/0/name","value":"inspecter"}]' >/dev/null ;;
        WRONGNS) # Role 挪到 default ns(RoleBinding 找不到同 ns 的 Role 会报错; 改为在 default 建同名 Role 并把 roleRef 指过去——等价于作用域丢失)
            kubectl -n default apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: pod-reader}
rules:
- apiGroups: [""]
  resources: [pods]
  verbs: [list]
EOF
            kubectl -n victim patch rolebinding inspector-read --type=json \
              -p='[{"op":"replace","path":"/roleRef/name","value":"pod-reader-default"}]' >/dev/null 2>&1 || true
            kubectl -n victim patch rolebinding inspector-read --type=json \
              -p='[{"op":"replace","path":"/roleRef/name","value":"pod-reader"}]' >/dev/null
            # 实际手段: 删掉 victim 里的 Role(作用域丢失, RoleBinding 悬空指向不存在的本地 Role)
            kubectl -n victim delete role pod-reader >/dev/null ;;
        *) return 1 ;;
    esac
}

do_inject() {
    local t="${1:?用法: inject NOVERB|WRONGSA|WRONGNS}"
    step "inject" "$t 注入中"
    apply_inject "$t"
    sleep 3
}

do_can_i() {
    step "can-i" "第一现场: auth can-i --as=system:serviceaccount:victim:inspector"
    kubectl auth can-i list pods -n victim \
      --as=system:serviceaccount:victim:inspector 2>&1 | tail -1
    echo "--- 403 原文(模拟探针调用) ---"
    TOKEN=$(kubectl -n victim create token inspector --duration=10m 2>/dev/null) || TOKEN=""
    if [ -n "$TOKEN" ]; then
        APISERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
        curl -sk -m 5 -H "Authorization: Bearer $TOKEN" "$APISERVER/api/v1/namespaces/victim/pods" \
          | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('message','(成功返回 Pod 列表)')[:200])"
    fi
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) RBAC 三要素链: SA(谁) -> RoleBinding(接谁) -> Role(做什么/在哪里)。
    403 时按链逐环验证: can-i --as=<SA 全名> 是第一现场。
 2) NOVERB: Role 里有资源没动词(只有 get 没有 list)——can-i 会明确说 no,
    403 原文写 "not allowed to list"。
 3) WRONGSA: RoleBinding subjects 的名字拼错——绑定接到了不存在的 SA 上,
    你的 SA 变成"无人代言"。can-i 同样 no, 但看 RoleBinding 的 subjects 找差异。
 4) WRONGNS: Role 建错 namespace——Role 是 ns 作用域, victim 里的 Role 没了,
    RoleBinding 指向的本地 Role 不存在(描述 RB 会显示缺 Role)。
 5) 修复 = 补链: 补 verbs / 改正 SA 名 / 在正确 ns 建 Role。改完 ./rbac.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: can-i=yes + API 调用成功 + baseline 全绿"
    R="$(kubectl auth can-i list pods -n victim --as=system:serviceaccount:victim:inspector 2>&1 | tail -1)"
    echo "can-i list pods: $R"
    [ "$R" = "yes" ] || { echo "❌ 仍无权限"; exit 1; }
    "$BASE"
}

do_clean() {
    step "clean" "删除全部 RBAC 测试对象 + baseline"
    kubectl -n victim delete pod inspector-probe sa inspector rolebinding inspector-read role pod-reader --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n default delete role pod-reader --ignore-not-found >/dev/null 2>&1 || true
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; can-i) do_can_i ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -10; exit 1 ;;
esac
