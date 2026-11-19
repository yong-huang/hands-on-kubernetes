#!/usr/bin/env bash
# =============================================================================
# 项目 08 · DNS 故障双面 —— Pod 侧误配 与 CoreDNS 侧破坏
#   ensure            构建 dnsprobe + 备份 Corefile + 上线探针 Pod
#   inject PODNS      Pod 侧: dnsConfig 指向死 nameserver (dnsPolicy=None)
#   inject COREFILE   CoreDNS 侧: Corefile 的 cluster.local zone 改名 -> NXDOMAIN
#   inject SCALE0     CoreDNS 副本清零 -> 全部查询无服务器应答
#   logs              第一现场: dnsprobe 双查询的错误原文 + victim-api 等待日志
#   hint              分层提示
#   verify            修复验收: 探针双查询 OK + 60s 稳定 + baseline 全绿
#   clean             全部还原 + 探针退场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
NS="victim"
KNS="kube-system"
BASE="../01_victim_target/baseline.sh"
BACKUP="$PWD/.backup/coredns-cm.yaml"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl08.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl08.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

build_probe() {
    mkdir -p .build
    ARCH="$(docker version --format '{{.Server.Arch}}')"
    GOOS=linux GOARCH="$ARCH" CGO_ENABLED=0 go build -o .build/dnsprobe ./dnsprobe
    docker build -q -t dnsprobe:lab . >/dev/null
    kind load docker-image dnsprobe:lab --name k8s-learn >/dev/null
}

do_ensure() {
    step "ensure" "构建 dnsprobe + 备份 CoreDNS 配置 + 探针上线"
    build_probe
    mkdir -p "$(dirname "$BACKUP")"
    if [ -s "$BACKUP" ]; then
        echo "备份已存在, 不覆盖(防止把损坏状态备份成'原版'): $BACKUP"
    else
      kubectl -n "$KNS" get cm coredns -o json \
      | python3 -c "
import json,sys
cm=json.load(sys.stdin)
cm['metadata'].pop('resourceVersion',None)
cm['metadata'].pop('uid',None)
print(json.dumps(cm))" > "$BACKUP"
    fi
    echo "Corefile 备份就绪: $BACKUP"
    kubectl -n victim delete pod dnsprobe --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim run dnsprobe --image=dnsprobe:lab --restart=Always >/dev/null
    sleep 5
    kubectl -n victim logs dnsprobe --tail=2
}

apply_inject() {  # $1=类型
    case "$1" in
        PODNS) # Pod 侧: nameserver 指向死 IP (10.96.0.99 不存在)
            kubectl -n "$NS" patch deploy/victim-api --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/dnsPolicy","value":"None"},{"op":"add","path":"/spec/template/spec/dnsConfig","value":{"nameservers":["10.96.0.99"]}}]' >/dev/null
            # 探针 Pod 同款 dnsConfig: 让 dnsprobe 打出带死 IP 的原始解析器错误
            kubectl -n "$NS" delete pod dnsprobe --force --grace-period=0 >/dev/null 2>&1 || true
            kubectl -n "$NS" run dnsprobe --image=dnsprobe:lab --restart=Always \
              --overrides='{"spec":{"dnsPolicy":"None","dnsConfig":{"nameservers":["10.96.0.99"]},"containers":[{"name":"dnsprobe","image":"dnsprobe:lab"}]}}' >/dev/null ;;
        COREFILE) # CoreDNS 侧: 集群域改名 -> 现网查询全部 NXDOMAIN
            kubectl -n "$KNS" get cm coredns -o json \
              | python3 -c "
import json,sys
cm=json.load(sys.stdin)
corefile=cm['data']['Corefile'].replace('kubernetes cluster.local','kubernetes cluster.faked')
cm['data']['Corefile']=corefile
print(json.dumps(cm))" \
              | kubectl replace -f - >/dev/null ;;
        SCALE0)
            kubectl -n "$KNS" scale deploy/coredns --replicas=0 >/dev/null ;;
        *) return 1 ;;
    esac
}

