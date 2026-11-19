#!/usr/bin/env bash
# =============================================================================
# 项目 07 · Service 不通五连 —— web→api 链路的五种断法
#   inject E1|E2|E3|E4|E5   注入(注入前强制 baseline 全绿门禁)
#   inject QUIZ             随机注入一个"未知故障"(不显示类型, 供盲诊)
#   reveal                  揭晓 QUIZ 的答案
#   state                   第一现场: get ep + pods + svc 关键字段
#   client                  客户端视角: port-forward 经 web 打 /api/counter
#   hint                    分层提示
#   verify                  修复验收: baseline 十项全绿(不代修)
#   clean                   回写 manifest 真值恢复原状
#
# 五型(注入载体均为 svc/deploy 的单一字段):
#   E1 SELECTOR    svc 选择器值改错     -> ep 空,  Pod 1/1,        经 web 502
#   E2 TARGETPORT  svc targetPort 改错 -> ep 有但端口错, Pod 1/1, 拨号被拒
#   E3 READYNESS   readiness 探针必败   -> ep 空,  Pod 0/1 Running, 经 web 502
#   E4 SCALE0      api 副本清零         -> ep 空,  Pod 无,         经 web 502
#   E5 SVCPORT     svc port 80 改 81    -> ep 全绿, Pod 全绿,      超时(唯一"现场全绿但断")
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="victim"
BASE="../01_victim_target/baseline.sh"
WEBPORT="18099"
step() { echo; echo "=====> [$1] $2"; }

health_or_die() {
    step "preflight" "注入前体检：病人必须原本健康"
    if ! "$BASE" >/tmp/bl07.log 2>&1; then
        echo "❌ baseline 不绿，拒绝注入"; tail -15 /tmp/bl07.log; exit 1
    fi
    echo "10 ✓ 病人健康，可以注入"
}

apply_inject() {  # $1=类型 (不做门禁, 供 quiz 复用)
    case "$1" in
        E1) kubectl -n victim patch svc/victim-api --type=json \
              -p='[{"op":"replace","path":"/spec/selector/app","value":"victim-apix"}]' >/dev/null ;;
        E2) kubectl -n victim patch svc/victim-api --type=json \
              -p='[{"op":"replace","path":"/spec/ports/0/targetPort","value":9999}]' >/dev/null ;;
        E3) # maxUnavailable=1: 让 0/1 新副本顶替旧副本成为唯一 Pod(ep 才会真的空)
            kubectl -n victim patch deploy/victim-api --type=json \
              -p='[{"op":"replace","path":"/spec/strategy/rollingUpdate/maxUnavailable","value":1},{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/nope"}]' >/dev/null
            kubectl -n victim delete pod -l app=victim-api --force --grace-period=0 >/dev/null 2>&1 || true ;;
        E4) kubectl -n victim scale deploy/victim-api --replicas=0 >/dev/null ;;
        E5) kubectl -n victim patch svc/victim-api --type=json \
              -p='[{"op":"replace","path":"/spec/ports/0/port","value":81}]' >/dev/null ;;
        *) return 1 ;;
    esac
}

do_inject() {
    health_or_die
    local t="${1:?用法: inject E1|E2|E3|E4|E5|QUIZ}"
    if [ "$t" = "QUIZ" ]; then
        local pool=(E1 E2 E3 E4 E5)
        t="${pool[$RANDOM % 5]}"
        step "inject" "盲诊模式: 已随机注入一个未知故障(答案用 reveal 查看)"
    else
        step "inject" "$t 注入中"
    fi
    apply_inject "$t"
    [ "$t" = "E4" ] && kubectl -n victim rollout status deploy/victim-api --timeout=30s >/dev/null 2>&1 || true
    case "$t" in
      E3) # 等 readiness 探针失败累积(2 次 x 5s)且 Pod 翻成 0/1
        for i in $(seq 1 20); do
            RDY="$(kubectl -n victim get pod -l app=victim-api --field-selector=status.phase=Running -o jsonpath='{.items[0].status.containerStatuses[0].ready}' 2>/dev/null)"
            [ "$RDY" = "false" ] && break
            sleep 3
        done ;;
      *) sleep 12 ;;
    esac
    echo "类型已设定(盲诊时不显示)。第一现场: ./svc.sh state && ./svc.sh client"
}

do_state() {
    step "state" "第一现场: Endpoints / Pod / Service 三视图"
    echo "--- kubectl get ep (连通性第一现场) ---"
    kubectl -n victim get ep victim-api victim-web victim-db 2>/dev/null || true
    echo "--- pods (app=victim-api 优先展示) ---"
    kubectl -n victim get pods -o wide 2>/dev/null | grep -E "NAME|victim-api" || true
    echo "--- svc 关键字段 (selector / port->targetPort) ---"
    kubectl -n victim get svc victim-api -o jsonpath='selector={.spec.selector}  port={.spec.ports[0].port} -> targetPort={.spec.ports[0].targetPort}{"\n"}' 2>/dev/null || true
}

