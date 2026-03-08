# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

PYTHON ?= python3
CC_TARGET ?= 127.0.0.1:11210
CC_REFERENCE ?=
CC_USER ?= application
CC_PASSWORD ?= hunter2
CC_BUCKET ?= default

RUN = $(PYTHON) run --target $(CC_TARGET) --user $(CC_USER) --password $(CC_PASSWORD) --bucket $(CC_BUCKET)

ifneq ($(CC_REFERENCE),)
RUN += --reference $(CC_REFERENCE)
endif

.PHONY: help check test selftest isolation protocol kv cas counters expiration differential list

help:
	@grep -E '^[a-zA-Z0-9_.-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-16s %s\n", $$1, $$2}'

check: isolation selftest ## Verify the suite before running it

selftest: ## Oracle, comparator and corpus self-tests
	$(PYTHON) -m unittest discover -s tests -v

isolation: ## Fail if the suite imports server code
	$(PYTHON) tools/check_isolation.py

test: check ## Run every case
	$(RUN)

protocol kv cas counters expiration: ## Run one suite
	$(RUN) --suite $@

differential: ## Run every case against the reference
	@test -n "$(CC_REFERENCE)" || (echo "set CC_REFERENCE=host:port" && exit 2)
	$(RUN)

list: ## Print the corpus
	$(PYTHON) run --list
