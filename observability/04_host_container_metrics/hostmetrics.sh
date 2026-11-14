#!/usr/bin/env bash
# =============================================================================
# 04 · 宿主与容器指标 —— 主演示脚本
# 用法: ./hostmetrics.sh [up|host-check|stats-export|cross-check|no-residue|verify|clean|all]
#   up           compose 起栈（node-exporter + prometheus + 被观测容器）
#   host-check   node-exporter 三类宿主指标抽样，与 VM 内 /proc 实际值对照
#   stats-export 解析 docker stats 写 textfile（列表驱动，不残留）
#   cross-check  .prom 值与独立 docker stats 抽样对照（CPU/内存误差 ≤10%）
#   no-residue   停一个容器后重跑 stats-export，证明指标不残留
#   verify       经 Prometheus 查询断言 textfile 指标已入库
#   clean        compose down -v 清场
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"
# 失败时自动清场, 不让残留栈毒化下一个实验 (端口 9091/8000 全线共用)
cleanup_stack() { docker compose down --remove-orphans >/dev/null 2>&1 || true; }
trap cleanup_stack EXIT

PROM_URL="http://localhost:9091"
TEXTFILE="textfile/container_stats.prom"

step() { echo; echo "=====> [$1] $2"; }

prom_query() {
    curl -sf -m 5 -G "$PROM_URL/api/v1/query" --data-urlencode "query=$1" \
        | python3 -c "
import json, sys
d = json.load(sys.stdin)
r = d['data']['result']
print(r[0]['value'][1] if r else '')"
}

do_up() {
    step "up" "compose 起栈（node-exporter + prometheus + 被观测容器）"
    docker compose up -d --build
    local waited=0
    until curl -sf -m 2 "$PROM_URL/-/ready" >/dev/null; do
        sleep 2; waited=$((waited + 2))
        [ "$waited" -ge 60 ] && { echo "Prometheus 60s 未就绪" >&2; exit 1; }
    done
    sleep 6
    echo "栈就绪"
}

do_host_check() {
    step "host-check" "宿主层三类指标抽样：node-exporter 值 vs VM 内 /proc 实际值"
    # node-exporter 采集的是 OrbStack Linux VM（宿主 macOS 的虚拟机），挂载
    # 了 VM 的 /proc 与 /sys；对照组直接读同一份文件，两边应当一致。

    # Prometheus 首次抓取有一个抓取周期的延迟, 栈刚起就查询会拿到空结果 ——
    # 轮询等 node_load1 首个样本入库 (同一批抓取里 ②③ 的指标也随之就绪)
    local waited=0
    while [ -z "$(prom_query 'node_load1')" ] && [ "$waited" -lt 60 ]; do
        sleep 5; waited=$((waited + 5))
        echo "  等待 node-exporter 首个样本入库 (${waited}s/60s)..."
    done
    if [ -z "$(prom_query 'node_load1')" ]; then
        echo "!! 60s 内 node_load1 仍无样本: 检查 prometheus targets (http://localhost:9091/targets)"
        return 1
    fi

    echo "--- ① 系统负载 node_load1 vs /proc/loadavg ---"
    local ne_load
    ne_load=$(prom_query 'node_load1')
    local real_load
    real_load=$(docker compose exec -T node-exporter cut -d' ' -f1 /host/proc/loadavg)
    echo "node-exporter: $ne_load | /proc/loadavg: $real_load"
    # 容差 0.3 的依据：node_load1 是 1 分钟滑动平均，且 Prometheus 里是
    # ≤1 个抓取周期前的样本——两次读数间负载本身就在波动，取绝对容差。
    awk -v a="$ne_load" -v b="$real_load" 'BEGIN { d=a-b; if (d<0) d=-d; if (d > 0.3) exit 1 }' \
        && echo "    [ok] 差异 ≤0.3（滑动平均 + 抓取时延的合理容差）" || { echo "    [FAIL]"; return 1; }

    echo "--- ② 可用内存 node_memory_MemAvailable_bytes vs /proc/meminfo ---"
    local ne_mem real_mem
    ne_mem=$(prom_query 'node_memory_MemAvailable_bytes')
    real_mem=$(docker compose exec -T node-exporter awk '/MemAvailable/ {print $2}' /host/proc/meminfo)
    echo "node-exporter: $ne_mem | /proc/meminfo: $real_mem"
    # /proc/meminfo 的 MemAvailable 单位是 kB，换算成字节再比
    real_mem=$((real_mem * 1024))
    awk -v a="$ne_mem" -v b="$real_mem" 'BEGIN { d=a-b; if (d<0) d=-d; if (d / b > 0.02) exit 1 }' \
        && echo "    [ok] 相对差异 ≤2%（两次采样间内存自然波动）" || { echo "    [FAIL]"; return 1; }

    echo "--- ③ 磁盘可用 node_filesystem_avail_bytes vs df（同一挂载点）---"
    # ⚠️ OrbStack VM 的文件系统全景：主盘 /dev/vdb1（btrfs）挂在 /var/lib/docker
    # 等路径，VM 根 / 没有对应的 "/" 序列；容器 overlay 层的 df 是另一回事
    # （实测对照过：8.4GB vs 24.3GB，容器层与数据盘两本账）。必须用
    # "同一挂载点"对齐——mountpoint=/var/lib/docker vs 容器内 df 同路径。
    local ne_disk real_disk
    ne_disk=$(prom_query 'node_filesystem_avail_bytes{fstype="btrfs",mountpoint="/var/lib/docker"}')
    real_disk=$(docker compose exec -T node-exporter df -k /host/root/var/lib/docker 2>/dev/null | awk 'NR==2 {print $4 * 1024}')
    echo "node-exporter: ${ne_disk:-N/A} | df: ${real_disk:-N/A}"
    if [ -n "$ne_disk" ] && [ -n "$real_disk" ]; then
        awk -v a="$ne_disk" -v b="$real_disk" 'BEGIN { d=a-b; if (d<0) d=-d; if (d / b > 0.05) exit 1 }' \
            && echo "    [ok] 相对差异 ≤5%（实测为逐字节相等）" \
            || { echo "    [FAIL]"; return 1; }
    else
        echo "    [skip] 未找到 btrfs /var/lib/docker 序列（环境差异时降级跳过）"
    fi
}

