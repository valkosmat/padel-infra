#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

DEPLOY_ENV="${1:-}"
if [[ -z "$DEPLOY_ENV" ]]; then
  echo "usage: $0 <local|dev|prod>" >&2
  exit 1
fi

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

: "${IMAGE_REGISTRY:?IMAGE_REGISTRY is required}"
: "${IMAGE_TAG:?IMAGE_TAG is required}"
: "${PUBLIC_BASE_URL:?PUBLIC_BASE_URL is required}"
: "${MINIO_PUBLIC_ENDPOINT:?MINIO_PUBLIC_ENDPOINT is required}"
: "${MINIO_BUCKET:=padel-video-bucket}"

PUSH="${PUSH:-0}"
PLATFORM_ARGS=()
if [[ -n "${DOCKER_PLATFORM:-}" ]]; then
  PLATFORM_ARGS=(--platform "$DOCKER_PLATFORM")
fi

tag() {
  echo "${IMAGE_REGISTRY}/$1:${IMAGE_TAG}"
}

AI_DOCKERFILE="Dockerfile.cpu"
if [[ "${AI_GPU:-0}" == "1" ]]; then
  AI_DOCKERFILE="Dockerfile"
fi

echo "==> building core-api: $(tag padel-core-service)"
docker build "${PLATFORM_ARGS[@]}" -t "$(tag padel-core-service)" ../padel-core-service

echo "==> building api-gateway: $(tag padel-api-gateway)"
docker build "${PLATFORM_ARGS[@]}" -t "$(tag padel-api-gateway)" ../padel-api-gateway

echo "==> building frontend: $(tag padel-frontend)"
docker build "${PLATFORM_ARGS[@]}" \
  --build-arg "VITE_API_BASE_URL=${PUBLIC_BASE_URL}" \
  --build-arg "VITE_S3_PUBLIC_URL=${MINIO_PUBLIC_ENDPOINT}" \
  --build-arg "VITE_S3_BUCKET=${MINIO_BUCKET}" \
  -t "$(tag padel-frontend)" ../frontend

echo "==> building ai-worker ($AI_DOCKERFILE): $(tag padel-ai-worker)"
docker build "${PLATFORM_ARGS[@]}" -f "../padel-ai-worker/${AI_DOCKERFILE}" -t "$(tag padel-ai-worker)" ../padel-ai-worker

if [[ "$PUSH" == "1" ]]; then
  for image in padel-core-service padel-api-gateway padel-frontend padel-ai-worker; do
    echo "==> pushing $(tag "$image")"
    docker push "$(tag "$image")"
  done
fi

echo "images are ready"
