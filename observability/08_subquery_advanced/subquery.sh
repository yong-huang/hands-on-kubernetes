#!/usr/bin/env bash
# =============================================================================
# 08 · 子查询与高级函数 —— 主演示脚本
# 用法: ./subquery.sh [up|predict|offset-at|absent|clean|all]
#   up         起栈 + 启动恒速"磁盘填充模拟器"（predict_linear 的被预测对象）
#   predict    等 2m 采样后断言 predict_linear 预测误差 ≤10%
#   offset-at  突发流量后断言 offset 环比正增长可复算 + @ modifier 双时刻拼接
#   absent     摘除 file_sd 目标 → absent() ≤2 评估周期返回 1
#   clean      停模拟器 + compose down -v
# 时间预算：all 全程约 4 分钟（predict 需要 2m 采样窗）。
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"
SIM_PID_FILE="/tmp/pyshop-disk-sim.pid"
T0_FILE="/tmp/pyshop-sim-t0"

step() { echo; echo "=====> [$1] $2"; }

qv() {
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "
import json, sys
d = json.load(sys.stdin)['data']['result']
print(d[0]['value'][1] if d else '')"
}

wait_ready() {
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
}

# 恒速模拟器：磁盘占用 = 10GB + 20MB/s × (now - T0)，每 5s 写一次 textfile
sim_loop() {
    local t0=$1
    while [ -f "$SIM_PID_FILE" ]; do
        local v=$((10000000000 + 20000000 * ($(date +%s) - t0)))
        printf '# TYPE pyshop_disk_usage_bytes gauge\npyshop_disk_usage_bytes %s\n' "$v" \
            > configs/textfile/disk_sim.prom
        sleep 5
    done
}

do_up() {
    step "up" "起栈 + 启动恒速磁盘模拟器（斜率 20MB/s）"
    # ⚠️ 先杀掉上一次运行遗留的模拟器写入器: 失败退出会跳过 clean, pid 文件
    # 只记录最后一个写入者, 更早的孤儿进程会和新写入器交替覆盖同一个文件,
    # 序列变锯齿, predict_linear 拟合出负斜率 (2026-11-02 实测踩坑)
    pkill -f "pyshop-disk-sim-writer" 2>/dev/null || true
    rm -f "$SIM_PID_FILE" "$T0_FILE"
    sleep 1
    # ⚠️ OrbStack 抖动时 compose 可能非零退出（容器实际已在跑）——容忍之，
    # 就绪与否交给 wait_ready 判断
    docker compose up -d --build || true
    sleep 3
    wait_ready
    # ⚠️ wait_ready 只证明 9091 上有 Prometheus —— 若端口被上一个实验的残留
    # 占用, 探到的是别人的实例, 本实验的配置(textfile 任务)根本没生效。
    # 必须确认在跑的是"本实验的"容器。
    docker compose ps --status=running prometheus | grep -q prometheus \
        || { echo "!! 本实验的 prometheus 未在运行 (9091 端口被占或启动失败)" >&2; exit 1; }
    local t0
    t0=$(date +%s)
    echo "$t0" > "$T0_FILE"
    echo $$ > "$SIM_PID_FILE"                     # 兼容 do_clean 的旧开关语义
    # 写入器: 独立进程, cmdline 带唯一标记 pyshop-disk-sim-writer, 可被 pkill 定位
    bash -c '
        while [ -f /tmp/pyshop-disk-sim.pid ]; do
            v=$((10000000000 + 20000000 * ($(date +%s) - $1)))
            printf "# TYPE pyshop_disk_usage_bytes gauge\npyshop_disk_usage_bytes %s\n" "$v" \
                > configs/textfile/disk_sim.prom
            sleep 5
        done
    ' pyshop-disk-sim-writer "$t0" &
    echo "模拟器已启动，数据需积累 2 分钟"
}

do_predict() {
    step "predict" "predict_linear：用 [2m] 窗口预测 +600s 后的磁盘占用"
    echo "等待采样窗积累（约 2 分钟）..."
    sleep 130
    local predicted expected now t0
    predicted=$(qv 'predict_linear(pyshop_disk_usage_bytes[2m], 600)')
    t0=$(cat "$T0_FILE"); now=$(date +%s)
    expected=$((10000000000 + 20000000 * (now + 600 - t0)))
    echo "预测值:   $predicted"
    echo "斜率外推: $expected"
    python3 -c "
a, b = float('$predicted'), float('$expected')
err = abs(a - b) / b
print(f'    误差 {err:.2%}')
assert err <= 0.10, '误差超过 10%'
print('    [ok] 恒速场景下 predict_linear 是精确外推')"
}

