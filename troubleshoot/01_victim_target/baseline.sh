#!/usr/bin/env bash
# =============================================================================
# baseline.sh —— victim 靶场的"体检单"：10 项断言，全部 ✓ 才算靶场健康
# 用法: ./baseline.sh            # 任何一项 ✗ 则 exit 1
# 约定: 排障线全部项目的"修复完成"唯一判据 = 本脚本全绿；
#       注入故障前必须先跑一次全绿——证明"病人原本健康"
# 每条断言失败时打印对应的排查入口命令（排障第一现场）
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")"

NS="victim"
PASS=0; FAIL=0
PF_PID=""

R='\033[31m'; G='\033[32m'; N='\033[0m'
ok()   { echo -e "${G}[✓]${N} $1"; PASS=$((PASS+1)); }
fail() { echo -e "${R}[✗]${N} $1"; echo -e "     ${R}└─ 排查入口: $2${N}"; FAIL=$((FAIL+1)); }

cleanup() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null; }
trap cleanup EXIT

# ---- A01-A03 工作负载就绪（ns 不存在时这里集体红，即为"未部署"的指纹） ------
kubectl -n "$NS" get pod victim-db-0 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True \
  && ok "A01 victim-db-0 Ready" \
  || fail "A01 victim-db-0 Ready" "kubectl -n $NS describe pod victim-db-0"

kubectl -n "$NS" get deploy victim-api -o jsonpath='{.status.availableReplicas}' 2>/dev/null | grep -q 1 \
  && ok "A02 victim-api available 1/1" \
  || fail "A02 victim-api available 1/1" "kubectl -n $NS describe deploy victim-api; kubectl -n $NS get events --sort-by=.lastTimestamp | tail -5"

kubectl -n "$NS" get deploy victim-web -o jsonpath='{.status.availableReplicas}' 2>/dev/null | grep -q 1 \
  && ok "A03 victim-web available 1/1" \
  || fail "A03 victim-web available 1/1" "kubectl -n $NS describe deploy victim-web"

# ---- A04 cronjob 定时探针新鲜度（cron 断供 3 分钟内变红） -------------------
LAST_OK="$(kubectl -n "$NS" get cronjob victim-fetch -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null)"
FRESH=""
if [ -n "$LAST_OK" ]; then
  # -ju：BSD date 按 UTC 解析（缺 -u 会把 UTC 时间戳按本地时区算，差出整时区偏移）
  LAST_TS="$(date -ju -f '%Y-%m-%dT%H:%M:%SZ' "$LAST_OK" '+%s' 2>/dev/null || date -u -d "$LAST_OK" '+%s' 2>/dev/null)"
  NOW_TS="$(date '+%s')"
  [ -n "$LAST_TS" ] && [ $((NOW_TS - LAST_TS)) -le 180 ] && FRESH=yes
fi
[ "$FRESH" = yes ] \
  && ok "A04 victim-fetch cron 3 分钟内有成功记录" \
  || fail "A04 victim-fetch cron 3 分钟内有成功记录" "kubectl -n $NS get cronjob,job,pod -l app=victim-fetch; kubectl -n $NS logs job/<最新 job 名>"

# ---- A05 PVC 绑定 -----------------------------------------------------------
kubectl -n "$NS" get pvc data-victim-db-0 -o jsonpath='{.status.phase}' 2>/dev/null | grep -q Bound \
  && ok "A05 PVC data-victim-db-0 Bound" \
  || fail "A05 PVC data-victim-db-0 Bound" "kubectl -n $NS describe pvc data-victim-db-0（重点看 Events）"

# ---- A06-A08 Service endpoints 非空 -----------------------------------------
for pair in "A06:victim-web" "A07:victim-api" "A08:victim-db"; do
  ID="${pair%%:*}"; SVC="${pair##*:}"
  N_EP="$(kubectl -n "$NS" get ep "$SVC" -o json 2>/dev/null | jq -r '[.subsets[]?.addresses[]?] | length')"
  [ "${N_EP:-0}" -ge 1 ] 2>/dev/null \
    && ok "$ID endpoint $SVC 非空 ($N_EP)" \
    || fail "$ID endpoint $SVC 非空" "kubectl -n $NS get ep $SVC; kubectl -n $NS get pod -l app=$SVC --show-labels"
done

# ---- A09/A10 集群内全链路（port-forward 视角） ------------------------------
# 本地端口选 18099：避开宿主机上常见的开发服务器端口（18080 曾被占过）
kubectl -n "$NS" port-forward svc/victim-web 18099:80 >/dev/null 2>&1 &
PF_PID=$!
sleep 2
HOME_OK="$(curl -s -m 5 http://127.0.0.1:18099/ 2>/dev/null | grep -c 'victim target online')"
[ "$HOME_OK" -ge 1 ] 2>/dev/null \
  && ok "A09 web 入口页可访问" \
  || fail "A09 web 入口页可访问" "port-forward 已起: curl http://127.0.0.1:18099/ ；不通则 kubectl -n $NS logs deploy/victim-web --tail=20"

C1="$(curl -s -m 5 -X POST http://127.0.0.1:18099/api/counter 2>/dev/null)"
C2="$(curl -s -m 5 -X POST http://127.0.0.1:18099/api/counter 2>/dev/null)"
if [[ "$C1" =~ ^[0-9]+$ && "$C2" =~ ^[0-9]+$ && "$C2" -eq "$((C1 + 1))" ]]; then
  ok "A10 全链路 web→api→db 计数递增 ($C1 -> $C2)"
else
  fail "A10 全链路 web→api→db 计数递增" "curl -s http://127.0.0.1:18099/api/counter 看返回（非数字=某一层报错）；再逐层: kubectl -n $NS logs deploy/victim-api --tail=20"
fi

echo
echo "baseline: $PASS ✓ / $FAIL ✗"
[ "$FAIL" -eq 0 ] || exit 1