ensure_probe() {  # 标准 DNS 配置的探针在线(不在则建)
    if ! kubectl -n "$NS" get pod dnsprobe >/dev/null 2>&1; then
        kubectl -n "$NS" run dnsprobe --image=dnsprobe:lab --restart=Always >/dev/null
        sleep 5
    fi
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject PODNS|COREFILE|SCALE0}"
    step "inject" "$t 注入中"
    [ "$t" = "PODNS" ] || ensure_probe
    apply_inject "$t"
    # 症状确认轮询: CM->文件传播(最长60s)+reload(30s)延迟不可预测, 用临时探针
    # 打到看见 FAIL 为止, 保证 logs 证据必然存在
    for i in $(seq 1 30); do
        kubectl -n "$NS" delete pod probe-tmp --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
        kubectl -n "$NS" run probe-tmp --image=dnsprobe:lab --restart=Never >/dev/null
        sleep 8
        if kubectl -n "$NS" logs probe-tmp 2>/dev/null | grep -q FAIL; then
            kubectl -n "$NS" delete pod probe-tmp --force --grace-period=0 >/dev/null 2>&1 || true
            break
        fi
        kubectl -n "$NS" delete pod probe-tmp --force --grace-period=0 >/dev/null 2>&1 || true
        sleep 4
    done
    [ "$t" = "PODNS" ] || ensure_probe
    echo "注入完成。第一现场: ./dns.sh logs（探针双查询的错误原文即指纹）"
}

do_logs() {
    step "logs" "第一现场 1: dnsprobe 双查询的错误原文（短名/FQDN 分开看）"
    kubectl -n victim logs dnsprobe --tail=4 2>/dev/null || true
    step "logs" "第一现场 2: victim-api 的等待日志（业务侧视角）"
    kubectl -n victim logs deploy/victim-api --tail=3 2>/dev/null | tail -2 || true
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) DNS 故障的分界问题只有一个: "坏的解析请求被送到了谁手里?"
    看错误原文里的服务器地址与失败形态——它们直接指向 Pod 侧或 CoreDNS 侧。
 2) 三态指纹对照:
    - i/o timeout + 服务器地址可疑 -> 请求被送到了一个不存在的 DNS 服务器(Pod 侧误配)
    - no such host + 服务器是 10.96.0.10(正常) -> CoreDNS 应答了 NXDOMAIN(Corefile/zone 被改)
    - connection refused / 无应答 + 服务器是 10.96.0.10 -> CoreDNS 本身没了(副本 0)
 3) 修复方向由指纹唯一确定: Pod 侧误配 -> 撤 dnsConfig; Corefile 被改 -> 还原配置;
    副本 0 -> scale 回来。改完 ./dns.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: 探针 Pod 先还原标准 DNS 配置"
    kubectl -n victim delete pod dnsprobe --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim run dnsprobe --image=dnsprobe:lab --restart=Always >/dev/null
    step "verify" "探针双查询 OK + 60s 稳定 + baseline 十项全绿"
    for i in $(seq 1 30); do
        OKN="$(kubectl -n victim logs dnsprobe --tail=4 2>/dev/null | grep -c ' OK ' || true)"
        [ "${OKN:-0}" -ge 2 ] && break
        sleep 3
    done
    kubectl -n victim logs dnsprobe --tail=4 2>/dev/null | grep ' OK ' | tail -2
    [ "${OKN:-0}" -ge 2 ] || { echo "❌ 探针仍有 FAIL"; exit 1; }
    POD="$(kubectl -n "$NS" get pod -l app=victim-api --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].metadata.name}')"
    A="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    sleep 60
    B="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
    [ "$A" = "$B" ] || { echo "❌ 60s 内重启数变化 (${A}→${B})"; exit 1; }
    echo "重启静止 (pod $POD: ${A} = ${B})"
    "$BASE"
}

do_clean() {
    step "clean" "全部还原: dnsConfig 撤除 / Corefile 备份回写 / coredns 扩回 / 探针退场"
    kubectl -n "$NS" patch deploy/victim-api --type=json \
      -p='[{"op":"remove","path":"/spec/template/spec/dnsConfig"},{"op":"remove","path":"/spec/template/spec/dnsPolicy"}]' >/dev/null 2>&1 || true
    if [ -f "$BACKUP" ]; then
        # 从备份提取 Corefile, 以 merge patch 回写——与 resourceVersion 无关, 不可能冲突
        python3 -c "
import json
bak=json.load(open('$BACKUP'))
print(json.dumps({'data':{'Corefile':bak['data']['Corefile']}}))" > /tmp/corefile-restore.json
        kubectl -n "$KNS" patch cm coredns --patch-file=/tmp/corefile-restore.json
    fi
    kubectl -n "$KNS" scale deploy/coredns --replicas=2 >/dev/null 2>&1 || true
    kubectl -n victim delete pod dnsprobe --ignore-not-found --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim rollout status deploy/victim-api --timeout=180s >/dev/null || true
    sleep 6
    kubectl -n "$KNS" logs -l k8s-app=kube-dns --tail=3 2>/dev/null | grep -i "reload\|error" || echo "CoreDNS 日志无 reload/error 异常"
    "$BASE"
}

case "${1:-}" in
    ensure) do_ensure ;; inject) do_inject "${2:-}" ;; logs) do_logs ;;
    hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" 2>/dev/null || grep '^#' "$0" | head -10; exit 1 ;;
esac
