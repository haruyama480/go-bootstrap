include versions.env

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

NO_CACHE ?= 0
STAGE ?= stage1
TARGET ?= latest

DOCKER_BUILD_ARGS := \
	--build-arg AMD64_BASE_IMAGE=$(AMD64_BASE_IMAGE) \
	--build-arg ARM64_BASE_IMAGE=$(ARM64_BASE_IMAGE) \
	--build-arg GO14_TARBALL=$(GO14_TARBALL) \
	--build-arg GO14_SHA256=$(GO14_SHA256) \
	--build-arg GO117_TARBALL=$(GO117_TARBALL) \
	--build-arg GO117_SHA256=$(GO117_SHA256) \
	--build-arg GO120_TARBALL=$(GO120_TARBALL) \
	--build-arg GO120_SHA256=$(GO120_SHA256) \
	--build-arg GO122_TARBALL=$(GO122_TARBALL) \
	--build-arg GO122_SHA256=$(GO122_SHA256) \
	--build-arg GO124_TARBALL=$(GO124_TARBALL) \
	--build-arg GO124_SHA256=$(GO124_SHA256) \
	--build-arg GO126_TARBALL=$(GO126_TARBALL) \
	--build-arg GO126_SHA256=$(GO126_SHA256) \
	--build-arg TARGET_TARBALL=$(TARGET_TARBALL) \
	--build-arg TARGET_SHA256=$(TARGET_SHA256)

ifeq ($(NO_CACHE),1)
DOCKER_CACHE_FLAG := --no-cache
else
DOCKER_CACHE_FLAG :=
endif

# Helper: run docker buildx (preferred) or fallback to legacy docker build + docker cp
define docker_export
	@mkdir -p "$(2)"
	@if docker buildx version >/dev/null 2>&1; then \
		docker buildx build \
			--network=none \
			$(DOCKER_CACHE_FLAG) \
			$(DOCKER_BUILD_ARGS) \
			--target "$(1)" \
			--output "type=local,dest=$(2)" \
			. ; \
	else \
		echo "[INFO] docker buildx not found; using legacy docker build + docker cp"; \
		if [ "$(1)" != "export-bootstrap" ]; then \
			echo "[WARN] Legacy docker build does not share stage cache across targets or skip earlier targets."; \
			echo "[WARN] Install docker-buildx (BuildKit) for fast side-target exports."; \
		fi; \
		TAG="go-bootstrap-tmp:$(1)"; \
		docker build \
			--network=none \
			$(DOCKER_CACHE_FLAG) \
			$(DOCKER_BUILD_ARGS) \
			--target "$(1)" \
			-t "$$TAG" \
			. ; \
		CID="$$(docker create "$$TAG" /nonexistent)"; \
		trap 'docker rm -f "$$CID" >/dev/null 2>&1 || true' EXIT; \
		docker cp "$$CID":/. "$(2)/"; \
		rm -rf "$(2)/dev" "$(2)/etc" "$(2)/proc" "$(2)/sys"; \
		docker rm -f "$$CID" >/dev/null 2>&1; \
	fi
endef

.PHONY: help update-versions check-versions fetch pull-base bootstrap build build-docker verify all export-logs export-stage export-all-artifacts clean distclean

help:
	@echo "Current target: Go $(TARGET_VERSION)"
	@echo ""
	@echo "Targets:"
	@echo "  make update-versions [TARGET=latest|latest-stable|1.28.0]"
	@echo "                             Regenerate versions.env from official go.dev/dl JSON"
	@echo "  make check-versions [TARGET=latest]"
	@echo "                             Check if versions.env is up to date (no changes)"
	@echo "  make fetch                 Download and SHA256-verify all Go source archives"
	@echo "  make pull-base             Pre-pull pinned Docker base images"
	@echo "  make bootstrap             Build Stage 1..6 in Docker (--network=none) -> out/bootstrap/"
	@echo "                             (pass NO_CACHE=1 for a full from-scratch rebuild)"
	@echo "  make build                 Build Go $(TARGET_VERSION) locally on darwin/arm64 (Pass 1)"
	@echo "  make build-docker          Build Go $(TARGET_VERSION) in Docker (Stage 7, linux/arm64) -> out/docker-target/"
	@echo "  make verify                Double-bootstrap Go $(TARGET_VERSION) + verify official distpack SHA256"
	@echo "  make all                   Run fetch -> bootstrap -> build -> verify"
	@echo "  make export-logs           Export Stage 1..7 build logs to out/logs/"
	@echo "  make export-stage STAGE=stage3"
	@echo "                             Export a specific stage's tar.gz + log to out/artifacts/"
	@echo "  make export-all-artifacts  Export all Stage 1..7 tar.gz + logs to out/artifacts/"
	@echo "  make clean                 Remove out/ (keep cache/src/)"
	@echo "  make distclean             Remove out/ and cache/"

update-versions:
	@./scripts/update-versions.py --target "$(TARGET)"

check-versions:
	@./scripts/update-versions.py --target "$(TARGET)" --check

fetch:
	@./scripts/fetch.sh

pull-base:
	@docker pull --platform=linux/amd64 $(AMD64_BASE_IMAGE)
	@docker pull --platform=linux/arm64 $(ARM64_BASE_IMAGE)

bootstrap:
	$(call docker_export,export-bootstrap,out/bootstrap)

build:
	@./scripts/verify-local.sh build

build-docker:
	$(call docker_export,export-stage7,out/docker-target)

verify:
	@./scripts/verify-local.sh verify

all: fetch bootstrap build verify

export-logs:
	$(call docker_export,export-logs,out/logs)

export-stage:
	$(call docker_export,export-$(STAGE),out/artifacts)

export-all-artifacts:
	$(call docker_export,export-all-artifacts,out/artifacts)

clean:
	@rm -rf out

distclean:
	@rm -rf out cache
