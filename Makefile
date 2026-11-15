ENV ?= local
ENV_FILE := envs/$(ENV).env
COMPOSE := docker compose --env-file $(ENV_FILE) -p padel-$(ENV)

.PHONY: help env up down restart logs ps build build-local deploy init config backup clean

help:
	@echo "make env ENV=local|dev|prod   - copy env example"
	@echo "make up ENV=local            - start local development stack"
	@echo "make deploy ENV=dev|prod     - deploy Swarm stack"
	@echo "make down ENV=local|dev|prod - stop stack"
	@echo "make build ENV=dev|prod      - build production images"
	@echo "make build-local             - rebuild local images"
	@echo "make logs ENV=local          - follow local logs"
	@echo "make config ENV=dev|prod     - render compose config"
	@echo "make backup ENV=dev|prod     - backup postgres, minio and ACME"

env:
	@test -f $(ENV_FILE) || cp envs/$(ENV).env.example $(ENV_FILE)
	@echo "env file: $(ENV_FILE)"

up: env
	./scripts/deploy.sh $(ENV)

deploy: env
	./scripts/deploy.sh $(ENV)

down: env
	@set -a; . "$(ENV_FILE)"; set +a; \
	if [ "$(ENV)" = "local" ]; then \
		$(COMPOSE) -f docker-compose.yml -f docker-compose.local.yml down --remove-orphans; \
	else \
		docker stack rm "$${STACK_NAME:-padel-$(ENV)}"; \
	fi

restart: down up

logs: env
	@set -a; . "$(ENV_FILE)"; set +a; \
	if [ "$(ENV)" = "local" ]; then \
		$(COMPOSE) -f docker-compose.yml -f docker-compose.local.yml logs -f --tail=200; \
	else \
		docker stack services "$${STACK_NAME:-padel-$(ENV)}"; \
	fi

ps: env
	@set -a; . "$(ENV_FILE)"; set +a; \
	if [ "$(ENV)" = "local" ]; then \
		$(COMPOSE) -f docker-compose.yml -f docker-compose.local.yml ps; \
	else \
		docker stack services "$${STACK_NAME:-padel-$(ENV)}"; \
	fi

build: env
	./scripts/build.sh $(ENV)

build-local: env
	$(COMPOSE) -f docker-compose.yml -f docker-compose.local.yml build

init:
	./scripts/init-minio.sh $(ENV_FILE)
	./scripts/init-kafka.sh $(ENV_FILE)

backup: env
	./scripts/backup.sh $(ENV)

config: env
	@if [ "$(ENV)" = "local" ]; then \
		$(COMPOSE) -f docker-compose.yml -f docker-compose.local.yml config; \
	else \
		$(COMPOSE) -f docker-compose.yml -f docker-compose.swarm.yml config; \
	fi

clean:
	@echo "refusing to delete volumes automatically; remove them manually if needed"
