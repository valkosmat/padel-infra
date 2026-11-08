#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

DEPLOY_ENV="${1:-}"
case "$DEPLOY_ENV" in
  local|dev|prod) ;;
  *)
    echo "usage: $0 <local|dev|prod>" >&2
    exit 1
    ;;
esac

ENV_FILE="${ENV_FILE:-envs/${DEPLOY_ENV}.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "missing env file: $ENV_FILE" >&2
  echo "cp envs/${DEPLOY_ENV}.env.example $ENV_FILE" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-padel-${DEPLOY_ENV}}"
export STACK_NAME="${STACK_NAME:-padel-${DEPLOY_ENV}}"

: "${JWT_SECRET:?JWT_SECRET is required}"
: "${DB_PASSWORD:?DB_PASSWORD is required}"
: "${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD is required}"
: "${MINIO_BUCKET:=padel-video-bucket}"

if [[ "$DEPLOY_ENV" == "prod" ]]; then
  if [[ "$JWT_SECRET" == change-me* || ${#JWT_SECRET} -lt 24 ]]; then
    echo "refusing to deploy prod with a placeholder/short JWT_SECRET" >&2
    exit 1
  fi
  if [[ "$DB_PASSWORD" == change-me* ]]; then
    echo "refusing to deploy prod with a placeholder DB_PASSWORD" >&2
    exit 1
  fi
  if [[ "$MINIO_ROOT_PASSWORD" == change-me* ]]; then
    echo "refusing to deploy prod with a placeholder MINIO_ROOT_PASSWORD" >&2
    exit 1
  fi
fi

wait_http() {
  local url="$1"
  local attempts="${2:-90}"
  local curl_args=(-fsS --max-time 5)
  if [[ "${CURL_INSECURE:-0}" == "1" ]]; then
    curl_args+=(-k)
  fi

  echo "==> waiting for $url"
  for ((i = 1; i <= attempts; i++)); do
    if curl "${curl_args[@]}" "$url" >/dev/null 2>&1; then
      echo "    ready"
      return 0
    fi
    sleep 2
  done

  echo "timeout waiting for $url" >&2
  return 1
}

wait_stack_services() {
  local services=(
    "${STACK_NAME}_traefik"
    "${STACK_NAME}_postgres-db"
    "${STACK_NAME}_kafka"
    "${STACK_NAME}_minio"
    "${STACK_NAME}_api-gateway"
    "${STACK_NAME}_core-api"
    "${STACK_NAME}_ai-worker"
    "${STACK_NAME}_frontend"
  )
  local all_ready

  echo "==> waiting for swarm services"
  for ((i = 1; i <= 180; i++)); do
    all_ready=1
    for service in "${services[@]}"; do
      replicas="$(docker service ls --filter "name=${service}" --format '{{.Replicas}}' 2>/dev/null || true)"
      if [[ ! "$replicas" =~ ^([0-9]+)/([0-9]+)$ || "${BASH_REMATCH[1]}" != "${BASH_REMATCH[2]}" || "${BASH_REMATCH[1]}" == "0" ]]; then
        all_ready=0
        break
      fi
    done
    if [[ "$all_ready" == "1" ]]; then
      echo "    all services converged"
      return 0
    fi
    sleep 2
  done

  echo "timeout waiting for swarm services" >&2
  docker stack services "$STACK_NAME" >&2 || true
  return 1
}

pull_images() {
  local images=(
    "${IMAGE_REGISTRY}/padel-core-service:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/padel-api-gateway:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/padel-frontend:${IMAGE_TAG}"
    "${IMAGE_REGISTRY}/padel-ai-worker:${IMAGE_TAG}"
  )
  for image in "${images[@]}"; do
    echo "==> pulling $image"
    docker pull "$image"
  done
}

if [[ "$DEPLOY_ENV" == "local" ]]; then
  echo "==> starting local stack"
  docker compose \
    --env-file "$ENV_FILE" \
    -p "$COMPOSE_PROJECT_NAME" \
    -f docker-compose.yml \
    -f docker-compose.local.yml \
    up -d --remove-orphans

  wait_http "http://localhost:8000/health"
  wait_http "http://localhost:5173/"
  echo "local stack is ready: http://localhost:5173"
  exit 0
fi

if [[ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)" != "active" ]]; then
  echo "Docker Swarm is not active. Run: docker swarm init" >&2
  exit 1
fi

: "${DOMAIN:?DOMAIN is required}"
: "${S3_DOMAIN:?S3_DOMAIN is required}"
: "${ACME_EMAIL:?ACME_EMAIL is required}"
: "${IMAGE_REGISTRY:?IMAGE_REGISTRY is required}"
: "${IMAGE_TAG:?IMAGE_TAG is required}"

RESOLVE_IMAGE="${RESOLVE_IMAGE:-always}"
if [[ "${BUILD:-0}" == "1" ]]; then
  PUSH="${PUSH:-1}" ./scripts/build.sh "$DEPLOY_ENV"
  if [[ "${PUSH:-1}" == "0" ]]; then
    RESOLVE_IMAGE="never"
  fi
elif [[ "${PULL:-1}" == "1" ]]; then
  pull_images
fi

COMPOSE_FILES=(
  -c docker-compose.yml
  -c docker-compose.swarm.yml
)
if [[ "${AI_GPU:-0}" == "1" ]]; then
  COMPOSE_FILES+=(-c docker-compose.gpu.yml)
fi

echo "==> deploying stack $STACK_NAME"
docker stack deploy \
  --with-registry-auth \
  --prune \
  --resolve-image "$RESOLVE_IMAGE" \
  "${COMPOSE_FILES[@]}" \
  "$STACK_NAME"

wait_stack_services
./scripts/init-minio.sh "$ENV_FILE"
./scripts/init-kafka.sh "$ENV_FILE"

wait_http "https://${DOMAIN}/health" 120
wait_http "https://${DOMAIN}/" 120
echo "stack is ready: https://${DOMAIN}"
