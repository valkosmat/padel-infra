# padel-infra

Docker Compose / Docker Swarm deployment for the Padel platform.

This stack is intended for a solo developer running the whole platform on one VPS:

- `traefik` — HTTPS, Let's Encrypt, reverse proxy
- `frontend` — nginx static build
- `api-gateway` — JWT auth + proxy to core-api
- `core-api` — business API
- `ai-worker` — Kafka consumer, clip generation
- `postgres-db` — PostgreSQL
- `kafka` — single-node KRaft Kafka
- `minio` — S3-compatible storage

The old Kubernetes/kind/Helm stand has been removed; this compose stack is the only deployment path.

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | Base services, shared by local and Swarm |
| `docker-compose.local.yml` | Local dev: live reload, host ports, init jobs |
| `docker-compose.swarm.yml` | Production: Traefik, replicas, updates, resources |
| `docker-compose.gpu.yml` | Optional NVIDIA GPU for AI worker |
| `envs/*.env.example` | Environment templates |
| `scripts/build.sh` | Build and optionally push images |
| `scripts/deploy.sh` | Local up or Swarm deploy + health checks |
| `scripts/init-minio.sh` | Create buckets in Swarm |
| `scripts/init-kafka.sh` | Create Kafka topic and DLQ topic in Swarm |
| `scripts/backup.sh` | Back up Postgres, MinIO and ACME storage |
| `Makefile` | Short commands |

## Local development

```bash
cp envs/local.env.example envs/local.env
make up ENV=local
```

URLs:

- frontend: <http://localhost:5173>
- API gateway: <http://localhost:8000>
- MinIO API: <http://localhost:9000>
- MinIO console: <http://localhost:9001>
- Kafka UI: <http://localhost:8085>

The local stack uses live reload for core-api, api-gateway and ai-worker. The frontend runs through the Vite dev server.

Stop:

```bash
make down ENV=local
```

Rebuild local images only after changing Dockerfiles or dependencies:

```bash
make build-local
```

## Production / dev on a VPS

### Prerequisites

- Ubuntu/Debian VPS with Docker Engine and the Compose plugin
- DNS:
  - `padel.example.com` → VPS IP
  - `storage.padel.example.com` → VPS IP
- Firewall open: `22`, `80`, `443`
- Log in to the image registry:

```bash
docker login ghcr.io
```

### Prepare Swarm

Single-node Swarm is enough. Swarm is used for service VIPs, rolling updates and health-aware restarts.

```bash
docker swarm init
```

### Configure

```bash
cp envs/prod.env.example envs/prod.env
```

Edit `envs/prod.env`:

- `STACK_NAME`
- `IMAGE_REGISTRY` and `IMAGE_TAG`
- `DOMAIN`, `S3_DOMAIN`, `ACME_EMAIL`
- `JWT_SECRET` (32+ random characters)
- `DB_PASSWORD` (12+ characters)
- `MINIO_ROOT_USER`, `MINIO_ROOT_PASSWORD` (12+ characters)
- `MINIO_IMAGE_TAG` (pinned release, not `latest`)
- `ADMIN_BOOTSTRAP_EMAIL`, `ADMIN_BOOTSTRAP_PASSWORD` (12+ characters)
- `EMAIL_MODE=smtp` and real `SMTP_*` credentials
- YooKassa values if payments are enabled

For prod, `scripts/deploy.sh` rejects placeholder domains/registry/secrets, moving image tags, `MINIO_IMAGE_TAG=latest`, the Let's Encrypt staging CA and `EMAIL_MODE=log`. To intentionally launch without email delivery, set `ALLOW_LOG_EMAIL=1`. YooKassa being empty only produces a warning.

Set the env file permissions:

```bash
chmod 600 envs/prod.env
```

After the first successful boot, remove `ADMIN_BOOTSTRAP_EMAIL` and `ADMIN_BOOTSTRAP_PASSWORD` from the env file; the admin is already created and the password should not stay in the service environment.

Use URL-safe characters in `DB_USER` / `DB_PASSWORD`: the AI worker receives them inside `DATABASE_URL`. If the password contains reserved characters, URL-encode it or change the password.

For dev, use `envs/dev.env.example` and the Let's Encrypt staging ACME server. Staging certificates are not trusted by `curl`; use `CURL_INSECURE=1 ./scripts/deploy.sh dev` if the final health check fails on certificate verification.

### Build and deploy

Build on the VPS and push to the registry:

```bash
PUSH=1 ./scripts/build.sh prod
./scripts/deploy.sh prod
```

Or let the deploy script build and push:

```bash
BUILD=1 PUSH=1 ./scripts/deploy.sh prod
```

If images are already in the registry:

```bash
PULL=1 ./scripts/deploy.sh prod
```

For an image built directly on this node and not pushed:

```bash
BUILD=1 PUSH=0 ./scripts/deploy.sh prod
```

The deploy script:

1. validates the prod env and optional GPU runtime/label
2. deploys the stack with `docker stack deploy`
3. waits for all Swarm services to converge
4. creates MinIO buckets and the Kafka topic + DLQ topic
5. waits for `https://$DOMAIN/health` and `https://$DOMAIN/`

## Scaling

Only stateless services should be scaled:

```bash
GATEWAY_REPLICAS=3 CORE_REPLICAS=3 FRONTEND_REPLICAS=2 ./scripts/deploy.sh prod
```

Defaults:

| Service | Replicas |
|---|---:|
| api-gateway | 2 |
| core-api | 2 |
| frontend | 1 |
| ai-worker | 1 |
| postgres / kafka / minio | 1 |

