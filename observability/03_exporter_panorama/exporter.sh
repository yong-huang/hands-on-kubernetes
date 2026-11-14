#!/usr/bin/env bash
# =============================================================================
# 03 · Exporter 全景 —— 主演示脚本
# 用法: ./exporter.sh [check|up|textfile|verify|clean|all]
#   check    promtool 校验抓取配置
#   up       compose 起全家桶（业务+Prometheus+四 exporter+两依赖）
#   textfile 演示 textfile collector：手写 .prom 文件 → 变成可查询时序
#   verify   清单验收断言（targets 全 up / 探针成功 / pg 指标≥10 / textfile 可查）
#   clean    compose down -v 清场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"   # ⚠️ 宿主 9090 被 Clash 占用（实验 02 踩坑）
PROM_CONTAINER="prometheus"

step() { echo; echo "=====> [$1] $2"; }

prom_api() {
    # 第 1 个参数是 API 路径，其余参数原样透传给 curl（如 --data-urlencode）。
    # ⚠️ OrbStack 偶发抖动会让单次请求拿到空响应（实测：容器自行重启窗口），
    # 失败静默重试一次；两次都失败才返回非零。
    local path="$1"; shift
    curl -sf -m 5 "$PROM_URL$path" "$@" || curl -sf -m 5 "$PROM_URL$path" "$@"
}

query_count() {
    # 统计一条 instant query 返回的序列数
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "import json,sys; print(len(json.load(sys.stdin)['data']['result']))"
}

do_check() {
    step "check" "promtool 校验抓取配置"
    docker run --rm --entrypoint promtool \
        -v "$PWD/configs/prometheus:/w" prom/prometheus \
        check config /w/prometheus.yml
}

do_up() {
    step "up" "compose 起全家桶（8 个容器，首次构建 1-2 分钟）"
    docker compose up -d --build
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 90 ] && { echo "Prometheus 90s 未就绪" >&2; exit 1; }
    done
    # 等 2 个抓取周期让 6 路 target 全部落库
    sleep 10
    echo "Prometheus 就绪，targets: $PROM_URL/targets"
}

do_textfile() {
    step "textfile" "手写 .prom 文件 → node-exporter 自动吸收 → 变成时序"
    # textfile collector 约定：目录里的 *.prom 按 exposition 格式每 5s 重读。
    # 业务脚本（cron、批处理）只要会 echo，就能贡献指标——零 SDK 门槛。
    cat > configs/textfile/pyshop_shop_demo.prom <<'EOF'
# HELP pyshop_shop_demo_value 演示：脚本写的自定义指标
# TYPE pyshop_shop_demo_value gauge
pyshop_shop_demo_value{source="handwritten"} 42
EOF
    echo "已写入 configs/textfile/pyshop_shop_demo.prom，等一个抓取周期"
    sleep 6
}

do_verify() {
    step "verify" "清单验收断言"
    # 验收前置：等 Prometheus 就绪（重试期间容器可能在自行重启）
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 3; waited=$((waited + 3))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    local fail=0

    # 断言 1：全部 target 健康（6 路：业务/宿主/探针/两库/自监控）
    local ups
    ups=$(prom_api "/api/v1/targets" | python3 -c "
import json, sys
d = json.load(sys.stdin)
t = d['data']['activeTargets']
up = [x for x in t if x['health'] == 'up']
print(f\"{len(up)} {len(t)}\")
for x in t:
    if x['health'] != 'up':
        print('  down:', x.get('labels', {}).get('job'), x.get('lastError', '')[:60], file=sys.stderr)")
    echo "[1] targets 健康: ${ups}（up/总数）"
    [ "$(echo "$ups" | cut -d' ' -f1)" = "$(echo "$ups" | cut -d' ' -f2)" ] \
        && echo "    [ok] 全 up" || { echo "    [FAIL]"; fail=1; }

    # 断言 2：blackbox 对 pyshop-api /healthz 探测成功
    # instance 标签必须与 prometheus.yml 的探测目标一致 (8000, 非 9000)
    local probe
    probe=$(query_count 'probe_success{instance="http://pyshop-api:8000/healthz"} == 1')
    echo "[2] probe_success==1 序列数: $probe"
    [ "${probe:-0}" -ge 1 ] && echo "    [ok] 探针成功" || { echo "    [FAIL]"; fail=1; }
    local dur
    dur=$(query_count 'probe_duration_seconds > 0')
    echo "    probe_duration_seconds 有时序: $([ "${dur:-0}" -ge 1 ] && echo ok || echo FAIL)"
    [ "${dur:-0}" -ge 1 ] || fail=1

    # 断言 3：postgres-exporter 产出 pg 指标 ≥10 条序列
    local pg
    pg=$(prom_api "/api/v1/series" --data-urlencode 'match[]={__name__=~"pg_.*"}' 2>/dev/null \
        | python3 -c "import json,sys; print(len(json.load(sys.stdin)['data']))")
    echo "[3] pg_ 指标序列数: $pg"
    [ "${pg:-0}" -ge 10 ] && echo "    [ok] ≥10 条" || { echo "    [FAIL]（<10）"; fail=1; }

    # 断言 4：textfile 自定义指标可查询
    local tf
    tf=$(query_count 'pyshop_shop_demo_value{source="handwritten"} == 42')
    echo "[4] textfile 自定义指标可查询: $tf"
    [ "${tf:-0}" -ge 1 ] && echo "    [ok] 手写 .prom 已成时序" || { echo "    [FAIL]"; fail=1; }

    echo ""
    [ "$fail" = "0" ] && echo "=====> [verify] 全部断言通过 [ok]" \
                      || { echo "=====> [verify] 有断言失败" >&2; exit 1; }
}

do_clean() {
    step "clean" "compose down -v（数据卷一并清理；demo .prom 保留供复查）"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        check)    do_check ;;
        up)       do_up ;;
        textfile) do_textfile ;;
        verify)   do_verify ;;
        clean)    do_clean ;;
        all)      do_check; do_up; do_textfile; do_verify; do_clean ;;
        *) echo "可用: check | up | textfile | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