do_client() {
    step "client" "客户端视角: 先重启 web 冲掉 keep-alive 连接池(真实用户新建连接的路径), 再打 /api/counter"
    # web→api 的长连接会在 endpoints 清空后继续工作约 90s(传输层空闲超时), 不冲掉它,
    # 注入症状会被旧连接"伪装成健康"掩盖——这是本型故障最重要的真实特性之一
    kubectl -n victim delete pod -l app=victim-web --force --grace-period=0 >/dev/null 2>&1 || true
    kubectl -n victim wait --for=condition=Ready pod -l app=victim-web --timeout=60s >/dev/null
    kubectl -n victim port-forward svc/victim-web "$WEBPORT":80 >/dev/null 2>&1 &
    local PF=$!
    sleep 2
    for i in 1 2 3; do
        R="$(curl -s -m 5 -o /dev/null -w '%{http_code}(%{errormsg})' -X POST "http://127.0.0.1:${WEBPORT}/api/counter" 2>/dev/null || true)"
        echo "尝试 $i: ${R:-超时且无响应}"
        sleep 1
    done
    kill "$PF" 2>/dev/null || true
}

do_reveal() {
    SEL="$(kubectl -n victim get svc victim-api -o jsonpath='{.spec.selector.app}' 2>/dev/null)"
    TP="$(kubectl -n victim get svc victim-api -o jsonpath='{.spec.ports[0].targetPort}' 2>/dev/null)"
    SP="$(kubectl -n victim get svc victim-api -o jsonpath='{.spec.ports[0].port}' 2>/dev/null)"
    RP="$(kubectl -n victim get deploy victim-api -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null)"
    REPLICAS="$(kubectl -n victim get deploy victim-api -o jsonpath='{.spec.replicas}' 2>/dev/null)"
    echo "—— 答案对照 ——"
    if [ "$SEL" != "victim-api" ]; then echo "E1 SELECTOR: selector.app 现为 $SEL (应为 victim-api)"
    elif [ "$TP" != "8080" ]; then echo "E2 TARGETPORT: targetPort 现为 $TP (应为 8080)"
    elif [ "$RP" != "/healthz" ]; then echo "E3 READYNESS: readiness path 现为 $RP (应为 /healthz)"
    elif [ "$REPLICAS" = "0" ]; then echo "E4 SCALE0: replicas=0"
    elif [ "$SP" != "80" ]; then echo "E5 SVCPORT: svc port 现为 $SP (应为 80)"
    else echo "无注入痕迹(已修复或未注入)"; fi
}

do_hint() {
    cat <<'EOF'
分层提示（每层想不通再看下一层）:
 1) Service 断链的三视图排序: get ep -> get pods -> get svc yaml。
    ep 有没有地址, 直接把五种病劈成两半。
 2) ep 空: 是"没有 Ready 的 Pod"(看 pods 列 0/1 或不存在)还是"selector 对不上"
    (pod 明明 1/1 却进不了 ep——对照 svc selector 与 pod labels 逐字比对)?
 3) ep 有地址但客户端仍失败: 看 ep 里的端口 == targetPort? 再看客户端打的是
    svc 的哪个 port? 端口链路是三段式: client -> svc.port -> targetPort -> 容器。
 4) 所有现场全绿但链路断 -> 怀疑"看不见的那一环": svc port 被改了(客户端与服务
    的约定变了, ep 当然还是好的)。
 5) 修复 = 把那个字段改回真值, 一次一处。改完 ./svc.sh verify
EOF
}

do_verify() {
    step "verify" "修复验收: baseline 十项全绿(脚本不代修——把字段改回真值后跑这条)"
    "$BASE"
}

do_clean() {
    step "clean" "回写 manifest 真值(patch 过的 list/选择器字段 apply 管不到, 必须显式打回)"
    kubectl -n victim patch svc/victim-api --type=json \
      -p='[{"op":"replace","path":"/spec/selector/app","value":"victim-api"},{"op":"replace","path":"/spec/ports/0/port","value":80},{"op":"replace","path":"/spec/ports/0/targetPort","value":8080},{"op":"replace","path":"/spec/strategy/rollingUpdate/maxUnavailable","value":0},{"op":"replace","path":"/spec/strategy/rollingUpdate/maxSurge","value":1}]' >/dev/null 2>&1 || true
    kubectl -n victim apply -f ../01_victim_target/manifests/20_api.yaml >/dev/null
    kubectl -n victim rollout status deploy/victim-api --timeout=90s >/dev/null
    "$BASE"
}

case "${1:-}" in
    inject) do_inject "${2:-}" ;; state) do_state ;; client) do_client ;;
    reveal) do_reveal ;; hint) do_hint ;; verify) do_verify ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -13; exit 1 ;;
esac
