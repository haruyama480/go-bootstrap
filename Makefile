include versions.env

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

# Auto-detect host OS/arch (supports macOS and Linux on amd64/arm64)
UNAME_S := $(shell uname -s)
UNAME_M := $(shell uname -m)

ifeq ($(UNAME_S),Darwin)
DETECTED_GOOS := darwin
else ifeq ($(UNAME_S),Linux)
DETECTED_GOOS := linux
else
$(error Unsupported OS: $(UNAME_S). Only macOS (Darwin) and Linux are supported)
endif

ifeq ($(UNAME_M),arm64)
DETECTED_GOARCH := arm64
else ifeq ($(UNAME_M),aarch64)
DETECTED_GOARCH := arm64
else ifeq ($(UNAME_M),x86_64)
DETECTED_GOARCH := amd64
else ifeq ($(UNAME_M),amd64)
DETECTED_GOARCH := amd64
else
$(error Unsupported architecture: $(UNAME_M). Only amd64 and arm64 are supported)
endif

HOST_GOOS ?= $(DETECTED_GOOS)
HOST_GOARCH ?= $(DETECTED_GOARCH)
BUILD_ARCH ?= $(HOST_GOARCH)

ifeq ($(BUILD_ARCH),amd64)
BUILD_BASE_IMAGE := $(BUILD_AMD64_BASE_IMAGE)
RUNTIME_BASE_IMAGE := $(RUNTIME_AMD64_BASE_IMAGE)
else ifeq ($(BUILD_ARCH),arm64)
BUILD_BASE_IMAGE := $(BUILD_ARM64_BASE_IMAGE)
RUNTIME_BASE_IMAGE := $(RUNTIME_ARM64_BASE_IMAGE)
else
$(error Unsupported BUILD_ARCH: $(BUILD_ARCH). Must be amd64 or arm64)
endif

NO_CACHE ?= 0
STAGE ?= stage1
TARGET ?= latest
IMAGE_NAME ?= go-bootstrap
IMAGE_TAG ?= $(TARGET_VERSION)

DOCKER_BUILD_ARGS := \
	--build-arg GCC_AMD64_BASE_IMAGE=$(GCC_AMD64_BASE_IMAGE) \
	--build-arg BUILD_ARCH=$(BUILD_ARCH) \
	--build-arg BUILD_BASE_IMAGE=$(BUILD_BASE_IMAGE) \
	--build-arg RUNTIME_BASE_IMAGE=$(RUNTIME_BASE_IMAGE) \
	--build-arg HOST_GOOS=$(HOST_GOOS) \
	--build-arg HOST_GOARCH=$(HOST_GOARCH) \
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

define require_buildx
	@if ! docker buildx version >/dev/null 2>&1; then \
		echo "[ERROR] docker buildx (BuildKit) is required." >&2; \
		echo "        macOS: brew install docker-buildx && ln -sfn /opt/homebrew/opt/docker-buildx/bin/docker-buildx ~/.docker/cli-plugins/docker-buildx" >&2; \
		exit 1; \
	fi
endef

define docker_export
	$(require_buildx)
	@mkdir -p "$(2)"
	@docker buildx build \
		--network=none \
		$(DOCKER_CACHE_FLAG) \
		$(DOCKER_BUILD_ARGS) \
		--target "$(1)" \
		--output "type=local,dest=$(2)" \
		.
endef

.PHONY: help update-versions check-versions fetch pull-base bootstrap build build-docker docker-image verify all export-stage export-all-artifacts clean clean-images distclean

