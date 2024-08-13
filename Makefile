SHELL := /bin/bash
DATABASE_URL ?= postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner
TARGET ?= http://127.0.0.1:8091

.PHONY: help deps compile format check-format test test-unit test-integration test-conformance \
        migrate seed run conformance-verify sbom release clean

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

run: ## Start the gateway in the foreground
	DATABASE_URL=$(DATABASE_URL) iex -S mix run --no-halt

test-conformance: ## Run the independent conformance suites against TARGET
	cd conformance && ./run --target $(TARGET)

conformance-verify: ## Check that the conformance tree imports no server code
	python3 conformance/tools/check_isolation.py

sbom: ## Write a dependency inventory
	mix deps.tree > reports/dependencies.txt

release: ## Build a production release
	MIX_ENV=prod mix release --overwrite

clean:
	rm -rf _build deps
