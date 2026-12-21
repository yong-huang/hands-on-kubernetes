#!/usr/bin/env bash
# =============================================================================
# 07 · Kafka Topic Operator(真实外部集群) —— 主演示脚本
# 覆盖: 真实 Kafka(KRaft) 起集群 → operator(host run, AdminClient 收敛)
#       → CR 创建 → 真实 topic 出现(双源对拍: AdminClient vs kafka CLI)
#       → 分区扩容单行道 → 删 CR finalizer 同步删 topic → 清理
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="$(kubectl config current-context | sed 's/^kind-//')"
KAFKA_C="kafka-lab07"
BROKER="localhost:9092"

step() { echo; echo "=====> [$1] $2"; }
note() { echo "        $1"; }

topics_list() { docker exec $KAFKA_C /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list 2>/dev/null; }
partitions_of() { docker exec $KAFKA_C /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic "$1" 2>/dev/null | grep -cE "Partition: [0-9]"; }

# ----------------------------- 1. 起 Kafka + operator -----------------------------
do_up() {
    step "up" "真实 Kafka(KRaft 单节点) + operator(host run, 真实 AdminClient)"
    if [ "$(docker inspect -f '{{.State.Running}}' $KAFKA_C 2>/dev/null)" != "true" ]; then
        docker run -d --name $KAFKA_C -p 9092:9092 \
            -e CLUSTER_ID=4L6g3nShT-eMCtK--X86sw -e KAFKA_NODE_ID=1 \
            -e KAFKA_PROCESS_ROLES=broker,controller \
            -e KAFKA_LISTENERS=PLAINTEXT://:9092,CONTROLLER://:9093 \
            -e KAFKA_ADVERTISED_LISTENERS=PLAINTEXT://localhost:9092 \
            -e KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER \
            -e KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT \
            -e KAFKA_CONTROLLER_QUORUM_VOTERS=1@localhost:9093 \
            -e KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=1 \
            -e KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0 \
            apache/kafka:3.9.0 >/dev/null
        sleep 8
    fi
    until docker exec $KAFKA_C /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list >/dev/null 2>&1; do
        sleep 2
    done
    note "真实 Kafka 就绪(KRaft, bootstrap $BROKER)"

    make install >/dev/null 2>&1
    pkill -f "exe/main" 2>/dev/null || true; sleep 1
    (make run > /tmp/kafka_operator.log 2>&1 &)
    sleep 12
    grep -qE "Starting workers" /tmp/kafka_operator.log \
        && echo "    [ok] operator 运行中(host run, AdminClient 收敛)" \
        || { echo "    [FAIL] operator 未就绪" >&2; return 1; }
}

# ----------------------------- 2. CR 创建 → 真实 topic -----------------------------
do_create() {
    step "create" "apply KafkaTopic CR(partitions=3, RF=1) → 真实 topic 出现"
    cat > /tmp/kt.yaml <<EOF
apiVersion: kafka.example.com/v1
kind: KafkaTopic
metadata: { name: orders-events }
spec:
  topicName: orders-events
  bootstrapServers: $BROKER
  partitions: 3
  replicationFactor: 1
  configs: { "retention.ms": "604800000" }
EOF
    kubectl apply -f /tmp/kt.yaml >/dev/null
    sleep 6
    kubectl --context kind-$CLUSTER get kafkatopic orders-events -o jsonpath='{.status.ready}' | grep -q true \
        || { echo "    [FAIL] CR 未 Ready" >&2; return 1; }

    local listed
    listed=$(topics_list | grep -c "^orders-events$")
    echo "    Kafka 集群实际 topic 列表(kafka-topics.sh): $(topics_list | tr '\n' ' ')"
    [ "$listed" -ge 1 ] \
        && echo "    [ok] 双源对拍: CR Ready=true 且真实集群 topic 在场" \
        || { echo "    [FAIL] topic 未在真实集群出现" >&2; return 1; }

    local parts
    parts=$(partitions_of orders-events)
    [ "$parts" = "3" ] && echo "    [ok] partitions=3(RF=1) 与 spec 一致" \
        || { echo "    [FAIL] partitions=$parts ≠ 3" >&2; return 1; }
}

# ----------------------------- 3. 分区扩容单行道 -----------------------------
do_expand() {
    step "expand" "分区扩容 3→5(单行道: 只增不减)"
    kubectl patch kafkatopic orders-events --type merge -p '{"spec":{"partitions":5}}' >/dev/null
    sleep 6
    local parts
    parts=$(partitions_of orders-events)
    [ "$parts" = "5" ] && echo "    [ok] 真实集群分区已扩到 5" \
        || { echo "    [FAIL] 扩容未生效(partitions=$parts)" >&2; return 1; }

    # 缩减请求被拒
    kubectl patch kafkatopic orders-events --type merge -p '{"spec":{"partitions":2}}' >/dev/null
    sleep 6
    local cond
    cond=$(kubectl --context kind-$CLUSTER get kafkatopic orders-events -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}')
    [ "$cond" = "ShrinkRejected" ] && echo "    [ok] 缩减请求被拒(ShrinkRejected)——分区是单行道" \
        || { echo "    [FAIL] 缩减未被拒绝(reason=$cond)" >&2; return 1; }
}

# ----------------------------- 4. 删 CR → finalizer 同步删 topic -----------------------------
do_delete() {
    step "delete" "删 CR → finalizer 防孤儿 → 真实 topic 同步删除"
    kubectl --context kind-$CLUSTER delete kafkatopic orders-events --wait=false >/dev/null
    sleep 8
    local listed
    listed=$(topics_list | grep -c "^orders-events$" || true)
    [ "$listed" = "0" ] && echo "    [ok] 真实 topic 已随 CR 删除(finalizer 防孤儿生效)" \
        || { echo "    [FAIL] topic 残留(孤儿!)" >&2; return 1; }
    kubectl --context kind-$CLUSTER get kafkatopic orders-events 2>/dev/null | grep -q Terminating \
        && echo "    [ok] CR 已放行删除" || true
}

# ----------------------------- 5. 清理 -----------------------------
do_clean() {
    step "clean" "收 operator + 删 CRD + 停 Kafka"
    pkill -f "exe/main" 2>/dev/null || true
    make uninstall >/dev/null 2>&1 || true
    docker rm -f $KAFKA_C >/dev/null 2>&1 || true
    note "清理完成"
}

main() {
    local target="${1:-all}"
    case "${target}" in
        up)      do_up ;;
        create)  do_create ;;
        expand)  do_expand ;;
        delete)  do_delete ;;
        clean)   do_clean ;;
        all)     do_up; do_create; do_expand; do_delete; do_clean ;;
        *) echo "可用: up | create | expand | delete | clean | all" >&2; exit 1 ;;
    esac
}

main "$@"