do_stats_export() {
    step "stats-export" "docker stats → 解析 → 写 textfile（列表驱动：谁在跑谁入库）"
    # docker stats --no-stream：拿到的是一次瞬时快照。
    # 列表驱动 = 以"当前运行中的容器列表"为准循环，停掉的容器自然不出现，
    # 指标不会残留——这是 textfile 方案最关键的写法纪律。
    {
        echo "# HELP docker_container_cpu_percent 容器 CPU 使用率（docker stats 解析）"
        echo "# TYPE docker_container_cpu_percent gauge"
        echo "# HELP docker_container_mem_used_bytes 容器内存使用量"
        echo "# TYPE docker_container_mem_used_bytes gauge"
        docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' \
            | while IFS=$'\t' read -r name cpu mem; do
                local cpu_num mem_num
                cpu_num=$(echo "$cpu" | tr -d '%')
                # MemUsage 形如 "12.5MiB / 1.942GiB"：取使用量，单位换算成字节
                mem_num=$(python3 - "$mem" <<'PY'
import sys
used = sys.argv[1].split('/')[0].strip()
units = {'B': 1, 'KiB': 1024, 'MiB': 1024**2, 'GiB': 1024**3, 'kB': 1000, 'MB': 1000**2, 'GB': 1000**3}
num = float(''.join(c for c in used if c.isdigit() or c == '.'))
unit = used.lstrip('0123456789.').strip()
print(int(num * units.get(unit, 1)))
PY
)
                printf 'docker_container_cpu_percent{name="%s"} %s\n' "$name" "$cpu_num"
                printf 'docker_container_mem_used_bytes{name="%s"} %s\n' "$name" "$mem_num"
            done
    } > "$TEXTFILE"
    echo "已写入 ${TEXTFILE}（$(grep -c 'docker_container_' "$TEXTFILE") 条序列）"
}

