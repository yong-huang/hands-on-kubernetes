#!/usr/bin/env bash
# =============================================================================
# 项目 09 · NetworkPolicy 误拦截 —— 看不见的墙
#   ensure            构建 dialprobe + 探活 kindnet 是否真的执行 NetworkPolicy
#   inject DENYALL|MISLABEL|EGRESSDNS  注入三种误拦截
#   state             第一现场: get netpol + ep + pods(全绿对照)
#   probe             双向验证: 带/不带标签的两个拨号探针对照
#   hint              分层提示
#   verify            修复验收: baseline 全绿 + 策略仍在(修复≠删光)
#   clean             删除本项目的全部 NetworkPolicy + baseline
#
# 三型(全部落在 web→api 链路的 NetworkPolicy 上):
#   DENYALL   deny-all 脚手架残留(全断)           ingress: {} 挡掉一切入向
#   MISLABEL  ingress 白名单标签写错(仅 web 断)   放行了不存在的 app=victim-webb
#   EGRESSDNS egress 白名单漏放 DNS(仅解析断)     api 的 DNS 查询被 egress 拦截
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
BASE="../01_victim_target/baseline.sh"
WEBPORT="18099"
step() { echo; echo "=====> [$1] $2"; }

build_dialprobe() {
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build -o .build/dialprobe ./dialprobe
    docker build -q -t dialprobe:lab . >/dev/null
    kind load docker-image dialprobe:lab --name k8s-learn >/dev/null
}

run_probe() {  # $1=名字 $2=label $3=TARGET; 输出最近一条拨号结果
    kubectl -n victim delete pod "$1" --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    if [ -n "$2" ]; then
        kubectl -n victim run "$1" --image=dialprobe:lab --restart=Never \
          --labels="$2" --env="TARGET=$3" >/dev/null
    else
        kubectl -n victim run "$1" --image=dialprobe:lab --restart=Never \
          --labels="probe=temp" --env="TARGET=$3" >/dev/null
    fi
    sleep 4
    echo "  [$1 label=$2] $(kubectl -n victim logs "$1" --tail=1 2>/dev/null || echo 无日志)"
    kubectl -n victim delete pod "$1" --force --grace-period=0 >/dev/null 2>&1 || true
}

client_curl() {  # 经 web 的业务路径(与 baseline 同款), 打 3 次
    kubectl -n victim delete pod -l app=victim-web --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim wait --for=condition=Ready pod -l app=victim-web --timeout=60s >/dev/null 2>&1
    kubectl -n victim port-forward svc/victim-web "$WEBPORT":80 >/dev/null 2>&1 &
    local PF=$!
    sleep 2
    for i in 1 2 3; do
        R="$(curl -s -m 5 -o /dev/null -w '%{http_code}(%{errormsg})' -X POST "http://127.0.0.1:${WEBPORT}/api/counter" 2>/dev/null || true)"
        echo "  curl#$i: ${R:-000 超时}"
        sleep 1
    done
    kill "$PF" 2>/dev/null || true
}

do_ensure() {
    step "ensure" "构建 dialprobe + 探活 kindnet 的 NetworkPolicy 执行能力"
    build_dialprobe
    # 探活: 对 victim-api 施加 deny-all ingress, 若客户端立刻失败 => kindnet 真的执行策略
    kubectl -n victim apply -f manifests/broken-deny-all.yaml >/dev/null
    kubectl -n victim delete pod -l app=victim-web --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim wait --for=condition=Ready pod -l app=victim-web --timeout=60s >/dev/null 2>&1 || true
    kubectl -n victim port-forward svc/victim-web "$WEBPORT":80 >/dev/null 2>&1 &
    local PF=$!
    sleep 2
    R="$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:${WEBPORT}/api/counter" 2>/dev/null || true)"
    kill "$PF" 2>/dev/null || true
    kubectl -n victim delete -f manifests/broken-deny-all.yaml >/dev/null
    kubectl -n victim wait --for=condition=Ready pod -l app=victim-api --timeout=90s >/dev/null || true
    if [ "$R" = "000" ] || [ "$R" = "502" ]; then
        echo "✅ 探活通过: deny-all 生效($R) => kindnet 真实执行 NetworkPolicy, 本项目成立"
    else
        echo "❌ 探活失败: deny-all 未生效($R) => 本环境不执行 NetworkPolicy"
        echo "   fallback: 改用 Calico/Cilium 网络的集群, 或参见 labs/12 确认策略实现层"
        exit 1
    fi
}

apply_inject() {  # $1=类型
    case "$1" in
        DENYALL)  kubectl -n victim apply -f manifests/broken-deny-all.yaml >/dev/null ;;
        MISLABEL) kubectl -n victim apply -f manifests/broken-mislabel.yaml >/dev/null ;;
        EGRESSDNS) kubectl -n victim apply -f manifests/broken-egress-dns.yaml >/dev/null ;;
        *) return 1 ;;
    esac
}

do_inject() {
    local t="${1:?用法: inject DENYALL|MISLABEL|EGRESSDNS}"
    step "inject" "$t 注入中"
    apply_inject "$t"
    sleep 8  # 等策略在节点上生效
}

do_state() {
    step "state" "第一现场: netpol 清单 + ep/Pod 全绿对照 + 客户端实测"
    echo "--- NetworkPolicy 清单 ---"
    kubectl -n victim get netpol 2>/dev/null || echo "  (无策略)"
    echo "--- ep / pods (预期全绿——这正是'看不见的墙') ---"
    kubectl -n victim get ep victim-api 2>/dev/null
    kubectl -n victim get pods -l app=victim-api 2>/dev/null
    client_curl
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) 三视图全绿(ep/Pod/日志无异常)但链路断 => 排除应用与 Service, 剩下"看不见的墙"
    ——网络策略。get netpol 看清单里有没有陌生的策略对象。
 2) 读策略三要素: podSelector 圈谁(被墙的 Pod)、policyTypes 与 ingress/egress
    (墙哪个方向)、入站规则的 from/出站规则的 to(放行谁)。白名单叠加语义:
    任何一条策略选中 Pod, 未被显式放行的方向全部拒绝。
 3) 双向验证定边界: 同一镜像两个探针, 一个带"被放行的标签"一个不带——能通的
    与不能通的差异, 就是策略的实际边界(标签逐字比对, 别相信目测)。
 4) 修复 = 改策略而不是删策略: 把错误的标签/漏放的 DNS 方向补正, 让策略表达
    原本想表达的意思。改完 ./netpol.sh verify (baseline 全绿 且 策略仍在)
EOF
}

do_verify() {
    step "verify" "修复验收: baseline 全绿 且 修复版策略仍在(修复≠删光)"
    "$BASE"
    N="$(kubectl -n victim get netpol --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    [ "${N:-0}" -ge 1 ] && echo "✅ NetworkPolicy 仍在($N 条)——修复的是策略内容, 不是删掉它" \
        || echo "⚠️ 无任何 NetworkPolicy(若你的修复=删光策略, 请反思是否真的修对了)"
}

do_clean() {
    step "clean" "删除本项目的全部 NetworkPolicy 并恢复全绿"
    kubectl -n victim delete netpol --all >/dev/null 2>&1 || true
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; state) do_state ;;
    probe) # 双向验证: 必须在某条策略生效期间运行(见 inject 后), 本命令不碰策略
        run_probe probe-allow "app=victim-web" "victim-api:80"
        run_probe probe-deny "probe=temp" "victim-api:80" ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -12; exit 1 ;;
esac
