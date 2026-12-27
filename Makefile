SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

APP_NAME         := integration-aggregator
IMAGE_REPO       ?= ghcr.io/puttamanoj/integration-aggregator-takehome
IMAGE_TAG        ?= local
IMAGE            := $(IMAGE_REPO):$(IMAGE_TAG)

CLUSTER_NAME    ?= minikube
NAMESPACE       := integration-aggregator
RELEASE_NAME    := integration-aggregator
CHART_DIR       := deploy/helm

BAO_NAMESPACE   := openbao
BAO_RELEASE     := openbao
BAO_MOUNT       := oauthapp
BAO_DEV_TOKEN   ?= bao-local-dev-token
BAO_ADDR_IN_K8S := http://$(BAO_RELEASE).$(BAO_NAMESPACE).svc.cluster.local:8200
OAUTH_REDIRECT  ?= http://127.0.0.1:8080/callback

WORKER_COUNT    ?= 4
QUEUE_SIZE      ?= 128

.PHONY: help test vet build docker-build cluster-up bao-up app-up up down status port-forward clean

help:
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-16s %s\n", $$1, $$2}'

test: ## Run Go unit tests with race detector
	go test -race -v ./...

vet: ## Run Go vet and formatting check
	go vet ./...
	gofmt -s -w .
	@test -z "$$(gofmt -l .)" || (gofmt -d . && exit 1)

build: vet ## Build local server binary
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o bin/server ./cmd/server

docker-build:
	docker build -t $(IMAGE_REPO):$(IMAGE_TAG) .
	minikube image load $(IMAGE_REPO):$(IMAGE_TAG) -p $(CLUSTER_NAME)

cluster-up: ## Start minikube if not already running
	@if ! minikube status -p $(CLUSTER_NAME) --format='{{.Host}}' 2>/dev/null | grep -q Running; then \
		minikube start -p $(CLUSTER_NAME) --driver=docker; \
	fi
	@kubectl config use-context $(CLUSTER_NAME) >/dev/null

bao-up: cluster-up ## Install OpenBao in dev mode
	@kubectl get ns $(BAO_NAMESPACE) >/dev/null 2>&1 || kubectl create ns $(BAO_NAMESPACE)
	@helm repo list 2>/dev/null | grep -q '^openbao ' || helm repo add openbao https://openbao.github.io/openbao-helm >/dev/null
	@helm repo update >/dev/null
	@helm upgrade --install $(BAO_RELEASE) openbao/openbao \
		--namespace $(BAO_NAMESPACE) \
		--create-namespace \
		--set "injector.enabled=false" \
		--set "server.dev.enabled=true" \
		--set "server.dev.devRootToken=$(BAO_DEV_TOKEN)" \
		--wait --timeout 5m
	@kubectl wait --for=condition=Ready pod/$(BAO_RELEASE)-0 -n $(BAO_NAMESPACE) --timeout=180s

app-up: cluster-up ## Deploy integration-aggregator via Helm
	@kubectl get ns $(NAMESPACE) >/dev/null 2>&1 || kubectl create ns $(NAMESPACE)
	@kubectl create secret generic openbao-auth \
		--namespace $(NAMESPACE) \
		--from-literal=token=$(BAO_DEV_TOKEN) \
		--dry-run=client -o yaml | kubectl apply -f -
	@helm upgrade --install $(RELEASE_NAME) $(CHART_DIR) \
		--namespace $(NAMESPACE) \
		--set image.repository=$(IMAGE_REPO) \
		--set image.tag=$(IMAGE_TAG) \
		--set env.OPENBAO_ADDR=$(BAO_ADDR_IN_K8S) \
		--set env.OPENBAO_OAUTH_MOUNT=$(BAO_MOUNT) \
		--set env.OAUTH_REDIRECT_URL=$(OAUTH_REDIRECT) \
		--set env.WORKER_COUNT=$(WORKER_COUNT) \
		--set env.QUEUE_SIZE=$(QUEUE_SIZE) \
		--set existingSecretName=openbao-auth \
		--wait --timeout 5m

up: docker-build bao-up app-up ## Full local bring-up

status: ## Check pods and Helm releases
	@kubectl get pods -n $(BAO_NAMESPACE)
	@kubectl get pods -n $(NAMESPACE)
	@helm list -A

port-forward: ## Forward service port 8080 to localhost:8080
	kubectl port-forward -n $(NAMESPACE) svc/$(RELEASE_NAME) 8080:8080

down: ## Remove Helm releases and namespaces
	@helm uninstall $(RELEASE_NAME) -n $(NAMESPACE) 2>/dev/null || true
	@helm uninstall $(BAO_RELEASE) -n $(BAO_NAMESPACE) 2>/dev/null || true
	@kubectl delete ns $(NAMESPACE) --ignore-not-found --wait=false
	@kubectl delete ns $(BAO_NAMESPACE) --ignore-not-found --wait=false

clean: down ## Remove build artifacts
	rm -rf bin/