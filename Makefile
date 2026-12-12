SHELL := /bin/bash
APP_VERSION ?= 1.0.0
IMAGE ?= devops-task-app:$(APP_VERSION)

.DEFAULT_GOAL := help
.PHONY: help venv lint test build run up monitoring down logs traffic errors health kind-up k8s-demo kind-down tf-fmt

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-12s\033[0m %s\n",$$1,$$2}'

venv: ## Create .venv with dev dependencies
	python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt

lint: ## ruff lint + format check
	ruff check . && ruff format --check .

test: ## Unit tests with coverage
	pytest

build: ## Build the container image
	docker build --build-arg APP_VERSION=$(APP_VERSION) -t $(IMAGE) .
	@docker image ls $(IMAGE) --format 'Image size: {{.Size}}'

up: ## Run the app only (http://localhost:8080)
	docker compose up -d --build

monitoring: ## Run app + full observability stack (Grafana http://localhost:3000)
	docker compose --profile monitoring up -d --build

down: ## Stop everything (keeps volumes)
	docker compose --profile monitoring down

logs: ## Follow app logs
	docker compose logs -f app

traffic: ## Generate normal traffic for 60s
	@end=$$((SECONDS+60)); while [ $$SECONDS -lt $$end ]; do curl -s -o /dev/null localhost:8080/; sleep 0.1; done

errors: ## Generate an error spike for 60s (needs ENABLE_DEBUG_ENDPOINTS=true)
	@end=$$((SECONDS+60)); while [ $$SECONDS -lt $$end ]; do curl -s -o /dev/null localhost:8080/debug/error; curl -s -o /dev/null localhost:8080/; sleep 0.1; done

health: ## Run the health script
	./scripts/system_health.sh

kind-up: ## Create kind cluster + deploy app
	./scripts/kind-up.sh

k8s-demo: ## Zero-downtime rolling update + rollback demo
	./scripts/k8s-rollout-demo.sh

kind-down: ## Delete the kind cluster
	kind delete cluster --name devops-task

tf-fmt: ## Format all Terraform code
	terraform fmt -recursive terraform
