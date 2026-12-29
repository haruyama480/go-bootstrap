# syntax=docker/dockerfile:1

ARG GCC_AMD64_BASE_IMAGE
ARG BUILD_ARCH=arm64
ARG BUILD_BASE_IMAGE
ARG HOST_GOOS=darwin
ARG HOST_GOARCH=arm64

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

# =============================================================================
# Stage 1: C compiler -> Go 1.4 (linux/amd64)
# =============================================================================
FROM --platform=linux/amd64 ${GCC_AMD64_BASE_IMAGE} AS stage1-go14
ARG GO14_TARBALL
ARG GO14_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 TZ=UTC LC_ALL=C

COPY cache/src/${GO14_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${GO14_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version

# =============================================================================
# Stage 2: Go 1.4 -> Go 1.17.13 (bootstrap linux/${BUILD_ARCH} on linux/amd64)
# =============================================================================
FROM --platform=linux/amd64 ${GCC_AMD64_BASE_IMAGE} AS stage2-go117
ARG BUILD_ARCH
ARG GO117_TARBALL
ARG GO117_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
# asyncpreemptoff=1 avoids intermittent SIGSEGV under Rosetta 2 / QEMU x86_64 emulation on arm64 hosts.
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C GODEBUG=asyncpreemptoff=1

COPY --from=stage1-go14 /out/go /bootstrap
COPY cache/src/${GO117_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /work /out && \
    echo "${GO117_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /work && \
    rm -f /tmp/src.tar.gz && \
    (cd /work/go/src && GOROOT_BOOTSTRAP=/bootstrap GOOS=linux GOARCH=${BUILD_ARCH} ./bootstrap.bash) 2>&1 | tee /out/build.log && \
    mv /work/go-linux-${BUILD_ARCH}-bootstrap /out/go && \
    rm -rf /work /bootstrap

# =============================================================================
# Stage 3: Go 1.17.13 -> Go 1.20.14 (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage3-go120
ARG GO120_TARBALL
ARG GO120_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage2-go117 /out/go /bootstrap
COPY cache/src/${GO120_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${GO120_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap

# =============================================================================
# Stage 4: Go 1.20.14 -> Go 1.22.12 (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage4-go122
ARG GO122_TARBALL
ARG GO122_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage3-go120 /out/go /bootstrap
COPY cache/src/${GO122_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${GO122_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap

# =============================================================================
# Stage 5: Go 1.22.12 -> Go 1.24.13 (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage5-go124
ARG GO124_TARBALL
ARG GO124_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage4-go122 /out/go /bootstrap
COPY cache/src/${GO124_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${GO124_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap

# =============================================================================
# Stage 6: Go 1.24.13 -> Go 1.26.x (native linux/${BUILD_ARCH} + host target)
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage6-go126
ARG HOST_GOOS
ARG HOST_GOARCH
ARG GO126_TARBALL
ARG GO126_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage5-go124 /out/go /bootstrap
COPY cache/src/${GO126_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${GO126_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap GOOS=${HOST_GOOS} GOARCH=${HOST_GOARCH} ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap

# =============================================================================
# Package ${HOST_GOOS}/${HOST_GOARCH} Go 1.26 bootstrap tarball for local Stage 7
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS pack-host-bootstrap
ARG BUILD_ARCH
ARG HOST_GOOS
ARG HOST_GOARCH
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

COPY --from=stage6-go126 /out/go /work/go-bootstrap
RUN mkdir -p /out && \
    NAME="go-${HOST_GOOS}-${HOST_GOARCH}-bootstrap" && \
    mv /work/go-bootstrap "/work/${NAME}" && \
    if [ "${HOST_GOOS}" != "linux" ] || [ "${HOST_GOARCH}" != "${BUILD_ARCH}" ]; then \
      rm -rf "/work/${NAME}/bin/go" "/work/${NAME}/bin/gofmt"; \
      mv "/work/${NAME}/bin/${HOST_GOOS}_${HOST_GOARCH}/"* "/work/${NAME}/bin/"; \
      rmdir "/work/${NAME}/bin/${HOST_GOOS}_${HOST_GOARCH}"; \
      rm -rf "/work/${NAME}/pkg/linux_${BUILD_ARCH}" "/work/${NAME}/pkg/tool/linux_${BUILD_ARCH}"; \
    fi && \
    tar -C /work -czf "/out/${NAME}.tar.gz" "${NAME}" && \
    rm -rf /work

# =============================================================================
# Main Export Target (default): host Go 1.26 bootstrap tarball only
# =============================================================================
FROM scratch AS export-bootstrap
COPY --from=pack-host-bootstrap /out/ /

# =============================================================================
# Stage 7 (Docker): Go 1.26.x -> Target Go (native linux/${BUILD_ARCH})
# =============================================================================
FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS stage7-target
ARG TARGET_TARBALL
ARG TARGET_SHA256
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off TZ=UTC LC_ALL=C

COPY --from=stage6-go126 /out/go /bootstrap
COPY cache/src/${TARGET_TARBALL} /tmp/src.tar.gz
RUN mkdir -p /out && \
    echo "${TARGET_SHA256}  /tmp/src.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/src.tar.gz -C /out && \
    rm -f /tmp/src.tar.gz && \
    (cd /out/go/src && GOROOT_BOOTSTRAP=/bootstrap ./make.bash) 2>&1 | tee /out/build.log && \
    /out/go/bin/go version && \
    rm -rf /bootstrap

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage7
COPY --from=stage7-target /out/go /tmp/go
COPY --from=stage7-target /out/build.log /out/stage7-target.log
RUN tar -C /tmp -czf /out/stage7-target.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage7
COPY --from=archive-stage7 /out/ /

# =============================================================================
# Side Targets (NOT included in main bootstrap chain; evaluated only on demand)
# =============================================================================
FROM scratch AS export-logs
COPY --from=stage1-go14   /out/build.log /stage1-go14.log
COPY --from=stage2-go117  /out/build.log /stage2-go117.log
COPY --from=stage3-go120  /out/build.log /stage3-go120.log
COPY --from=stage4-go122  /out/build.log /stage4-go122.log
COPY --from=stage5-go124  /out/build.log /stage5-go124.log
COPY --from=stage6-go126  /out/build.log /stage6-go126.log
COPY --from=stage7-target /out/build.log /stage7-target.log

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage1
COPY --from=stage1-go14 /out/go /tmp/go
COPY --from=stage1-go14 /out/build.log /out/stage1-go14.log
RUN tar -C /tmp -czf /out/stage1-go14.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage1
COPY --from=archive-stage1 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage2
COPY --from=stage2-go117 /out/go /tmp/go
COPY --from=stage2-go117 /out/build.log /out/stage2-go117.log
RUN tar -C /tmp -czf /out/stage2-go117.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage2
COPY --from=archive-stage2 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage3
COPY --from=stage3-go120 /out/go /tmp/go
COPY --from=stage3-go120 /out/build.log /out/stage3-go120.log
RUN tar -C /tmp -czf /out/stage3-go120.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage3
COPY --from=archive-stage3 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage4
COPY --from=stage4-go122 /out/go /tmp/go
COPY --from=stage4-go122 /out/build.log /out/stage4-go122.log
RUN tar -C /tmp -czf /out/stage4-go122.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage4
COPY --from=archive-stage4 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage5
COPY --from=stage5-go124 /out/go /tmp/go
COPY --from=stage5-go124 /out/build.log /out/stage5-go124.log
RUN tar -C /tmp -czf /out/stage5-go124.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage5
COPY --from=archive-stage5 /out/ /

FROM --platform=linux/${BUILD_ARCH} ${BUILD_BASE_IMAGE} AS archive-stage6
COPY --from=stage6-go126 /out/go /tmp/go
COPY --from=stage6-go126 /out/build.log /out/stage6-go126.log
RUN tar -C /tmp -czf /out/stage6-go126.tar.gz go && rm -rf /tmp/go

FROM scratch AS export-stage6
COPY --from=archive-stage6 /out/ /

FROM scratch AS export-all-artifacts
COPY --from=archive-stage1 /out/ /
COPY --from=archive-stage2 /out/ /
COPY --from=archive-stage3 /out/ /
COPY --from=archive-stage4 /out/ /
COPY --from=archive-stage5 /out/ /
COPY --from=archive-stage6 /out/ /
COPY --from=archive-stage7 /out/ /
