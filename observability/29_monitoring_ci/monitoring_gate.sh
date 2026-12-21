#!/usr/bin/env bash
# =============================================================================
# 29 · 监控即代码 CI 门禁 —— 监控配置的统一入口校验器(CI 可直接调用)
# 四类门禁:
#   1. 语法  promtool check rules/config + YAML 级校验(alertmanager)
#   2. 单元  promtool test rules(目录内有 *_test.yml 即跑)
#   3. 词典  dashboard expr 指标 ⊆ metric_dictionary.yml(17 的治理口径)
#   4. 约定  告警必须有 for + labels.severity + annotations.runbook_url
# 用法:
#   monitoring_gate.sh all      # 全量门禁
#   monitoring_gate.sh changed  # 增量: 只校验 git 变更涉及的实验目录(CI 惯用法)
#   monitoring_gate.sh pack     # 输出配置包 sha256(交付物指纹)
# 机制细节(踩坑换来的):
#   - promtool check config 会校验 rule_files 可达 —— 教学配置里的 /etc/... 容器内
#     绝对路径在宿主不存在, 先 sed 到本次挂载位再查
#   - promtool test rules 的 rule_files 相对路径按"测试文件所在目录"解析,
#     必须把 promtool 的工作目录切到该目录
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")"

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo ..)"
OBS="$ROOT/observability"
IMG="prom/prometheus"
FAIL=0

step() { echo "=====> [$1] $2"; }
note() { echo "        $1"; }
die()  { echo "    [FAIL] $1" >&2; FAIL=$((FAIL+1)); }

collect() { # collect <mode> -> 每行一个实验目录名
    local mode="$1"
    if [ "$mode" = "changed" ]; then
        git -C "$ROOT" diff --name-only HEAD 2>/dev/null | grep -E "observability/" | cut -d/ -f2 | sort -u
    else
        ls "$OBS" | grep -E "^[0-9]{2}_" | sort
    fi
}

