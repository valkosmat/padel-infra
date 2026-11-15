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
  if [[ "$JWT_SECRET" == change-me* || ${#JWT_SECRET} -lt 32 ]]; then
    echo "refusing to deploy prod with a placeholder/short JWT_SECRET (min 32 chars)" >&2
    exit 1
  fi
  if [[ "$DB_PASSWORD" == change-me* || ${#DB_PASSWORD} -lt 12 ]]; then
    echo "refusing to deploy prod with a placeholder/short DB_PASSWORD (min 12 chars)" >&2
    exit 1
  fi
  if [[ "${MINIO_ROOT_USER:-minioadmin}" == "minioadmin" ]]; then
    echo "refusing to deploy prod with the default MINIO_ROOT_USER" >&2
    exit 1
  fi
  if [[ "${MINIO_ROOT_PASSWORD:-}" == change-me* || ${#MINIO_ROOT_PASSWORD} -lt 12 ]]; then
    echo "refusing to deploy prod with a placeholder/short MINIO_ROOT_PASSWORD (min 12 chars)" >&2
    exit 1
  fi
  if [[ "${MINIO_IMAGE_TAG:-latest}" == "latest" ]]; then
    echo "refusing to deploy prod with MINIO_IMAGE_TAG=latest; pin a tested release" >&2
    exit 1
  fi
  if [[ "${IMAGE_TAG:-latest}" == "latest" || "${IMAGE_TAG:-}" == "dev" ]]; then
    echo "refusing to deploy prod with a moving IMAGE_TAG" >&2
    exit 1
  fi
  case "${IMAGE_REGISTRY:-}" in
    ""|*youruser*|*example.com*|change-me*)
      echo "refusing to deploy prod with placeholder IMAGE_REGISTRY" >&2
      exit 1
      ;;
  esac
  case "${DOMAIN:-}" in
    ""|*example.com*|change-me*)
      echo "refusing to deploy prod with placeholder DOMAIN" >&2
      exit 1
      ;;
  esac
  case "${S3_DOMAIN:-}" in
    ""|*example.com*|change-me*)
      echo "refusing to deploy prod with placeholder S3_DOMAIN" >&2
      exit 1
      ;;
  esac
  case "${ACME_EMAIL:-}" in
    ""|*example.com*|change-me*)
      echo "refusing to deploy prod with placeholder ACME_EMAIL" >&2
      exit 1
      ;;
  esac
  if [[ "${ACME_CA_SERVER:-}" == *staging* ]]; then
    echo "refusing to deploy prod with the Let's Encrypt staging CA" >&2
    exit 1
  fi

  admin_email="${ADMIN_BOOTSTRAP_EMAIL:-}"
  admin_password="${ADMIN_BOOTSTRAP_PASSWORD:-}"
  if [[ -n "$admin_email" || -n "$admin_password" ]]; then
    if [[ -z "$admin_email" || -z "$admin_password" ]]; then
      echo "ADMIN_BOOTSTRAP_EMAIL and ADMIN_BOOTSTRAP_PASSWORD must be set together" >&2
      exit 1
    fi
    case "$admin_email" in
      *example.com*|change-me*)
        echo "refusing to deploy prod with placeholder ADMIN_BOOTSTRAP_EMAIL" >&2
        exit 1
        ;;
    esac
    if [[ "$admin_password" == change-me* || ${#admin_password} -lt 12 ]]; then
      echo "refusing to deploy prod with a placeholder/short ADMIN_BOOTSTRAP_PASSWORD (min 12 chars)" >&2
      exit 1
    fi
  else
    echo "warning: admin bootstrap is disabled; make sure an admin already exists" >&2
  fi

  case "${EMAIL_MODE:-log}" in
    smtp)
      : "${SMTP_HOST:?SMTP_HOST is required when EMAIL_MODE=smtp}"
      : "${SMTP_FROM:?SMTP_FROM is required when EMAIL_MODE=smtp}"
      : "${SMTP_PASS:?SMTP_PASS is required when EMAIL_MODE=smtp}"
      case "$SMTP_HOST" in
        *example.com*|change-me*)
          echo "refusing to deploy prod with placeholder SMTP_HOST" >&2
          exit 1
          ;;
      esac
      case "$SMTP_FROM" in
        *example.com*|change-me*)
          echo "refusing to deploy prod with placeholder SMTP_FROM" >&2
          exit 1
          ;;
      esac
      case "$SMTP_PASS" in
        change-me*|*example.com*)
          echo "refusing to deploy prod with placeholder SMTP_PASS" >&2
          exit 1
          ;;
      esac
      ;;
    log)
      if [[ "${ALLOW_LOG_EMAIL:-0}" != "1" ]]; then
        echo "refusing to deploy prod with EMAIL_MODE=log; configure SMTP or set ALLOW_LOG_EMAIL=1" >&2
        exit 1
      fi
      ;;
    *)
      echo "EMAIL_MODE must be smtp or log" >&2
      exit 1
      ;;
  esac

  if [[ -z "${YOOKASSA_SHOP_ID:-}" || -z "${YOOKASSA_SECRET_KEY:-}" ]]; then
    echo "warning: YooKassa is not configured; payment endpoints will be unavailable" >&2
  fi

  env_perms="$(stat -c '%a' "$ENV_FILE" 2>/dev/null || true)"
  if [[ "$env_perms" =~ [0-9][0-9][4-7]$ ]]; then
    echo "warning: $ENV_FILE is readable by group/others; run: chmod 600 $ENV_FILE" >&2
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

if [[ "${AI_GPU:-0}" == "1" ]]; then
  runtimes="$(docker info --format '{{json .Runtimes}}' 2>/dev/null || true)"
  if [[ "$runtimes" != *'"nvidia"'* ]]; then
    echo "AI_GPU=1 but the nvidia Docker runtime is not configured" >&2
    exit 1
  fi
  default_runtime="$(docker info --format '{{.DefaultRuntime}}' 2>/dev/null || true)"
  if [[ "$default_runtime" != "nvidia" ]]; then
    echo "AI_GPU=1 but Docker default-runtime is '$default_runtime', expected 'nvidia'" >&2
    exit 1
  fi
  node_labels="$(docker node inspect self --format '{{json .Spec.Labels}}' 2>/dev/null || true)"
  if [[ "$node_labels" != *'"nvidia-gpu"'* ]]; then
    echo "AI_GPU=1 but this node is not labelled nvidia-gpu=1" >&2
    exit 1
  fi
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
