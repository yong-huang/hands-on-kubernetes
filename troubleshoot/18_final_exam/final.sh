#!/usr/bin/env bash
# =============================================================================
# 项目 18 · 🏁 综合靶场——随机三故障限时排障(毕业考)
# 全流程在一次性 chaos-final kind 集群。故障池 = 前序项目的 chaos 适配版,
# 随机抽 3 个互不冲突的叠加注入。规则: 不告知故障清单, hint 每次 +1 分,
# 30 分钟内修复全部并让 baseline-lite 全绿。
#
#   exam            随机注入 3 故障 + 计时开始
#   state           全景第一现场(所有可观测视图一屏)
#   hint            分层提示(计分)
#   score           计分: 剩余故障数 / 用时 / hint 次数
#   reveal          交卷: 揭晓全部注入的故障清单
#   clean           删集群 + context 归还
#
# 故障池(chaos 集群适配版, 各故障影响面互不重叠):
#   F1 CRASH    web Deployment 注入 PANIC 接缝(CrashLoop)
#   F2 SVC      victim-api svc 的 targetPort 改 9999(Service 断链)
#   F3 QUOTA    default ns 加 pods=1 的 quota(新 Pod 被准入拒绝)
#   F4 DNS      Corefile zone 改名(全 ns 解析失败)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
SELF="$(pwd)/$(basename "$0")"
NS="default"
CLUSTER="chaos-final"
NODE="$CLUSTER-control-plane"
START_TS=""
HINTS=0
POOL=(F1 F2 F3 F4)
step() { echo; echo "=====> [$1] $2"; }

up() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

inject_one() {  # $1=故障号(不打日志到考生可见处)
    case "$1" in
        F1) kubectl -n "$NS" patch deploy victim-web --type=json \
              -p='[{"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"PANIC_ON_START","value":"1"}}]' >/dev/null ;;
        F2) kubectl -n "$NS" patch svc victim-api --type=json \
              -p='[{"op":"replace","path":"/spec/ports/0/targetPort","value":9999}]' >/dev/null ;;
        F3) kubectl -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: ResourceQuota
metadata: {name: tight-quota}
spec:
  hard: {pods: "1"}
EOF
            ;;
        F4) kubectl -n kube-system get cm coredns -o json | python3 -c "
import json,sys
cm=json.load(sys.stdin)
cm['data']['Corefile']=cm['data']['Corefile'].replace('kubernetes cluster.local','kubernetes cluster.faked')
print(json.dumps(cm))" | kubectl replace -f - >/dev/null ;;
    esac
}

do_exam() {
    step "exam" "chaos-final 集群 + victim-lite"
    if ! up; then
        kind create cluster --name "$CLUSTER" --image kindest/node:v1.36.1 --wait 60s 2>&1 | tail -1
    fi
    kubectl config use-context "kind-$CLUSTER" >/dev/null
    kind load docker-image victim-db:lab victim-api:lab victim-web:lab --name "$CLUSTER" >/dev/null 2>&1 || true
    # 完整三件套(db+api+web)——api 的 readiness 内含 db 检查, 不带 db 永远不 Ready
    python3 - <<'PY'
import re, pathlib
for f in ['10_db.yaml','20_api.yaml','30_web.yaml']:
    txt=pathlib.Path(f'../01_victim_target/manifests/{f}').read_text()
    txt=txt.replace('namespace: victim','namespace: default')
    pathlib.Path(f'/tmp/exam_{f}').write_text(txt)
PY
    kubectl -n "$NS" apply -f /tmp/exam_10_db.yaml -f /tmp/exam_20_api.yaml -f /tmp/exam_30_web.yaml >/dev/null
    kubectl wait --for=condition=Ready pod -l app=victim-db --timeout=90s >/dev/null
    kubectl wait --for=condition=Ready pod -l app=victim-api --timeout=90s >/dev/null
    kubectl wait --for=condition=Ready pod -l app=victim-web --timeout=90s >/dev/null
    echo "靶场就绪。抽取 3 个随机故障(互不冲突组合)..."
    # 从池中抽 3 个不重复的
    MAP=(1 1 1)   # 池有 4 个, 抽 3 留 1
    SKIP=$((RANDOM % 4))
    INJECTED=""
    for idx in 0 1 2 3; do
        [ "$idx" = "$SKIP" ] && continue
        inject_one "${POOL[$idx]}"
        INJECTED="$INJECTED ${POOL[$idx]}"
    done
    START_TS=$(date +%s)
    echo "$INJECTED" > .exam-injected
    echo "$START_TS" > .exam-start
    echo "注入完成: 共 3 个未知故障。计时开始! 30 分钟限时。"
    echo "全景第一现场: ./final.sh state | 分层提示(计分): ./final.sh hint | 交卷: ./final.sh score"
}