help:
	@echo "Current target: Go $(TARGET_VERSION) (host=$(HOST_GOOS)/$(HOST_GOARCH), docker=linux/$(BUILD_ARCH))"
	@echo ""
	@echo "Targets:"
	@echo "  make update-versions [TARGET=latest|latest-stable|1.28.0]"
	@echo "                             Regenerate versions.env from official go.dev/dl JSON"
	@echo "  make check-versions [TARGET=latest]"
	@echo "                             Check if versions.env is up to date (no changes)"
	@echo "  make fetch                 Download and SHA256-verify all Go source archives"
	@echo "  make pull-base             Pre-pull pinned Docker base images for linux/$(BUILD_ARCH)"
	@echo "  make bootstrap             Build Stage 1..6 in Docker (--network=none) -> out/bootstrap/"
	@echo "                             (pass NO_CACHE=1 for a full from-scratch rebuild)"
	@echo "  make build                 Build Go $(TARGET_VERSION) locally on $(HOST_GOOS)/$(HOST_GOARCH) (Pass 1)"
	@echo "  make build-docker          Build Go $(TARGET_VERSION) in Docker (Stage 7, linux/$(BUILD_ARCH)) -> out/docker-target/"
	@echo "  make docker-image          Build slim runnable Go image ($(IMAGE_NAME):$(IMAGE_TAG))"
	@echo "  make verify                Double-bootstrap Go $(TARGET_VERSION) + verify official distpack SHA256"
	@echo "  make all                   Run fetch -> bootstrap -> build -> verify"
	@echo "  make export-stage STAGE=stage3"
	@echo "                             Export a specific stage's tar.gz + log to out/artifacts/"
	@echo "  make export-all-artifacts  Export all Stage 1..7 tar.gz + logs to out/artifacts/"
	@echo "  make clean                 Remove out/ (keep cache/src/)"
	@echo "  make clean-images          Remove $(IMAGE_NAME):* Docker images built by this repo"
	@echo "  make distclean             Remove out/ and cache/"

update-versions:
	@./scripts/update-versions.py --target "$(TARGET)"

check-versions:
	@./scripts/update-versions.py --target "$(TARGET)" --check

fetch:
	@./scripts/fetch.sh

pull-base:
	@docker pull --platform=linux/amd64 $(GCC_AMD64_BASE_IMAGE)
	@docker pull --platform=linux/$(BUILD_ARCH) $(BUILD_BASE_IMAGE)
	@if [ "$(RUNTIME_BASE_IMAGE)" != "$(BUILD_BASE_IMAGE)" ]; then \
		docker pull --platform=linux/$(BUILD_ARCH) $(RUNTIME_BASE_IMAGE); \
	fi

bootstrap:
	$(call docker_export,export-bootstrap,out/bootstrap)

build:
	@HOST_GOOS="$(HOST_GOOS)" HOST_GOARCH="$(HOST_GOARCH)" ./scripts/verify-local.sh build

build-docker:
	$(call docker_export,export-stage7,out/docker-target)

docker-image:
	$(require_buildx)
	@docker buildx build \
		--load \
		$(DOCKER_CACHE_FLAG) \
		$(DOCKER_BUILD_ARGS) \
		--target runtime \
		-t "$(IMAGE_NAME):$(IMAGE_TAG)" \
		.

verify:
	@HOST_GOOS="$(HOST_GOOS)" HOST_GOARCH="$(HOST_GOARCH)" ./scripts/verify-local.sh verify

all: fetch bootstrap build verify

export-stage:
	$(call docker_export,export-$(STAGE),out/artifacts)

export-all-artifacts:
	$(call docker_export,export-all-artifacts,out/artifacts)

clean:
	@rm -rf out

clean-images:
	@set -euo pipefail; \
	REFS="$$(docker images --format '{{.Repository}}:{{.Tag}}' --filter "reference=$(IMAGE_NAME):*" --filter "reference=go-bootstrap-tmp:*" | grep -v ':<none>$$' | sort -u || true)"; \
	if [ -z "$$REFS" ]; then \
		echo "[INFO] No $(IMAGE_NAME) Docker images to remove."; \
	else \
		echo "$$REFS" | xargs docker rmi; \
	fi

distclean:
	@rm -rf out cache
