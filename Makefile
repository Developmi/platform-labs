include tools/versions.mk

SHELL       := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c

TOOLS := $(CURDIR)/tools/bin
UV    := $(TOOLS)/uv run --locked
LAB   := labs/01-k3s-hardened
DATE  ?= $(shell date +%Y-%m-%d)
RESULTS_DIR := $(LAB)/results/$(DATE)
PREFLIGHT_MODE ?= up

export UV_VERSION TOFU_VERSION KUBECTL_VERSION K6_VERSION KUBECONFORM_VERSION
export KUBELINTER_VERSION SHELLCHECK_VERSION ACTIONLINT_VERSION ZIZMOR_VERSION JQ_VERSION
export UV_SHA256_LINUX_AMD64 UV_SHA256_LINUX_ARM64
export TOFU_SHA256_LINUX_AMD64 TOFU_SHA256_LINUX_ARM64
export KUBECTL_SHA256_LINUX_AMD64 KUBECTL_SHA256_LINUX_ARM64
export K6_SHA256_LINUX_AMD64 K6_SHA256_LINUX_ARM64
export KUBECONFORM_SHA256_LINUX_AMD64 KUBECONFORM_SHA256_LINUX_ARM64
export KUBELINTER_SHA256_LINUX_AMD64 KUBELINTER_SHA256_LINUX_ARM64
export SHELLCHECK_SHA256_LINUX_AMD64 SHELLCHECK_SHA256_LINUX_ARM64
export ACTIONLINT_SHA256_LINUX_AMD64 ACTIONLINT_SHA256_LINUX_ARM64
export ZIZMOR_SHA256_LINUX_AMD64 ZIZMOR_SHA256_LINUX_ARM64
export JQ_SHA256_LINUX_AMD64 JQ_SHA256_LINUX_ARM64

.DEFAULT_GOAL := help

.PHONY: help deps-ci deps preflight up verify bench-calibrate bench chaos down lint

help:
	@echo "platform-labs — Lab 01 (k3s-hardened + caddy-waf)"
	@echo ""
	@echo "  make deps-ci     Install pinned tools, uv env, hardened + collections, and caddy-waf manifests"
	@echo "  make deps        Run deps-ci plus VM base image, k3s, kube-bench, and sos-animales"
	@echo "  make preflight   Run host OOM & libvirt/Docker preflight checks"
	@echo "  make up          Provision VMs, harden, install k3s, and deploy workloads"
	@echo "  make verify      Run Stage 3 functional & security verification checks"
	@echo "  make bench       Run k6 benchmark suite"
	@echo "  make chaos       Run chaos experiments under load"
	@echo "  make down        Destroy VMs, network, and pool volumes (keeps results/)"
	@echo "  make lint        Run all local CI linters"

deps-ci:
	@./tools/install.sh
	@$(TOOLS)/uv sync --locked
	@mkdir -p vendor
	@if [ ! -d vendor/hardened/.git ]; then \
		git clone --depth 1 --branch "$(HARDENED_REF)" "$(HARDENED_REPO)" vendor/hardened; \
	else \
		git -C vendor/hardened fetch --depth 1 origin tag "$(HARDENED_REF)"; \
		git -C vendor/hardened checkout --detach "$(HARDENED_REF)"; \
	fi
	@actual_sha=$$(git -C vendor/hardened rev-parse HEAD); \
	if [ "$$actual_sha" != "$(HARDENED_COMMIT)" ]; then \
		echo "ERROR: vendor/hardened commit mismatch: got $$actual_sha, expected $(HARDENED_COMMIT)" >&2; \
		exit 1; \
	fi
	@echo "vendor/hardened OK ($(HARDENED_REF) @ $(HARDENED_COMMIT))"
	@mkdir -p vendor/ansible_collections
	@$(UV) ansible-galaxy collection install -r vendor/hardened/requirements.yml -p vendor/ansible_collections
	@if [ ! -d vendor/caddy-waf/.git ]; then \
		git clone "$(CADDY_WAF_REPO)" vendor/caddy-waf; \
	fi
	@git -C vendor/caddy-waf fetch --all --tags --quiet
	@git -C vendor/caddy-waf checkout --detach "$(CADDY_WAF_REF)"
	@echo "vendor/caddy-waf OK ($$(git -C vendor/caddy-waf rev-parse --short HEAD))"

