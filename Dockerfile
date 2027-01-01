# syntax=docker/dockerfile:1
# check=skip=FromPlatformFlagConstDisallowed
# Requires Docker BuildKit (docker buildx) for DAG lazy evaluation,
# `RUN --network=none`, cross-stage caching, and `--output type=local`.

ARG GCC_AMD64_BASE_IMAGE=gcc:8.5
ARG BUILD_ARCH=arm64
ARG BUILD_BASE_IMAGE=debian:bookworm-slim
ARG RUNTIME_BASE_IMAGE=debian:bookworm-slim

ARG GO14_TARBALL
ARG GO14_SHA256
ARG GO117_TARBALL
ARG GO117_SHA256
ARG GO120_TARBALL
ARG GO120_SHA256
ARG GO122_TARBALL
ARG GO122_SHA256
ARG GO124_TARBALL
ARG GO124_SHA256
ARG GO126_TARBALL
ARG GO126_SHA256
ARG TARGET_VERSION
ARG TARGET_TARBALL
ARG TARGET_SHA256
ARG TARGET_OFFICIAL_TARBALL
ARG TARGET_OFFICIAL_SHA256

# =============================================================================
# Stage 1: C compiler -> Go 1.4 (linux/amd64)
# =============================================================================
FROM --platform=linux/amd64 ${GCC_AMD64_BASE_IMAGE} AS stage1-go14
ARG GO14_TARBALL
ARG GO14_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 TZ=UTC LC_ALL=C

