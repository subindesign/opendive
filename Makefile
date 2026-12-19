# OpenDive — developer tasks. `make ci` is the merge gate (what CI runs).

SHELL := /bin/bash
.DEFAULT_GOAL := help

export PATH := $(HOME)/.cargo/bin:$(PATH)

UV ?= uv
CARGO ?= cargo
VENV := .venv

.PHONY: help venv rebuild-core test test-rust test-python lint lint-rust lint-python fmt ci clean app

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-14s %s\n", $$1, $$2}'

venv: ## Create the venv, build the Rust extension, install dev tools (uv sync)
	$(UV) sync

rebuild-core: ## Rebuild the Rust extension in place after a change to crates/ (debug)
	$(VENV)/bin/maturin develop

test: test-rust test-python ## Every test

test-rust: ## cargo test across the workspace
	$(CARGO) test --workspace

test-python: ## pytest (offline)
	$(VENV)/bin/python -m pytest

lint: lint-rust lint-python ## Every linter, no fixes

lint-rust: ## cargo fmt check + clippy (warnings are errors)
	$(CARGO) fmt --all --check
	$(CARGO) clippy --workspace --all-targets -- -D warnings

lint-python: ## ruff check, ruff format --check, mypy strict
	$(VENV)/bin/ruff check python tests
	$(VENV)/bin/ruff format --check python tests
	$(VENV)/bin/mypy

fmt: ## Apply formatting and safe lint fixes
	$(CARGO) fmt --all
	$(VENV)/bin/ruff format python tests
	$(VENV)/bin/ruff check --fix python tests

app: ## Build the macOS app bundle (app/build/OpenDive.app)
	bash scripts/build_app.sh

ci: lint test ## The merge gate

clean: ## Remove build artefacts
	rm -rf target $(VENV) .pytest_cache .ruff_cache .mypy_cache
	find python tests -name __pycache__ -type d -prune -exec rm -rf {} +