do_offset_at() {
    step "offset-at" "突发 100 单 → offset 环比 + @ modifier 双时刻拼接"
    # 预热: 先打几单并等一个抓取周期, 让计数器序列完成"从无到有"的落库 ——
    # 否则基线时刻 t0 处序列尚不存在, @ t0 一侧是空向量, 双时刻差值恒为 0
    for round in 1 2; do
        hey -n 5 -c 5 -m POST -d '{"amount": 3}' -H "Content-Type: application/json" \
            http://localhost:8000/orders >/dev/null 2>&1 || true
    done
    local waited=0
    while [ -z "$(qv 'sum(pyshop_orders_total)')" ] && [ "$waited" -lt 30 ]; do
        sleep 3; waited=$((waited + 3))
    done
    [ -n "$(qv 'sum(pyshop_orders_total)')" ] \
        || { echo "!! 计数器序列迟迟未入库" >&2; exit 1; }
    # 静默期先记 T0（此刻计数器值 C0），随后突发 100 单
    local t0 c0 t2
    t0=$(date +%s)
    c0=$(qv 'sum(pyshop_orders_total)'); c0=${c0%%.*}; c0=${c0:-0}
    # 校验-重试闭环：OrbStack 偶发抖动会吃掉整段 hey 流量（实测），
    # 打完先查计数器增量，不足 80 就重打（最多 3 轮）
    local attempt round total
    for attempt in 1 2 3; do
        for round in $(seq 1 20); do
            hey -n 5 -c 5 -m POST -d '{"amount": 3}' -H "Content-Type: application/json" \
                http://localhost:8000/orders >/dev/null 2>&1 || true
        done                               # 每轮 100 单
        total=$(qv 'sum(pyshop_orders_total)'); total=${total%%.*}; total=${total:-0}
        echo "  第 $attempt 轮打单后 sum(pyshop_orders_total) = ${total}（基线 c0=${c0}）"
        [ "$total" -ge $((c0 + 80)) ] 2>/dev/null && break
        sleep 5
    done
    t2=$(date +%s)
    sleep 8                                # 等抓取周期落库
    # 环比：突发的 1 分钟增量 vs 2 分钟前那扇窗的增量
    local inc_now inc_before
    inc_now=$(qv 'increase(pyshop_orders_total[1m])')
    inc_before=$(qv 'increase(pyshop_orders_total[1m] offset 2m)')
    echo "increase[1m] 现值: ${inc_now:-0} | offset 2m 前值: ${inc_before:-0}"
    python3 -c "
now, before = float('${inc_now:-0}'), float('${inc_before:-0}')
assert now > before, '预期突发后正增长'
print('    [ok] offset 环比正增长，可手工复算（突发 100 单）')"
    # @ modifier：一条查询里取两个时刻的差
    local diff
    diff=$(qv "sum(pyshop_orders_total @ ${t2}) - sum(pyshop_orders_total @ ${t0})")
    diff=${diff%%.*}; diff=${diff:-0}
    echo "@ modifier 单查询双时刻差值: ${diff}（≥80 即突发全部入库，含可能的重试轮）"
    python3 -c "
d = float('${diff:-0}')
assert d >= 80, f'差值应 ≥80，实际 {d}'
print('    [ok] @ modifier 双时刻拼接成立')"
}

do_absent() {
    step "absent" "摘除 file_sd 目标 → absent() ≤2 评估周期返回 1"
    # 先确认基线：目标在场时 absent 为 0/空
    local base
    base=$(qv 'absent(up{job="file-sd-blackbox"})')
    echo "摘除前 absent(): ${base:-空}（基线）"
    # 摘除 = 停容器 + 摘清单文件（两步都做，序列才会真正消失）
    docker compose stop blackbox-exporter >/dev/null
    mv configs/prometheus/targets/blackbox.yml /tmp/blackbox.yml.bak
    echo "目标已摘除，轮询 absent() ..."
    local waited=0
    while [ "$waited" -le 20 ]; do
        local v
        v=$(qv 'absent(up{job="file-sd-blackbox"})')
        if [ "${v:-0}" = "1" ]; then
            echo "    [ok] ${waited}s 后 absent()==1（评估周期 5s，≤2 周期即 ≤10s+刷新 5s）"
            mv /tmp/blackbox.yml.bak configs/prometheus/targets/blackbox.yml
            docker compose start blackbox-exporter >/dev/null
            return 0
        fi
        sleep 2; waited=$((waited + 2))
    done
    mv /tmp/blackbox.yml.bak configs/prometheus/targets/blackbox.yml 2>/dev/null || true
    echo "    [FAIL] 20s 内 absent() 未返回 1" >&2
    return 1
}

do_clean() {
    step "clean" "停模拟器 + compose down -v"
    pkill -f "pyshop-disk-sim-writer" 2>/dev/null || true
    rm -f "$SIM_PID_FILE" "$T0_FILE"
    docker compose down -v --remove-orphans
    echo "清理完成（configs/textfile/disk_sim.prom 保留）"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)        do_up ;;
        predict)   do_predict ;;
        offset-at) do_offset_at ;;
        absent)    do_absent ;;
        clean)     do_clean ;;
        all)       do_up; do_predict; do_offset_at; do_absent; do_clean ;;
        *) echo "可用: up | predict | offset-at | absent | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