do_state() {
    step "state" "全景第一现场(一屏看全)"
    echo "--- Pods (default) ---"
    kubectl -n "$NS" get pods 2>/dev/null || true
    echo "--- Endpoints ---"
    kubectl -n "$NS" get ep 2>/dev/null || true
    echo "--- Services ---"
    kubectl -n "$NS" get svc 2>/dev/null | grep -v kubernetes || true
    echo "--- Events (最近) ---"
    kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -5 || true
    echo "--- 配额 ---"
    kubectl -n "$NS" get resourcequota 2>/dev/null || true
    echo "--- Deployment 声明侧(env/targetPort 关键字段) ---"
    kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}: envs={.spec.template.spec.containers[0].env[*].name}{"\n"}{end}' 2>/dev/null || true
    echo "用时提醒: 已进行 $(( ($(date +%s) - ${START_TS:-$(date +%s)}) / 60 )) 分钟"
}

load_state() {
    [ -f .exam-injected ] && INJECTED="$(cat .exam-injected)"
    [ -f .exam-start ] && START_TS="$(cat .exam-start)"
}

do_hint() {
    HINTS=$((HINTS+1))
    cat <<'EOF'
[第 $HINTS 次提示] 故障池的域速查(不告诉你具体是哪个):
 - CrashLoop 分诊: logs --previous + Last State(02)
 - Service 断链: get ep 空或不匹配 + svc 的 port/targetPort(07)
 - 准入拒绝: 创建响应里的 Forbidden 原文 + describe quota(14)
 - DNS 分诊: nslookup 错误原文的服务器 IP 与形态(08)
修复纪律: 一次只改一处 → 复验 → 复注验证因果。hint 继续 +1 分。
EOF
}

load_state() {
    [ -f .exam-injected ] && INJECTED="$(cat .exam-injected)"
    [ -f .exam-start ] && START_TS="$(cat .exam-start)"
}

do_score() {
    step "score" "计分"
    load_state
    ELAPSED=$(( ($(date +%s) - ${START_TS:-$(date +%s)}) / 60 ))
    # 判定各故障是否已修复
    REMAIN=0
    grep -q F1 <<< "$INJECTED" && { R=$(kubectl -n "$NS" get pods -l app=victim-web -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{end}' 2>/dev/null | head -c 20); PANIC=$(kubectl -n "$NS" get deploy victim-web -o json | grep -c PANIC_ON_START || true); [ "$PANIC" -ge 1 ] && REMAIN=$((REMAIN+1)) && echo "❌ F1 未修(PANIC 接缝仍在)"; }
    grep -q F2 <<< "$INJECTED" && { TP=$(kubectl -n "$NS" get svc victim-api -o jsonpath='{.spec.ports[0].targetPort}'); [ "$TP" != "8080" ] && REMAIN=$((REMAIN+1)) && echo "❌ F2 未修(targetPort=$TP)"; }
    grep -q F3 <<< "$INJECTED" && { Q=$(kubectl -n "$NS" get resourcequota tight-quota --no-headers 2>/dev/null | wc -l | tr -d ' '); [ "$Q" -ge 1 ] && REMAIN=$((REMAIN+1)) && echo "❌ F3 未修(tight-quota 仍在——删除或调值即算修)"; }
    grep -q F4 <<< "$INJECTED" && { Z=$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | grep -c 'cluster.faked' || true); [ "$Z" -ge 1 ] && REMAIN=$((REMAIN+1)) && echo "❌ F4 未修(Corefile 仍是 faked)"; }
    echo
    echo "—— 成绩单 ——"
    echo "剩余未修故障: $REMAIN / 3"
    echo "用时: ${ELAPSED} 分钟 (限时 30)"
    echo "hint 次数: $HINTS (≤3 优秀)"
    [ "$REMAIN" -eq 0 ] && [ "$ELAPSED" -le 30 ] && echo "🏁 毕业考通过!" || echo "尚未通过——继续排障或检查上述未修项"
}

do_reveal() {
    step "reveal" "交卷揭晓"
    echo "本轮注入的故障: $INJECTED"
    do_score
}

do_clean() {
    step "clean" "删除 chaos-final + context 归还"
    kind delete cluster --name "$CLUSTER" 2>&1 | tail -1 || true
    kubectl config use-context kind-k8s-learn >/dev/null 2>&1 || true
    echo "context 已归还 kind-k8s-learn"
}

case "${1:-}" in
    exam) do_exam ;; state) do_state ;; hint) do_hint ;; score) do_score ;;
    reveal) do_reveal ;; clean) do_clean ;;
    *) grep '^#' "$SELF" | head -11; exit 1 ;;
esac
