#!/usr/bin/env bash
# =============================================================================
# 01 · pyshop-api：四种指标类型打点 —— 主演示脚本
# 用法: ./pyshop.sh [install|test|serve|load|verify|clean|all]
#   不带参数 = all（install → test → serve → load → verify → clean 一条龙）
#
# 本实验在宿主机直接跑 Python（清单约束：macOS + 本机 Python 3.13），
# 不涉及容器；实验 02 的 docker-compose 才把同一个 app 装进镜像。
# 生命周期：装依赖 → 冒烟 → 起服务 → 制造流量 → 断言指标 → 清场。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"          # 任意 cwd 运行都正确
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

APP_DIR="app"
VENV="$APP_DIR/.venv"
PID_FILE="/tmp/pyshop-api.pid"
LOG_FILE="/tmp/pyshop-api.log"
BASE="http://localhost:9000"

step() { echo; echo "=====> [$1] $2"; }

# 等待健康端点就绪（timeout 秒），不裸 sleep
wait_health() {
    local timeout="${1:-30}" waited=0
    until curl -sf -m 2 "$BASE/healthz" >/dev/null; do
        sleep 1; waited=$((waited + 1))
        if [ "$waited" -ge "$timeout" ]; then
            echo "健康检查 ${timeout}s 未就绪，查看日志: tail -50 ${LOG_FILE}" >&2
            exit 1
        fi
    done
}

# 从 /metrics 抠出某个序列的当前值。
# ⚠️ 三个实战坑都在这个函数里：
#   1) 标签里有 { } " "，awk 正则 `$0 ~ "^"p` 会被 { 触发 interval 语法
#      错误——必须用 index() 做前缀字符串匹配；
#   2) 序列还没被第一次请求创建时，awk 什么都挖不到——调用方要用
#      ${V:-0} 兜底，否则后续算术拿到空操作数；
#   3) exposition 的标签按字母序排列，前缀要按真实顺序写。
metric_value() {
    curl -sf "$BASE/metrics" | awk -v p="$1" 'index($0, p) == 1 {print $NF; exit}'
}

do_install() {
    step "install" "创建 venv 并安装依赖（幂等：已存在则跳过）"
    if [ ! -x "$VENV/bin/python" ]; then
        python3 -m venv "$VENV"
        "$VENV/bin/pip" install -q -r "$APP_DIR/requirements.txt"
    else
        echo "venv 已存在，跳过安装"
    fi
}

do_test() {
    step "test" "pytest 冒烟：四种类型 / 双终态 / 延迟注入全验一遍"
    (cd "$APP_DIR" && ../"$VENV"/bin/python -m pytest -q 2>&1 | tail -1)
}

do_serve() {
    step "serve" "后台启动 uvicorn（日志: ${LOG_FILE}）"
    if lsof -i :9000 -sTCP:LISTEN >/dev/null 2>&1; then
        echo "端口 9000 已被占用——可能是上次实验残留，先执行 ./pyshop.sh clean" >&2
        exit 1
    fi
    # ⚠️ & 直接跟在 nohup 命令后面（不要包进 `cd && ... &` 复合列表）：
    # 后台化复合列表时 $! 拿到的是列表子 shell 的 PID，kill 它杀不掉
    # uvicorn 本尊——本实验首跑就栽在这里。
    (cd "$APP_DIR"
     nohup "$OLDPWD/$VENV/bin/uvicorn" main:app --host 127.0.0.1 --port 9000 \
         >> "${LOG_FILE}" 2>&1 &
     echo $! > "$PID_FILE")
    wait_health 30
    echo "服务就绪: ${BASE}/metrics (pid $(cat "$PID_FILE"))"
}

