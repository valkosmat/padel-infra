#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

DEPLOY_ENV="${1:-}"
case "$DEPLOY_ENV" in
  dev|prod) ;;
  *)
    echo "usage: $0 <dev|prod>" >&2
    exit 1
    ;;
esac

ENV_FILE="${ENV_FILE:-envs/${DEPLOY_ENV}.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "missing env file: $ENV_FILE" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

: "${STACK_NAME:?STACK_NAME is required}"
: "${DB_USER:=padel_user}"
: "${DB_PASSWORD:?DB_PASSWORD is required}"
: "${DB_NAME:=padel_db}"
: "${MINIO_ROOT_USER:?MINIO_ROOT_USER is required}"
: "${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD is required}"
: "${MINIO_BUCKET:=padel-video-bucket}"
: "${COACH_DOCS_BUCKET:=padel-coach-docs}"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_ROOT="${BACKUP_ROOT:-backups/${DEPLOY_ENV}}"
mkdir -p "$BACKUP_ROOT"
BACKUP_ROOT="$(cd "$BACKUP_ROOT" && pwd)"
DEST="${BACKUP_ROOT}/${STAMP}"
mkdir -p "$DEST"
chmod 700 "$BACKUP_ROOT" "$DEST"

postgres_container="$(docker ps -q \
  --filter "label=com.docker.swarm.service.name=${STACK_NAME}_postgres-db" \
  | head -n 1)"
if [[ -z "$postgres_container" ]]; then
  echo "postgres container for stack ${STACK_NAME} is not running" >&2
  exit 1
fi

echo "==> backing up postgres to $DEST/postgres.sql.gz"
docker exec -e PGPASSWORD="$DB_PASSWORD" "$postgres_container" \
  pg_dump -U "$DB_USER" -d "$DB_NAME" --no-owner --clean --if-exists \
  | gzip > "$DEST/postgres.sql.gz"

echo "==> backing up minio buckets to $DEST/minio"
docker run --rm \
  --network "${STACK_NAME}_backend" \
  -v "$DEST:/backup" \
  -e MINIO_ROOT_USER \
  -e MINIO_ROOT_PASSWORD \
  -e MINIO_BUCKETS="${MINIO_BUCKET} ${COACH_DOCS_BUCKET}" \
  --entrypoint /bin/sh \
  minio/mc -c '
    until mc alias set local http://minio:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null 2>&1; do
      echo "waiting for minio..."
      sleep 2
    done
    for bucket in $MINIO_BUCKETS; do
      echo "mirroring $bucket"
      mc mirror --overwrite "local/$bucket" "/backup/minio/$bucket"
    done
  '

if docker volume inspect "${STACK_NAME}_traefik-acme" >/dev/null 2>&1; then
  echo "==> backing up traefik ACME storage"
  docker run --rm \
    -v "${STACK_NAME}_traefik-acme:/data:ro" \
    -v "$DEST:/backup" \
    --entrypoint /bin/sh \
    alpine:3.22 -c 'tar czf /backup/traefik-acme.tgz -C /data .'
else
  echo "warning: volume ${STACK_NAME}_traefik-acme not found; skipping ACME backup" >&2
fi

echo "backup completed: $DEST"
