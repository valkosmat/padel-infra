#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${1:-}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$1"
  set +a
fi

: "${STACK_NAME:?STACK_NAME is required}"
: "${MINIO_ROOT_USER:?MINIO_ROOT_USER is required}"
: "${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD is required}"
: "${MINIO_BUCKET:=padel-video-bucket}"
: "${COACH_DOCS_BUCKET:=padel-coach-docs}"

NETWORK="${STACK_NAME}_backend"

docker run --rm \
  --network "$NETWORK" \
  -e MINIO_ROOT_USER \
  -e MINIO_ROOT_PASSWORD \
  -e MINIO_BUCKET \
  -e COACH_DOCS_BUCKET \
  --entrypoint /bin/sh \
  minio/mc -c '
    until mc alias set local http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null 2>&1; do
      echo "waiting for minio..."
      sleep 2
    done
    mc mb --ignore-existing "local/$MINIO_BUCKET"
    mc anonymous set public "local/$MINIO_BUCKET"
    mc mb --ignore-existing "local/$COACH_DOCS_BUCKET"
    echo "minio buckets ready"
  '