do_load() {
    step "load" "制造流量：100 单 + 10 支付 + 10 慢请求 + 10 后台任务"
    # 压测前先记下 orders 计数器基线——verify 用它断言"增量 == 请求数"
    # （首个序列压测前还不存在 → 空值兜底写 0）
    local base
    base=$(metric_value 'pyshop_http_requests_total{endpoint="/orders",method="POST",status="200"}')
    echo "${base:-0}" > /tmp/pyshop-before.txt
    echo "orders 计数器基线: $(cat /tmp/pyshop-before.txt)"

    # hey 语法备忘：-m 指定方法（默认 GET），-d 请求体（不含 method 语义）；
    # 每条都打印真实成功数，失败会被 verify 的增量断言抓住，不吞错。
    echo -n "orders  POST x100: "
    hey -n 100 -c 5 -m POST -d '{"amount": 55.5}' \
        -H "Content-Type: application/json" "$BASE/orders" 2>&1 | grep "Requests/sec:" | head -1 || true
    echo -n "payments POST x10: "
    hey -n 10 -c 2 -m POST -d '{"amount": 9.9}' \
        -H "Content-Type: application/json" "$BASE/payments" 2>&1 | grep "Requests/sec:" | head -1 || true
    echo -n "slow    GET  x10 : "
    hey -n 10 -c 2 "$BASE/slow?delay=1" 2>&1 | grep "Requests/sec:" | head -1 || true
    echo -n "jobs    POST x10 : "
    hey -n 10 -c 4 -m POST "$BASE/jobs" 2>&1 | grep "Requests/sec:" | head -1 || true
    sleep 3   # 留给后台任务跑完，Gauge 回落可见
}

do_verify() {
    step "verify" "清单验收断言：增量一致 / 四类型齐全 / Histogram 三件套"
    local fail=0

    # 断言 1：压测后 pyshop_http_requests_total(/orders,POST,200) 增量 == 100
    # （首次压测前序列还不存在 → before 兜底为 0，见 metric_value 的坑 2）
    local after before delta
    before=$(cat /tmp/pyshop-before.txt 2>/dev/null); before=${before%%.*}; before=${before:-0}
    after=$(metric_value 'pyshop_http_requests_total{endpoint="/orders",method="POST",status="200"}'); after=${after%%.*}; after=${after:-0}
    delta=$((after - before))
    echo "[1] /orders 请求计数增量: $before -> $after (delta=$delta)"
    if [ "$delta" = "100" ]; then echo "    [ok] 增量与 hey -n 100 一致"; else
        echo "    [FAIL] 增量应为 100"; fail=1; fi

    # 断言 2：Histogram 端点序列三件套齐全（label 按字母序 endpoint 在前）
    for suffix in bucket sum count; do
        if curl -sf "$BASE/metrics" | grep -q \
            "pyshop_request_duration_seconds_${suffix}{endpoint=\"/slow\""; then
            echo "[2] Histogram ${suffix} 序列存在 [ok]"
        else echo "[2] Histogram ${suffix} 序列缺失 [FAIL]"; fail=1; fi
    done

    # 断言 3：Summary 只有 _count/_sum（prometheus_client 无 quantile 序列）
    if curl -sf "$BASE/metrics" | grep -q 'pyshop_payment_duration_seconds_count'; then
        echo "[3] Summary _count 序列存在 [ok]（quantile 序列只有 Go 客户端有，见实验 07）"
    else echo "[3] Summary _count 缺失 [FAIL]"; fail=1; fi

    # 断言 4：Gauge 出现且当前值非负（exposition 是浮点，取整后再比较）
    local depth
    depth=$(metric_value 'pyshop_jobs_queue_depth'); depth=${depth%%.*}; depth=${depth:-0}
    echo "[4] pyshop_jobs_queue_depth 当前值: $depth"
    if [ "$depth" -ge 0 ] 2>/dev/null; then echo "    [ok]"; else
        echo "    [FAIL]"; fail=1; fi

    echo ""
    [ "$fail" = "0" ] && echo "=====> [verify] 全部断言通过 [ok]" \
                      || { echo "=====> [verify] 有断言失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "停服务、删临时文件（venv 保留供下次秒起，FORCE=1 时连 venv 一起删）"
    if [ -f "$PID_FILE" ]; then
        kill "$(cat "$PID_FILE")" 2>/dev/null || true
        rm -f "$PID_FILE"
    fi
    rm -f /tmp/pyshop-before.txt
    lsof -ti :9000 -sTCP:LISTEN 2>/dev/null | xargs kill 2>/dev/null || true
    rm -f "$LOG_FILE"
    [ "${FORCE:-0}" = "1" ] && rm -rf "$VENV" && echo "venv 已删除"
    echo "端口 9000 已释放"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        install) do_install ;;
        test)    do_test ;;
        serve)   do_serve ;;
        load)    do_load ;;
        verify)  do_verify ;;
        clean)   do_clean ;;
        all)     do_install; do_test; do_serve; do_load; do_verify; do_clean ;;
        *) echo "可用: install | test | serve | load | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