deps: deps-ci
	@mkdir -p vendor/images
	@if [ ! -f vendor/images/debian-12-genericcloud-amd64.qcow2 ]; then \
		echo "Downloading Debian 12 genericcloud image..."; \
		curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "$(DEBIAN12_IMAGE_URL)" -o vendor/images/debian-12-genericcloud-amd64.qcow2.tmp; \
		echo "$(DEBIAN12_IMAGE_SHA512)  vendor/images/debian-12-genericcloud-amd64.qcow2.tmp" | sha512sum -c -; \
		mv vendor/images/debian-12-genericcloud-amd64.qcow2.tmp vendor/images/debian-12-genericcloud-amd64.qcow2; \
	else \
		echo "$(DEBIAN12_IMAGE_SHA512)  vendor/images/debian-12-genericcloud-amd64.qcow2" | sha512sum -c -; \
	fi
	@mkdir -p vendor/k3s
	@k3s_url_ver=$$(printf '%s' "$(K3S_VERSION)" | sed 's/+/%2B/g'); \
	if [ ! -f vendor/k3s/k3s ]; then \
		echo "Downloading k3s $(K3S_VERSION)..."; \
		curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "https://github.com/k3s-io/k3s/releases/download/$${k3s_url_ver}/k3s" -o vendor/k3s/k3s.tmp; \
		echo "$(K3S_BIN_SHA256_AMD64)  vendor/k3s/k3s.tmp" | sha256sum -c -; \
		chmod +x vendor/k3s/k3s.tmp; \
		mv vendor/k3s/k3s.tmp vendor/k3s/k3s; \
	else \
		echo "$(K3S_BIN_SHA256_AMD64)  vendor/k3s/k3s" | sha256sum -c -; \
	fi; \
	if [ ! -f vendor/k3s/install.sh ]; then \
		echo "Downloading k3s install.sh ($(K3S_VERSION))..."; \
		curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "https://raw.githubusercontent.com/k3s-io/k3s/$${k3s_url_ver}/install.sh" -o vendor/k3s/install.sh.tmp; \
		echo "$(K3S_INSTALL_SH_SHA256)  vendor/k3s/install.sh.tmp" | sha256sum -c -; \
		chmod +x vendor/k3s/install.sh.tmp; \
		mv vendor/k3s/install.sh.tmp vendor/k3s/install.sh; \
	else \
		echo "$(K3S_INSTALL_SH_SHA256)  vendor/k3s/install.sh" | sha256sum -c -; \
	fi
	@mkdir -p vendor/kube-bench
	@kb_ver=$(patsubst v%,%,$(KUBE_BENCH_VERSION)); \
	if [ ! -f vendor/kube-bench/kube-bench_linux_amd64.tar.gz ]; then \
		echo "Downloading kube-bench $(KUBE_BENCH_VERSION)..."; \
		curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors "https://github.com/aquasecurity/kube-bench/releases/download/$(KUBE_BENCH_VERSION)/kube-bench_$${kb_ver}_linux_amd64.tar.gz" -o vendor/kube-bench/kube-bench_linux_amd64.tar.gz.tmp; \
		echo "$(KUBE_BENCH_TAR_SHA256_AMD64)  vendor/kube-bench/kube-bench_linux_amd64.tar.gz.tmp" | sha256sum -c -; \
		mv vendor/kube-bench/kube-bench_linux_amd64.tar.gz.tmp vendor/kube-bench/kube-bench_linux_amd64.tar.gz; \
	else \
		echo "$(KUBE_BENCH_TAR_SHA256_AMD64)  vendor/kube-bench/kube-bench_linux_amd64.tar.gz" | sha256sum -c -; \
	fi
	@if [ ! -d vendor/sos-animales/.git ]; then \
		git clone --depth 1 --branch "$(SOS_ANIMALES_REF)" "$(SOS_ANIMALES_REPO)" vendor/sos-animales; \
	else \
		git -C vendor/sos-animales fetch --depth 1 origin tag "$(SOS_ANIMALES_REF)"; \
		git -C vendor/sos-animales checkout --detach "$(SOS_ANIMALES_REF)"; \
	fi
	@actual_sos=$$(git -C vendor/sos-animales rev-parse --short HEAD); \
	if [[ "$$actual_sos" != $(SOS_ANIMALES_COMMIT_PREFIX)* ]]; then \
		echo "ERROR: vendor/sos-animales commit mismatch: got $$actual_sos, expected $(SOS_ANIMALES_COMMIT_PREFIX)*" >&2; \
		exit 1; \
	fi; \
	echo "vendor/sos-animales OK ($(SOS_ANIMALES_REF) @ $$actual_sos)"