do_cross_check() {
    step "cross-check" ".prom 值 vs 独立 docker stats 抽样（误差 ≤10%）"
    local fail=0
    # 自动容器名带项目前缀，先经 compose 解析（docker stats 不支持 --filter）
    local cn
    cn=$(docker compose ps -q pyshop-api | xargs docker inspect -f '{{.Name}}' | sed 's|^/||')
    # grep 必须锁死完整容器名: 'pyshop-api' 是本实验容器名的子串, 且 02 号实验的
    # 同名服务也可能在跑 —— 松匹配会抓到多条序列, 数值比较直接出错
    local prom_mem
    prom_mem=$(grep "name=\"$cn\"" "$TEXTFILE" | grep mem_used | awk '{print $NF}')
    local stats_mem_raw
    stats_mem_raw=$(docker stats --no-stream --format '{{.MemUsage}}' "$cn")
    local stats_mem
    stats_mem=$(python3 - "$stats_mem_raw" <<'PY'
import sys
used = sys.argv[1].split('/')[0].strip()
units = {'B': 1, 'KiB': 1024, 'MiB': 1024**2, 'GiB': 1024**3}
num = float(''.join(c for c in used if c.isdigit() or c == '.'))
unit = used.lstrip('0123456789.').strip()
print(int(num * units.get(unit, 1)))
PY
)
    echo "[内存] .prom: $prom_mem B | docker stats: $stats_mem B"
    awk -v a="$prom_mem" -v b="$stats_mem" 'BEGIN { d=a-b; if (d<0) d=-d; if (d/b > 0.10) exit 1 }' \
        && echo "    [ok] 误差 ≤10%" || { echo "    [FAIL] 误差 >10%（内存应在两个采样点间近似不变）"; fail=1; }

    # CPU 波动大，只验证量级合理（0 ≤ 值 ≤ 核数×100）
    local prom_cpu
    prom_cpu=$(grep "name=\"$cn\"" "$TEXTFILE" | grep cpu_percent | awk '{print $NF}')
    echo "[CPU] .prom: ${prom_cpu}%（两个采样点间 CPU 波动属正常，量级校验）"
    awk -v c="$prom_cpu" 'BEGIN { if (c < 0 || c > 1600) exit 1 }' \
        && echo "    [ok] 在合理量级内" || { echo "    [FAIL]"; fail=1; }

    [ "$fail" = "0" ] || return 1
}

do_no_residue() {
    step "no-residue" "停掉 pyshop-api 后重跑 stats-export，指标不得残留"
    # 残留检查要锁死完整容器名(02 号实验的裸 pyshop-api 在跑时, 松匹配会把
    # 别人家的序列当成"残留"); 容器名必须在 stop 之前解析
    local cn
    cn=$(docker compose ps -q pyshop-api | xargs docker inspect -f '{{.Name}}' | sed 's|^/||')
    docker compose stop pyshop-api >/dev/null
    do_stats_export
    if [ -n "$cn" ] && grep -q "name=\"$cn\"" "$TEXTFILE"; then
        echo "    [FAIL] pyshop-api 已停但指标仍残留"; return 1
    fi
    echo "    [ok] 已停容器不再出现（列表驱动生效）"
    docker compose start pyshop-api >/dev/null
    sleep 3
}

do_verify() {
    step "verify" "经 Prometheus 查询断言 textfile 指标入库"
    local waited=0
    local got=""
    while [ "$waited" -lt 30 ]; do
        got=$(prom_query 'docker_container_mem_used_bytes{name=~".*node-exporter.*"}')
        [ -n "$got" ] && break
        sleep 5; waited=$((waited + 5))
    done
    echo "docker_container_mem_used_bytes{name=~'.*node-exporter.*'} = ${got:-无}"
    [ -n "$got" ] && echo "    [ok] 手写指标经 Prometheus 可查" \
                   || { echo "    [FAIL]"; exit 1; }
}

do_clean() {
    step "clean" "compose down -v；textfile 产物保留供复查"
    docker compose down -v --remove-orphans
    echo "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)           do_up ;;
        host-check)   do_host_check ;;
        stats-export) do_stats_export ;;
        cross-check)  do_cross_check ;;
        no-residue)   do_no_residue ;;
        verify)       do_verify ;;
        clean)        do_clean ;;
        all)          do_up; do_host_check; do_stats_export; do_cross_check; do_no_residue; do_stats_export; do_verify; do_clean ;;
        *) echo "可用: up | host-check | stats-export | cross-check | no-residue | verify | clean | all" >&2; exit 1 ;;
    esac
}
main "$@"
