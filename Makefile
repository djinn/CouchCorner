# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

SHELL := /bin/bash
DATABASE_URL ?= postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner
KV_TARGET ?= 127.0.0.1:11210
QUERY_TARGET ?= http://127.0.0.1:8093
CONFORMANCE_PYTHON ?= python3
CC_REFERENCE ?=

CONFORMANCE = cd conformance && $(CONFORMANCE_PYTHON) run --target $(KV_TARGET) --user $${CC_CONFORMANCE_USER:-application} \
              --password $${CC_CONFORMANCE_PASSWORD:-hunter2} --bucket $${CC_CONFORMANCE_BUCKET:-default}
ifneq ($(CC_REFERENCE),)
CONFORMANCE := $(CONFORMANCE) --reference $(CC_REFERENCE)
endif

.PHONY: help deps compile format check-format test test-unit test-integration test-conformance \
        test-protocol test-kv test-cas test-counters test-expiration test-differential \
        workload migration-rehearsal deployment-rehearsal check-sslmode images image-smoke \
        conformance-verify conformance-selftest migrate seed dev-kv run sbom release clean

help:
	@grep -E '^[a-zA-Z0-9_.-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-22s %s\n", $$1, $$2}'

deps: ## Fetch and compile dependencies
	mix deps.get
	mix compile

compile: ## Compile the umbrella
	mix compile

format: ## Format the tree
	mix format

check-format: ## Fail if formatting differs
	mix format --check-formatted

test: test-unit ## Run the default (non-integration) suite

test-unit: ## Unit and property tests, no database required
	mix test --exclude integration

test-integration: ## Tests that need DATABASE_URL
	DATABASE_URL=$(DATABASE_URL) mix test --only integration

migrate: ## Apply storage schema
	DATABASE_URL=$(DATABASE_URL) mix cc.migrate

seed: ## Create the default bucket, scope, collection and application user
	DATABASE_URL=$(DATABASE_URL) mix cc.seed

dev-kv: ## Start a local plaintext KV endpoint on port 11210
	DATABASE_URL=$(DATABASE_URL) CC_ALLOW_PLAINTEXT=1 mix run scripts/kv_server.exs

run: ## Start the gateway in the foreground
	DATABASE_URL=$(DATABASE_URL) iex -S mix run --no-halt

workload: ## Run the synthetic application workload against a running server
	python3 scripts/synthetic_workload.py

migration-rehearsal: ## Export, re-import and verify a collection end to end
	DATABASE_URL=$(DATABASE_URL) mix run scripts/migration_rehearsal.exs

deployment-rehearsal: ## Start two gateways against one database and prove the deployment works
	./scripts/deployment_rehearsal.sh

check-sslmode: ## Show what each sslmode does against the local PostgreSQL
	./scripts/check_sslmode.sh

IMAGE_TAG ?= $(shell sed -n 's/^  @version "\(.*\)"/\1/p' mix.exs | head -1)

images: ## Build the gateway, PostgreSQL and all-in-one images with podman
	podman build --network=host --format docker -f deployment/docker/Dockerfile          -t couchcorner:$(IMAGE_TAG)          .
	podman build --network=host --format docker -f deployment/docker/postgres.Dockerfile  -t couchcorner-postgres:$(IMAGE_TAG)  .
	podman build --network=host --format docker -f deployment/docker/allinone.Dockerfile  -t couchcorner-allinone:$(IMAGE_TAG)  .

image-smoke: ## Start the built images and prove they serve a client
	./deployment/docker/smoke-test.sh allinone couchcorner-allinone:$(IMAGE_TAG)
	./deployment/docker/smoke-test.sh gateway couchcorner:$(IMAGE_TAG) couchcorner-postgres:$(IMAGE_TAG)

test-conformance: conformance-verify conformance-selftest ## Run every conformance suite against KV_TARGET
	$(CONFORMANCE)

test-protocol: ## Run the protocol conformance suite
	$(CONFORMANCE) --suite protocol

test-kv: ## Run the KV conformance suite
	$(CONFORMANCE) --suite kv

test-cas: ## Run the CAS conformance suite
	$(CONFORMANCE) --suite cas

test-counters: ## Run the counter conformance suite
	$(CONFORMANCE) --suite counters

test-expiration: ## Run the expiration conformance suite
	$(CONFORMANCE) --suite expiration

test-differential: ## Compare KV_TARGET against CC_REFERENCE
	@test -n "$(CC_REFERENCE)" || (echo "set CC_REFERENCE=host:port" && exit 2)
	$(CONFORMANCE)

conformance-verify: ## Check that the conformance tree imports no server code
	$(CONFORMANCE_PYTHON) conformance/tools/check_isolation.py

conformance-selftest: ## Test the conformance oracle, comparator and corpus
	cd conformance && $(CONFORMANCE_PYTHON) -m unittest discover -s tests

sbom: ## Write a dependency inventory
	mix deps.tree > reports/dependencies.txt

release: ## Build a production release
	MIX_ENV=prod mix release --overwrite

clean:
	rm -rf _build deps