preflight:
	@$(LAB)/scripts/preflight.sh --mode "$(PREFLIGHT_MODE)"

up:
	@$(LAB)/scripts/preflight.sh --mode up --env-file "$(RESULTS_DIR)/env.txt"
	@RAW_DIR="$(CURDIR)/$(RESULTS_DIR)/raw" ENV_FILE="$(CURDIR)/$(RESULTS_DIR)/env.txt" $(LAB)/scripts/run_with_watchdog.sh --raw-dir "$(RESULTS_DIR)/raw" --summary "$(RESULTS_DIR)/summary.json" -- $(LAB)/scripts/up.sh

verify:
	@RAW_DIR="$(CURDIR)/$(RESULTS_DIR)/raw" $(LAB)/scripts/verify.sh

bench-calibrate:
	@$(LAB)/scripts/preflight.sh --mode bench --env-file "$(RESULTS_DIR)/env.txt"
	@RAW_DIR="$(CURDIR)/$(RESULTS_DIR)/raw" ENV_FILE="$(CURDIR)/$(RESULTS_DIR)/env.txt" $(LAB)/scripts/run_with_watchdog.sh --raw-dir "$(RESULTS_DIR)/raw" --summary "$(RESULTS_DIR)/summary.json" -- $(LAB)/scripts/bench.sh --mode calibrate

bench:
	@$(LAB)/scripts/preflight.sh --mode bench --env-file "$(RESULTS_DIR)/env.txt"
	@RAW_DIR="$(CURDIR)/$(RESULTS_DIR)/raw" ENV_FILE="$(CURDIR)/$(RESULTS_DIR)/env.txt" $(LAB)/scripts/run_with_watchdog.sh --raw-dir "$(RESULTS_DIR)/raw" --summary "$(RESULTS_DIR)/summary.json" -- $(LAB)/scripts/bench.sh --mode run

chaos:
	@$(LAB)/scripts/preflight.sh --mode chaos --env-file "$(RESULTS_DIR)/env.txt"
	@RAW_DIR="$(CURDIR)/$(RESULTS_DIR)/raw" $(LAB)/scripts/run_with_watchdog.sh --raw-dir "$(RESULTS_DIR)/raw" --summary "$(RESULTS_DIR)/summary.json" -- $(LAB)/scripts/chaos.sh

down:
	@$(LAB)/scripts/down.sh

lint:
	@$(TOOLS)/tofu -chdir=$(LAB)/infra/local fmt -check -recursive
	@$(TOOLS)/tofu -chdir=$(LAB)/infra/local init -backend=false -input=false >/dev/null
	@$(TOOLS)/tofu -chdir=$(LAB)/infra/local validate
	@$(TOOLS)/shellcheck $(LAB)/scripts/*.sh tools/install.sh
	@$(UV) yamllint -s .
	@if find $(LAB)/ansible -name '*.yml' -o -name '*.yaml' 2>/dev/null | grep -q .; then \
		$(UV) ansible-lint $(LAB)/ansible; \
	fi
	@if find $(LAB)/k8s -name '*.yml' -o -name '*.yaml' 2>/dev/null | grep -q .; then \
		$(TOOLS)/kubectl kustomize --load-restrictor=LoadRestrictionsNone $(LAB)/k8s/caddy-waf | $(TOOLS)/kubeconform -strict -summary -; \
		$(TOOLS)/kubectl kustomize --load-restrictor=LoadRestrictionsNone $(LAB)/k8s/caddy-waf | $(TOOLS)/kube-linter lint -; \
		$(TOOLS)/kubeconform -strict -summary $(LAB)/k8s/sos-animales/*.yaml $(LAB)/k8s/bench-scenario-a/*.yaml; \
		$(TOOLS)/kube-linter lint $(LAB)/k8s/sos-animales/*.yaml $(LAB)/k8s/bench-scenario-a/*.yaml; \
	fi
	@$(TOOLS)/actionlint
	@$(TOOLS)/zizmor .github/workflows