Kafka partitions are set by `KAFKA_PARTITIONS` (default `3`). Increasing AI consumers beyond partitions does not help. GPU capacity is also a limit.

## Zero-downtime notes

- `api-gateway`, `core-api` and `frontend` use `order: start-first`.
- Stateful services use `order: stop-first`.
- Health checks gate Swarm updates.
- Traefik performs active health checks for gateway, frontend and MinIO.
- Migrations are protected by a PostgreSQL advisory lock, so multiple core replicas cannot run migrations at the same time.

For stricter production control, set `DB_AUTO_MIGRATE=false` and run migrations manually:

```bash
docker run --rm \
  --network padel-prod_backend \
  -e DB_HOST=postgres-db \
  -e DB_PORT=5432 \
  -e DB_USER=padel_user \
  -e DB_PASSWORD='...' \
  -e DB_NAME=padel_db \
  --entrypoint /usr/local/bin/migrate \
  ghcr.io/youruser/padel-core-service:v0.1.0
```

## Storage and CORS

- `MINIO_INTERNAL_ENDPOINT` is `http://minio:9000` inside the stack.
- `MINIO_PUBLIC_ENDPOINT` must be browser-reachable, e.g. `https://storage.padel.example.com`.
- `MINIO_CORS_ALLOW_ORIGIN` must match the frontend origin.
- The video bucket is public for direct playback; coach documents stay private and are accessed through presigned URLs.
- The MinIO console is not published by the stack. Temporarily publish it if needed:

```bash
docker service update --publish-add published=9001,target=9001 padel-prod_minio
ssh -L 9001:localhost:9001 user@vps
```

Then open <http://localhost:9001>. Remove the published port afterwards:

```bash
docker service update --publish-rm 9001 padel-prod_minio
```

## GPU

Set `AI_GPU=1` and `AI_ML_DEVICE=cuda` in the env file. This builds `padel-ai-worker` from the CUDA Dockerfile and adds `docker-compose.gpu.yml`.

Swarm does not support Compose `runtime`/`devices` fields. The GPU overlay reserves a generic resource, so the node must be labelled and Docker must use the NVIDIA runtime by default:

```bash
docker node update --label-add nvidia-gpu=1 "$(docker node ls -q)"
```

In `/etc/docker/daemon.json`:

```json
{
  "default-runtime": "nvidia",
  "runtimes": {
    "nvidia": {
      "path": "nvidia-container-runtime",
      "runtimeArgs": []
    }
  }
}
```

Then restart Docker. The host must have the NVIDIA driver and NVIDIA Container Toolkit installed.

CPU mode works too:

```env
AI_GPU=0
AI_USE_ML=true
AI_ML_DEVICE=
```

`AI_USE_ML=true` enables activity/audio-based rally segmentation. With `false`, the worker falls back to basic scene detection and can produce zero clips for long videos.

The AI worker exposes `/health` for liveness and `/health/ready` for database, MinIO, Kafka and consumer-thread readiness. Failed events are published to `KAFKA_DLQ_TOPIC` before being marked `FAILED`.

The AI Dockerfiles download the pinned `yolov8n.pt` model during the build, so the build host needs outbound HTTPS. The model is not copied from the repository working tree.

## Backups

Create a timestamped backup of Postgres, both MinIO buckets and the Traefik ACME volume:

```bash
make backup ENV=prod
```

Backups are written to `backups/prod/<timestamp>/` and the directory is gitignored. Copy them off the VPS; a backup on the same disk is not a backup.

Example cron entry:

```cron
15 3 * * * cd /srv/padel-infra && ./scripts/backup.sh prod >> /var/log/padel-backup.log 2>&1
```

Also store `envs/prod.env` securely outside git. Kafka data is not included in the script; keep `KAFKA_PARTITIONS`/retention settings in mind and add a Kafka-specific backup if event replay matters.

## Security checklist

- Use long random `JWT_SECRET`, database and MinIO passwords.
- Keep `envs/*.env` out of git and use `chmod 600`.
- Do not expose PostgreSQL, Kafka, MinIO console or Docker socket publicly.
- Keep only `22`, `80`, `443` open; use SSH keys.
- Pin image tags in production; avoid `latest`.
- Remove `ADMIN_BOOTSTRAP_*` from the env file after the first successful deploy.
- Put the VPS behind provider firewall/security group if available.
- Monitor disk usage; MinIO video storage grows quickly.

## CI/CD idea

Bash flow suitable for GitHub Actions or a simple SSH deploy:

```bash
docker login ghcr.io
PUSH=1 ./scripts/build.sh prod
ssh user@vps 'cd /srv/padel-infra && PULL=1 ./scripts/deploy.sh prod'
```

The image tag should be immutable, e.g. the git commit SHA. To roll back, deploy the previous `IMAGE_TAG`.

## Troubleshooting

```bash
docker stack services padel-prod
docker service ps padel-prod_core-api --no-trunc
docker service logs -f padel-prod_core-api
docker service logs -f padel-prod_traefik
```

Local:

```bash
make ps ENV=local
make logs ENV=local
docker compose --env-file envs/local.env -f docker-compose.yml -f docker-compose.local.yml config
```

Common issues:

- `core-api` restarts: check DB credentials and migration logs.
- AI produces no clips: ensure `AI_USE_ML=true`.
- Video does not play: check `MINIO_PUBLIC_ENDPOINT`, bucket public policy and MinIO CORS.
- Certificate not issued: check DNS, port 80 and `ACME_EMAIL`; use the staging server while testing.
