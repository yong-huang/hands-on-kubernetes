#!/usr/bin/env bash
# =============================================================================
# observability · 一键编排器 —— 顺序跑全部实验的 all 流程并汇总
# 用法:
#   run_all.sh                # 全部实验(串行, 全程约 30-40 分钟)
#   run_all.sh 28 26          # 只跑指定编号(空格分隔)
#   run_all.sh --list         # 只列出可跑实验与入口脚本
# 汇总规则: 每个实验的 <runner>.sh all 的退出码; 任一非零 → 总退出码 1
# =============================================================================
set -u
cd "$(dirname "$0")"

declare -a DIRS=() SCRIPTS=()
for d in $(ls -d [0-9][0-9]_*/ 2>/dev/null | sort); do
    d="${d%/}"
    # 每个实验目录恰有一个顶层 runner(排除辅助脚本)
    script=$(find "$d" -maxdepth 1 -name "*.sh" ! -name "*_check_probe*" -perm -u+x | head -1)
    [ -n "$script" ] && { DIRS+=("$d"); SCRIPTS+=("$script"); }
done

if [ "${1:-}" = "--list" ]; then
    echo "可跑实验: ${#DIRS[@]} 个"
    for i in "${!DIRS[@]}"; do
        printf "  %-34s %s\n" "${DIRS[$i]}" "$(basename "${SCRIPTS[$i]}")"
    done
    exit 0
fi

# 编号过滤
if [ $# -gt 0 ]; then
    FILTERED_DIRS=(); FILTERED_SCRIPTS=()
    for i in "${!DIRS[@]}"; do
        num=$(basename "${DIRS[$i]}" | cut -d_ -f1)
        for want in "$@"; do
            if [ "$num" = "$want" ]; then
                FILTERED_DIRS+=("${DIRS[$i]}"); FILTERED_SCRIPTS+=("${SCRIPTS[$i]}")
            fi
        done
    done
    DIRS=("${FILTERED_DIRS[@]:-}"); SCRIPTS=("${FILTERED_SCRIPTS[@]:-}")
    [ -z "${DIRS[0]:-}" ] && { echo "无匹配实验: $*" >&2; exit 2; }
fi

PASS=0; FAIL=0; FAILED_LIST=""
echo "==== observability 一键交付: ${#DIRS[@]} 个实验 ===="
for i in "${!DIRS[@]}"; do
    d="${DIRS[$i]}"; s="${SCRIPTS[$i]}"
    echo "---- [$d] $(basename "$s") all"
    if bash "$s" all > "/tmp/obs_run_${d}.log" 2>&1; then
        echo "     ✅ PASS (日志: /tmp/obs_run_${d}.log)"
        PASS=$((PASS+1))
    else
        echo "     ❌ FAIL (日志尾部见下)"
        tail -5 "/tmp/obs_run_${d}.log" | sed 's/^/        /'
        FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST $d"
    fi
done
echo "==== 汇总: PASS=$PASS FAIL=$FAIL ===="
[ $FAIL -gt 0 ] && { echo "失败实验:$FAILED_LIST" >&2; exit 1; }
echo "==== 全绿交付 ===="