COPY cache/src/${GO14_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO14_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version

# =============================================================================
# Stage 2: Go 1.4 -> Go 1.17.x (linux/amd64 + linux/${BUILD_ARCH} target)
# =============================================================================
FROM --platform=linux/amd64 ${GCC_AMD64_BASE_IMAGE} AS stage2-go117
ARG GO117_TARBALL
ARG GO117_SHA256
ARG BUILD_ARCH
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C
# asyncpreemptoff=1 avoids intermittent SIGSEGV under Rosetta 2 / QEMU x86_64 emulation on arm64 hosts.
ENV GODEBUG=asyncpreemptoff=1

COPY --from=stage1-go14 /out/go /bootstrap
COPY cache/src/${GO117_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO117_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap GOOS=linux GOARCH=${BUILD_ARCH} ./make.bash) 2>&1 | tee /out/build.log && \
    rm -rf /bootstrap /root/.cache

# Promote linux/${BUILD_ARCH} Go 1.17.x bootstrap tree for native Stage 3+
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage2-bootstrap
ARG BUILD_ARCH
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

COPY --from=stage2-go117 /out/go /out/go
RUN --network=none if [ "${BUILD_ARCH}" != "amd64" ]; then \
      rm -rf /out/go/bin/go /out/go/bin/gofmt; \
      mv "/out/go/bin/linux_${BUILD_ARCH}/"* /out/go/bin/; \
      rmdir "/out/go/bin/linux_${BUILD_ARCH}"; \
      rm -rf /out/go/pkg/linux_amd64 /out/go/pkg/tool/linux_amd64; \
    fi && \
    rm -rf /out/go/pkg/bootstrap /out/go/pkg/obj && \
    /out/go/bin/go version

# =============================================================================
# Stage 3: Go 1.17.x -> Go 1.20.x (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage3-go120
ARG GO120_TARBALL
ARG GO120_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage2-bootstrap /out/go /bootstrap
COPY cache/src/${GO120_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO120_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap /out/go/pkg/bootstrap /out/go/pkg/obj /out/go/src/cmd/dist/dist /out/go/VERSION.cache /root/.cache

# =============================================================================
# Stage 4: Go 1.20.x -> Go 1.22.x (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage4-go122
ARG GO122_TARBALL
ARG GO122_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage3-go120 /out/go /bootstrap
COPY cache/src/${GO122_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO122_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap /out/go/pkg/bootstrap /out/go/pkg/obj /out/go/src/cmd/dist/dist /out/go/VERSION.cache /root/.cache

# =============================================================================
# Stage 5: Go 1.22.x -> Go 1.24.x (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage5-go124
ARG GO124_TARBALL
ARG GO124_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage4-go122 /out/go /bootstrap
COPY cache/src/${GO124_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO124_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap /out/go/pkg/bootstrap /out/go/pkg/obj /out/go/src/cmd/dist/dist /out/go/VERSION.cache /root/.cache

# =============================================================================
# Stage 6: Go 1.24.x -> Go 1.26.x (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage6-go126
ARG GO126_TARBALL
ARG GO126_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage5-go124 /out/go /bootstrap
COPY cache/src/${GO126_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${GO126_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap /out/go/pkg/bootstrap /out/go/pkg/obj /out/go/src/cmd/dist/dist /out/go/VERSION.cache /root/.cache

# =============================================================================
# Stage 7: Go 1.26.x -> Target Go (native linux/${BUILD_ARCH}, Pass 1)
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage7-target
ARG TARGET_TARBALL
ARG TARGET_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
# Leave CGO_ENABLED unset so the built Go toolchain follows official behavior
# (automatically enables cgo when a C compiler is present in the runtime image).
ENV GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage6-go126 /out/go /bootstrap
COPY cache/src/${TARGET_TARBALL} /tmp/src.tar.gz
RUN --network=none mkdir -p /out && \
    echo "${TARGET_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap /out/go/pkg/bootstrap /out/go/pkg/obj /out/go/src/cmd/dist/dist /out/go/VERSION.cache /root/.cache

# =============================================================================
# Verify: Double-bootstrap (Pass 1 vs Pass 2) + Official distpack SHA256 Match
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS verify
ARG BUILD_ARCH
ARG TARGET_VERSION
ARG TARGET_TARBALL
ARG TARGET_SHA256
ARG TARGET_OFFICIAL_TARBALL
ARG TARGET_OFFICIAL_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage7-target /out/go /bootstrap
COPY cache/src/${TARGET_TARBALL} /tmp/src.tar.gz
RUN --network=none <<'EOF'
mkdir -p /out /verify-out /tmp/distpack-work
echo "${TARGET_SHA256}  /tmp/src.tar.gz" | sha256sum -c -

# Check 1: Pass 2 rebuild in the exact same path (/out/go) using Pass 1 (/bootstrap)
tar -xzf /tmp/src.tar.gz -C /out
(cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /verify-out/verify-pass2.log

hash_toolchain() {
  (cd "$1" && { echo "bin/go"; echo "bin/gofmt"; find pkg/tool -type f | sort; } | xargs sha256sum) > "$2"
}
hash_toolchain /bootstrap /verify-out/pass1.sha256
hash_toolchain /out/go /verify-out/pass2.sha256

DOUBLE_OK=0
if diff -u /verify-out/pass1.sha256 /verify-out/pass2.sha256; then
  DOUBLE_OK=1
fi

# Check 2: Reproduce official Go binary archive via `make.bash -distpack`
tar -xzf /tmp/src.tar.gz -C /tmp/distpack-work
(
  cd /tmp/distpack-work/go/src
  env -i \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    HOME="/tmp" \
    GOTOOLCHAIN=local \
    GOPROXY=off \
    GOSUMDB=off \
    GOOS=linux \
    GOARCH="${BUILD_ARCH}" \
    GOROOT_BOOTSTRAP=/out/go \
    ./make.bash -distpack
) 2>&1 | tee /verify-out/verify-distpack.log

ACTUAL_OFFICIAL_SHA256="$(sha256sum "/tmp/distpack-work/go/pkg/distpack/${TARGET_OFFICIAL_TARBALL}" | awk '{print $1}')"
ACTUAL_SRC_SHA256="$(sha256sum "/tmp/distpack-work/go/pkg/distpack/${TARGET_TARBALL}" | awk '{print $1}')"

OFFICIAL_OK=0
if [[ "${ACTUAL_OFFICIAL_SHA256}" == "${TARGET_OFFICIAL_SHA256}" && "${ACTUAL_SRC_SHA256}" == "${TARGET_SHA256}" ]]; then
  OFFICIAL_OK=1
fi

{
  echo "Go ${TARGET_VERSION} Reproducible Bootstrap Verification Report"
  echo "Date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Environment: Docker linux/${BUILD_ARCH} (--network=none)"
  echo "Source: ${TARGET_TARBALL} (sha256=${TARGET_SHA256})"
  echo "Pass 1 version: $(/bootstrap/bin/go version)"
  echo "Pass 2 version: $(/out/go/bin/go version)"
  echo ""
  echo "=== Check 1: Double-Bootstrap (Pass 1 vs Pass 2) ==="
  if [[ "${DOUBLE_OK}" == "1" ]]; then
    echo "RESULT: PASS (bit-for-bit identical across all toolchain binaries)"
  else
    echo "RESULT: FAIL (differences detected between pass1 and pass2)"
  fi
  echo ""
  echo "=== Check 2: Official Go Distribution SHA256 Match (make.bash -distpack) ==="
  echo "Target archive: ${TARGET_OFFICIAL_TARBALL}"
  echo "  official (go.dev/dl): ${TARGET_OFFICIAL_SHA256}"
  echo "  rebuilt  (distpack):  ${ACTUAL_OFFICIAL_SHA256}"
  echo "Source archive: ${TARGET_TARBALL}"
  echo "  official (go.dev/dl): ${TARGET_SHA256}"
  echo "  rebuilt  (distpack):  ${ACTUAL_SRC_SHA256}"
  if [[ "${OFFICIAL_OK}" == "1" ]]; then
    echo "RESULT: PASS (bit-for-bit identical to official go.dev/dl archive)"
  else
    echo "RESULT: FAIL (rebuilt distpack archive does not match official SHA256)"
  fi
  echo ""
  echo "--- Toolchain SHA256 (linux/${BUILD_ARCH}, pass2) ---"
  cat /verify-out/pass2.sha256
} | tee /verify-out/verify-report.txt

rm -rf /tmp/src.tar.gz /tmp/distpack-work /bootstrap /out
[[ "${DOUBLE_OK}" == "1" && "${OFFICIAL_OK}" == "1" ]]
EOF

# =============================================================================
# Runtime: Practical Go container for local use (`make docker-image`)
# =============================================================================
# Uses RUNTIME_BASE_IMAGE (separated from BUILD_BASE_IMAGE) and installs minimal
# packages (ca-certificates, git, gcc, libc6-dev) so external modules, VCS stamping,
# cgo, and `go test -race` work out of the box.
# Stage 1..7 and Verify keep `RUN --network=none`, so the Go toolchain itself is
# built and verified fully offline.
FROM --platform=linux/${BUILD_ARCH} ${RUNTIME_BASE_IMAGE} AS runtime
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      gcc \
      git \
      libc6-dev && \
    rm -rf /var/lib/apt/lists/*
COPY --from=stage7-target /out/go /usr/local/go
ENV GOPATH=/go
ENV PATH="/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
RUN --network=none mkdir -p "$GOPATH/src" "$GOPATH/bin" && chmod -R 1777 "$GOPATH"

# =============================================================================
# Export Targets (evaluated only when explicitly targeted via BuildKit)
# =============================================================================
FROM scratch AS export-verify
COPY --from=verify /verify-out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage1
COPY --from=stage1-go14 /out/go /tmp/go
COPY --from=stage1-go14 /out/build.log /out/stage1-go14.log
RUN --network=none tar -C /tmp -czf /out/stage1-go14.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage1
COPY --from=archive-stage1 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage2
COPY --from=stage2-bootstrap /out/go /tmp/go
COPY --from=stage2-go117 /out/build.log /out/stage2-go117.log
RUN --network=none tar -C /tmp -czf /out/stage2-go117.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage2
COPY --from=archive-stage2 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage3
COPY --from=stage3-go120 /out/go /tmp/go
COPY --from=stage3-go120 /out/build.log /out/stage3-go120.log
RUN --network=none tar -C /tmp -czf /out/stage3-go120.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage3
COPY --from=archive-stage3 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage4
COPY --from=stage4-go122 /out/go /tmp/go
COPY --from=stage4-go122 /out/build.log /out/stage4-go122.log
RUN --network=none tar -C /tmp -czf /out/stage4-go122.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage4
COPY --from=archive-stage4 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage5
COPY --from=stage5-go124 /out/go /tmp/go
COPY --from=stage5-go124 /out/build.log /out/stage5-go124.log
RUN --network=none tar -C /tmp -czf /out/stage5-go124.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage5
COPY --from=archive-stage5 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage6
COPY --from=stage6-go126 /out/go /tmp/go
COPY --from=stage6-go126 /out/build.log /out/stage6-go126.log
RUN --network=none tar -C /tmp -czf /out/stage6-go126.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage6
COPY --from=archive-stage6 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage7
COPY --from=stage7-target /out/go /tmp/go
COPY --from=stage7-target /out/build.log /out/stage7-target.log
RUN --network=none tar -C /tmp -czf /out/stage7-target.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage7
COPY --from=archive-stage7 /out/ /

FROM scratch AS export-all-artifacts
COPY --from=archive-stage1 /out/ /
COPY --from=archive-stage2 /out/ /
COPY --from=archive-stage3 /out/ /
COPY --from=archive-stage4 /out/ /
COPY --from=archive-stage5 /out/ /
COPY --from=archive-stage6 /out/ /
COPY --from=archive-stage7 /out/ /