# ---------- 门禁 1: 语法 ----------
gate_syntax() { # gate_syntax <实验目录名>
    local lab="$1" d="$OBS/$1" f rel
    for f in "$d"/configs/rules/*.yml "$d"/configs/prometheus/*.yml "$d"/configs/am/*.yml; do
        [ -f "$f" ] || continue
        case "$f" in *_test.yml) continue ;; esac
        rel="configs/${f#$d/configs/}"
        case "$f" in
            */configs/rules/*)
                docker run --rm -v "$d:/w" -w /w --entrypoint promtool "$IMG" \
                    check rules "$rel" >/dev/null 2>&1 \
                    && note "语法: $lab/$rel ok" || die "语法: $lab/$rel" ;;
            *prometheus/*)
                # rule_files 是容器内绝对路径(/etc/prometheus/rules/...): 宿主不存在,
                # 生成临时副本把规则路径改写到本次挂载位再校验
                sed "s|/etc/prometheus/rules/|/w/configs/rules/|g" "$f" > "$d/configs/prometheus/.gate_tmp.yml"
                local out
                out=$(docker run --rm -v "$d:/w" -w /w --entrypoint promtool "$IMG" \
                    check config "configs/prometheus/.gate_tmp.yml" 2>&1)
                if [ $? -eq 0 ]; then
                    note "语法: $lab/$rel ok"
                else
                    { echo "rc-branch reached, out_len=${#out}"; echo "$out"; } > /tmp/gate_out.log
                    die "语法: $lab/$rel"
                fi
                rm -f "$d/configs/prometheus/.gate_tmp.yml" ;;
            *am/*)
                # alertmanager 配置: prom/prometheus 镜像无 amtool, 做 YAML 级约定校验
                python3 - "$f" "$lab/$rel" <<'PY' && note "语法: $lab/$rel ok" || die "语法: $lab/$rel"
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1])) or {}
assert "route" in doc and "receivers" in doc, "缺 route/receivers"
assert doc["route"].get("receiver"), "根 route 无 receiver"
PY
                ;;
        esac
    done
}

# ---------- 门禁 2: 单元测试 ----------
gate_unit() { # gate_unit <实验目录名>
    local lab="$1" d="$OBS/$1" t
    for t in "$d"/configs/rules/*_test.yml; do
        [ -f "$t" ] || return 0
        local name; name=$(basename "$t")
        docker run --rm -v "$d:/w" -w /w/configs/rules --entrypoint promtool "$IMG" \
            test rules "$name" >/dev/null 2>&1 \
            && note "单元: $lab/configs/rules/$name ok" || die "单元: $lab/configs/rules/$name"
    done
}

# ---------- 门禁 3: 词典 diff ----------
gate_dict() { # gate_dict <实验目录名>
    local d="$OBS/$1"
    [ -f "$d/configs/metric_dictionary.yml" ] || return 0
    python3 - "$d" "$1" <<'PY' && note "词典: $1 ok" || die "词典: $1"
import json, re, sys, glob, yaml
d, name = sys.argv[1], sys.argv[2]
dic = set(yaml.safe_load(open(f"{d}/configs/metric_dictionary.yml"))["metrics"])
bad = []
for jf in glob.glob(f"{d}/configs/grafana/dashboards/*.json"):
    dash = json.load(open(jf))
    exprs = [t["expr"] for p in dash["panels"] for t in p.get("targets", [])]
    cleaned = " ".join(re.sub(r'"[^"]*"', "", re.sub(r"\[[^\]]*\]", "", e)) for e in exprs)
    tokens = set(re.findall(r"[a-zA-Z_:][a-zA-Z0-9_:]*", cleaned))
    non_metric = {"sum","rate","increase","by","without","topk","bottomk","histogram_quantile",
                  "absent","avg","count","min","max","irate","le","job","instance","status",
                  "endpoint","method","and","or","unless","on","group_left","group_right",
                  "bool","inf","nan","clamp","if"}
    unknown = sorted((tokens - non_metric) - dic)
    if unknown:
        bad += unknown
        print(f"    未登记指标 {jf.split('/')[-1]}: {unknown}", file=sys.stderr)
raise SystemExit(1 if bad else 0)
PY
}

# ---------- 门禁 4: 告警约定 ----------
gate_convention() { # gate_convention <实验目录名>
    local d="$OBS/$1"
    python3 - "$d" "$1" <<'PY' && note "约定: $1 ok" || die "约定: $1"
import sys, glob, yaml
d, name = sys.argv[1], sys.argv[2]
problems = []
for f in glob.glob(f"{d}/configs/rules/*.yml"):
    if f.endswith("_test.yml"):
        continue
    doc = yaml.safe_load(open(f)) or {}
    for g in doc.get("groups", []):
        for r in g.get("rules", []):
            if "alert" not in r:
                continue
            miss = [k for k in ("for", "labels") if k not in r]
            if "severity" not in r.get("labels", {}):
                miss.append("labels.severity")
            if "runbook_url" not in r.get("annotations", {}):
                miss.append("annotations.runbook_url")
            if miss:
                problems.append(f"{f.split('/')[-1]}:{r['alert']} 缺 {','.join(miss)}")
if problems:
    for p in problems:
        print(f"    {p}", file=sys.stderr)
    raise SystemExit(1)
PY
}

# ---------- 配置包 hash ----------
do_pack() {
    step "pack" "监控配置包 sha256 —— 交付物指纹"
    local h
    h=$(cd "$OBS" && find . -path "*/data" -prune -o -path "*/runbooks" -prune -o \
        \( -name "*.yml" -o -name "*.yaml" -o -name "*.json" \) -type f -print 2>/dev/null \
        | sort | xargs cat 2>/dev/null | sha256sum | awk '{print substr($1,1,16)}')
    mkdir -p data
    echo "$h" | tee data/monitoring_package.sha256
    note "口径: observability 下全部配置文件(yml/json, 排除 data/runbooks)按路径排序拼接 sha256 前 16 位"
    note "任何配置改动都会改变指纹 —— 交付物与指纹一起出, 变更可追溯"
}

main() {
    local mode="${1:-all}"
    case "$mode" in
        pack) do_pack; exit $FAIL ;;
        all|changed)
            step "$mode" "监控配置门禁($mode)"
            local dirs; dirs=$(collect "$mode")
            [ -z "$dirs" ] && { echo "    (无目标文件)"; exit 0; }
            for d in $dirs; do
                [ -d "$OBS/$d/configs" ] || continue
                gate_syntax "$d"
                gate_unit "$d"
                gate_dict "$d"
                gate_convention "$d"
            done
            if [ $FAIL -eq 0 ]; then
                echo "=====> 门禁全绿, 允许合并"
            else
                echo "=====> 门禁失败 $FAIL 项 —— 阻断合并" >&2
                exit 1
            fi
            ;;
        *) echo "用法: monitoring_gate.sh all|changed|pack" >&2; exit 2 ;;
    esac
}

main "$@"
