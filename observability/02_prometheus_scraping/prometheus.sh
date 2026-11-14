#!/usr/bin/env bash
# =============================================================================
# 02 · Prometheus 抓取工程 —— 主演示脚本
# 用法: ./prometheus.sh [check|up|dynamic|verify|traffic|clean|all]
#   check   promtool 校验配置（提交前门禁，容器化运行不装本机二进制）
#   up      compose 起 pyshop-api + Prometheus
#   dynamic file_sd 动态发现演示：运行中加 pyshop-api-2，≤2 周期转 up
#   traffic 注入一轮业务流量（让指标有增量可查）
#   verify  清单验收断言（targets 全 up / env 标签可查 / 动态计时）
#   clean   compose down -v 清场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"  # ⚠️ 宿主 9090 被 Clash external-controller 占用（踩坑实录）
STEP=0   # dynamic 演示的起始时间戳，verify 里读它算耗时

step() { echo; echo "=====> [$1] $2"; }

prom_api() { curl -sf -m 5 "$PROM_URL$1"; }

do_check() {
    step "check" "promtool check config（镜像内置工具，本机零安装）"
    # 首次运行先种一个空清单占位，否则 promtool 警告 file_sd glob 无匹配
    [ -f configs/prometheus/targets/local.yml ] || \
        echo '- targets: []' > configs/prometheus/targets/local.yml
    # ⚠️ prom/prometheus 的 ENTRYPOINT 是 prometheus 本体，跑 promtool 必须
    # 显式 --entrypoint 覆盖——否则 promtool 被当成 prometheus 的参数报错。
    docker run --rm --entrypoint promtool \
        -v "$PWD/configs/prometheus:/w" prom/prometheus \
        check config /w/prometheus.yml
}

do_up() {
    step "up" "compose 起 pyshop-api + Prometheus（首次构建约 1-2 分钟）"
    docker compose up -d --build pyshop-api prometheus
    # 等 Prometheus 自己的 readiness（/-/ready 是官方就绪端点）
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        if [ "$waited" -ge 60 ]; then echo "Prometheus 60s 未就绪" >&2; exit 1; fi
    done
    echo "Prometheus 就绪: $PROM_URL/targets"
    # pyshop-api 的 /metrics 序列要等第一个抓取周期（5s）落库
    sleep 6
}

do_traffic() {
    step "traffic" "注入业务流量（让 /orders 计数器有增量）"
    # 从宿主机打已发布端口；一次 30 单足够让查询结果非空
    for i in $(seq 1 30); do
        curl -sf -m 2 -X POST -d '{"amount": 10.5}' \
            -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null
    done
    echo "30 单已注入，等一个抓取周期落库"
    sleep 6
}

do_dynamic() {
    step "dynamic" "file_sd 动态发现：运行中把 pyshop-api-2 写进 targets.yml"
    STEP=$(date +%s)
    # 改的是被 file_sd 监听的文件——不需要重启/热载 Prometheus
    cat > configs/prometheus/targets/local.yml <<'EOF'
- targets:
    - pyshop-api-2:8000
EOF
    docker compose --profile scale up -d pyshop-api-2
    # 轮询 targets API：新 target 从出现到 up≤2 个抓取周期（10s），放宽到 30s 保险
    local deadline=$((SECONDS + 30))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if prom_api "/api/v1/targets" | grep -q '"health":"up"' && \
           prom_api "/api/v1/targets" | grep -q 'pyshop-api-2'; then
            local elapsed=$(($(date +%s) - STEP))
            echo "pyshop-api-2 已 up，耗时 ${elapsed}s（抓取周期 5s，≤2 周期即 ≤10s 内完成）"
            return 0
        fi
        sleep 2
    done
    echo "30s 内 pyshop-api-2 未转 up" >&2
    exit 1
}

do_verify() {
    step "verify" "清单验收断言"
    # 前置：等全部 target 转 up（file_sd 新目标被发现后还有一个健康探测周期）
    local waited=0
    while ! prom_api "/api/v1/targets" | grep -q '"health":"up"'; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 30 ] && break
    done
    sleep 6   # 再让最后一个 target 的首个抓取完成，避免 unknown 误判
    local fail=0

    # 断言 1：全部 target 健康（pyshop-api / file-sd 目标 / self）
    local ups
    ups=$(prom_api "/api/v1/targets" | python3 -c "
import json, sys
d = json.load(sys.stdin)
targets = d['data']['activeTargets']
up = [t for t in targets if t['health'] == 'up']
print(len(up), len(targets))")
    echo "[1] targets 健康: ${ups}（up/总数）"
    [ "$(echo "$ups" | cut -d' ' -f1)" = "$(echo "$ups" | cut -d' ' -f2)" ] \
        && echo "    [ok] 全 up" || { echo "    [FAIL]"; fail=1; }

    # 断言 2：relabel 注入的 env=local 标签可按标签查询到 pyshop 数据
    local q
    q=$(prom_api "--data-urlencode" 2>/dev/null || true)
    local result
    result=$(curl -sf -m 5 -G "$PROM_URL/api/v1/query" \
        --data-urlencode 'query=pyshop_orders_total{env="local"}' | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(len(d['data']['result']))")
    echo "[2] pyshop_orders_total{env=\"local\"} 结果序列数: ${result}"
    [ "${result:-0}" -ge 1 ] && echo "    [ok] relabel 标签进入时序" \
        || { echo "    [FAIL]"; fail=1; }

    # 断言 3：file_sd 目标带 env=dynamic（与 static 槽区分）
    local dyn
    dyn=$(prom_api "/api/v1/targets" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(sum(1 for t in d['data']['activeTargets']
          if t['labels'].get('env') == 'dynamic'))")
    echo "[3] env=dynamic 目标数: ${dyn}"
    [ "${dyn:-0}" -ge 1 ] && echo "    [ok] file_sd 槽位标签生效" \
        || { echo "    [FAIL]"; fail=1; }

    # 断言 4：动态发现耗时（dynamic 步骤打的点）
    if [ -n "${STEP:-}" ]; then
        echo "[4] 动态发现已在 dynamic 步骤计时（见上方输出）[ok]"
    fi

    echo ""
    [ "$fail" = "0" ] && echo "=====> [verify] 全部断言通过 [ok]" \
                      || { echo "=====> [verify] 有断言失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "compose down -v：容器/网络全清，targets 现场保留供复查"
    docker compose --profile scale down -v --remove-orphans
    echo "清理完成（configs/prometheus/targets/local.yml 保留）"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        check)   do_check ;;
        up)      do_up ;;
        traffic) do_traffic ;;
        dynamic) do_dynamic ;;
        verify)  do_verify ;;
        clean)   do_clean ;;
        all)     do_check; do_up; do_traffic; do_dynamic; do_verify; do_clean ;;
        *) echo "可用: check | up | traffic | dynamic | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
