#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${1:-}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$1"
  set +a
fi

: "${STACK_NAME:?STACK_NAME is required}"
: "${KAFKA_TOPIC:=video-processing}"
: "${KAFKA_DLQ_TOPIC:=${KAFKA_TOPIC}-dlq}"
: "${KAFKA_PARTITIONS:=3}"

NETWORK="${STACK_NAME}_backend"

docker run --rm \
  --network "$NETWORK" \
  -e KAFKA_TOPIC \
  -e KAFKA_DLQ_TOPIC \
  -e KAFKA_PARTITIONS \
  --entrypoint /bin/sh \
  apache/kafka:3.7.1 -c '
    until /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka:9092 --list >/dev/null 2>&1; do
      echo "waiting for kafka..."
      sleep 2
    done
    /opt/kafka/bin/kafka-topics.sh \
      --bootstrap-server kafka:9092 \
      --create --if-not-exists \
      --topic "$KAFKA_TOPIC" \
      --partitions "$KAFKA_PARTITIONS" \
      --replication-factor 1
    /opt/kafka/bin/kafka-topics.sh \
      --bootstrap-server kafka:9092 \
      --create --if-not-exists \
      --topic "$KAFKA_DLQ_TOPIC" \
      --partitions "$KAFKA_PARTITIONS" \
      --replication-factor 1
    echo "kafka topics ready"
  '
