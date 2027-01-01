#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-build}" # build | verify
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

# --- Host contamination guard ---
# Restrict PATH to base OS tools only and prepend trap shims for `go`/`gofmt`.
# This allows running on Linux hosts where distribution packages install /usr/bin/go,
# while still failing immediately if any build step invokes a host Go binary via PATH.
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export PATH="${BASE_PATH}"
TRAP_DIR="$(mktemp -d)"
trap 'rm -rf "${TRAP_DIR}"' EXIT

for bin in go gofmt; do
  cat > "${TRAP_DIR}/${bin}" <<EOF
#!/bin/sh
echo "[ERROR] Unexpected invocation of host '${bin}' via PATH during local bootstrap verification." >&2
exit 1
EOF
  chmod +x "${TRAP_DIR}/${bin}"
done

CLEAN_PATH="${TRAP_DIR}:${BASE_PATH}"
export PATH="${CLEAN_PATH}"
if [[ "$(command -v go)" != "${TRAP_DIR}/go" ]]; then
  echo "[ERROR] Host 'go' trap is not active in PATH (resolved: $(command -v go))" >&2
  exit 1
fi

# Detect host OS/arch unless explicitly passed by Makefile
detect_goos() {
  case "$(uname -s)" in
    Darwin) echo "darwin" ;;
    Linux)  echo "linux" ;;
    *) echo "[ERROR] Unsupported OS: $(uname -s)" >&2; exit 1 ;;
  esac
}

detect_goarch() {
  case "$(uname -m)" in
    arm64|aarch64) echo "arm64" ;;
    x86_64|amd64)  echo "amd64" ;;
    *) echo "[ERROR] Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
  esac
}

HOST_GOOS="${HOST_GOOS:-$(detect_goos)}"
HOST_GOARCH="${HOST_GOARCH:-$(detect_goarch)}"

case "${HOST_GOARCH}" in
  amd64)
    OFFICIAL_TARBALL="${TARGET_OFFICIAL_LINUX_AMD64_TARBALL}"
    OFFICIAL_SHA256="${TARGET_OFFICIAL_LINUX_AMD64_SHA256}"
    ;;
  arm64)
    OFFICIAL_TARBALL="${TARGET_OFFICIAL_LINUX_ARM64_TARBALL}"
    OFFICIAL_SHA256="${TARGET_OFFICIAL_LINUX_ARM64_SHA256}"
    ;;
  *)
    echo "[ERROR] Unsupported HOST_GOARCH: ${HOST_GOARCH}" >&2
    exit 1
    ;;
esac

export GOTOOLCHAIN=local
export GOPROXY=off
export GOSUMDB=off
# Intentionally disable cgo during local Pass 1 / Pass 2 builds so native
# self-hosting verification does not depend on the host's C compiler (/usr/bin/cc).
# Note: this bakes default CGO_ENABLED=0 into out/go<VERSION>-pass{1,2}/bin/go
# (pass CGO_ENABLED=1 explicitly if invoking them for cgo builds). In contrast,
# build_official_distpack below (and Docker stage7-target) leaves CGO_ENABLED unset
# to match official Go distributions.
export CGO_ENABLED=0
export TZ=UTC
export LC_ALL=C

SRC_TARBALL="${ROOT_DIR}/cache/src/${TARGET_TARBALL}"
BOOTSTRAP_NAME="go-${HOST_GOOS}-${HOST_GOARCH}-bootstrap"
BOOTSTRAP_TARBALL="${ROOT_DIR}/out/bootstrap/${BOOTSTRAP_NAME}.tar.gz"
BOOTSTRAP_DIR="${ROOT_DIR}/out/bootstrap/${BOOTSTRAP_NAME}"
WORK_DIR="${ROOT_DIR}/out/stage7-work"
DISTPACK_WORK_DIR="${ROOT_DIR}/out/stage7-distpack-work"
DISTPACK_OUT_DIR="${ROOT_DIR}/out/distpack"
PASS1_DIR="${ROOT_DIR}/out/go${TARGET_VERSION}-pass1"
PASS2_DIR="${ROOT_DIR}/out/go${TARGET_VERSION}-pass2"
LOG_DIR="${ROOT_DIR}/out/logs"
REPORT_FILE="${ROOT_DIR}/out/verify-report.txt"

mkdir -p "${LOG_DIR}"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

verify_src() {
  if [[ ! -f "${SRC_TARBALL}" ]]; then
    echo "[ERROR] Source tarball not found: ${SRC_TARBALL} (run 'make fetch' first)" >&2
    exit 1
  fi
  local actual
  actual="$(sha256_file "${SRC_TARBALL}")"
  if [[ "${actual}" != "${TARGET_SHA256}" ]]; then
    echo "[ERROR] Source SHA256 mismatch for ${TARGET_TARBALL}" >&2
    echo "  expected: ${TARGET_SHA256}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
}

prepare_bootstrap() {
  if [[ ! -f "${BOOTSTRAP_TARBALL}" ]]; then
    echo "[ERROR] Bootstrap tarball not found: ${BOOTSTRAP_TARBALL} (run 'make bootstrap' first)" >&2
    exit 1
  fi
  rm -rf "${BOOTSTRAP_DIR}"
  mkdir -p "${BOOTSTRAP_DIR}"
  tar -xzf "${BOOTSTRAP_TARBALL}" -C "${BOOTSTRAP_DIR}" --strip-components=1
  echo "[INFO] Bootstrap toolchain: $("${BOOTSTRAP_DIR}/bin/go" version)"
}

build_target() {
  local bootstrap_goroot="$1"
  local dest_dir="$2"
  local log_file="$3"

  # Build in a fixed path so pass1 and pass2 experience identical build paths.
  rm -rf "${WORK_DIR}" "${dest_dir}"
  mkdir -p "${WORK_DIR}"
  tar -xzf "${SRC_TARBALL}" -C "${WORK_DIR}"

  echo "[BUILD] Building Go ${TARGET_VERSION} (${HOST_GOOS}/${HOST_GOARCH}) using GOROOT_BOOTSTRAP=${bootstrap_goroot}"
  (
    cd "${WORK_DIR}/go/src"
    GOROOT_BOOTSTRAP="${bootstrap_goroot}" ./make.bash
  ) 2>&1 | tee "${log_file}"

  mv "${WORK_DIR}/go" "${dest_dir}"
  rm -rf "${WORK_DIR}"
  echo "[OK] Built: $("${dest_dir}/bin/go" version)"
}

build_official_distpack() {
  local bootstrap_goroot="$1"
  local log_file="$2"

  rm -rf "${DISTPACK_WORK_DIR}" "${DISTPACK_OUT_DIR}"
  mkdir -p "${DISTPACK_WORK_DIR}" "${DISTPACK_OUT_DIR}"
  tar -xzf "${SRC_TARBALL}" -C "${DISTPACK_WORK_DIR}"

  echo "[DISTPACK] Reproducing official ${OFFICIAL_TARBALL} using GOROOT_BOOTSTRAP=${bootstrap_goroot}"
  # Match gorebuild's clean environment (unset CGO_ENABLED/CC/GOROOT_FINAL/etc.)
  # so cmd/distpack produces a bit-for-bit identical archive to go.dev/dl/.
  (
    cd "${DISTPACK_WORK_DIR}/go/src"
    env -i \
      PATH="${CLEAN_PATH}" \
      HOME="/tmp" \
      GOTOOLCHAIN=local \
      GOPROXY=off \
      GOSUMDB=off \
      GOOS=linux \
      GOARCH="${HOST_GOARCH}" \
      GOROOT_BOOTSTRAP="${bootstrap_goroot}" \
      ./make.bash -distpack
  ) 2>&1 | tee "${log_file}"

  cp "${DISTPACK_WORK_DIR}/go/pkg/distpack/${OFFICIAL_TARBALL}" "${DISTPACK_OUT_DIR}/"
  cp "${DISTPACK_WORK_DIR}/go/pkg/distpack/${TARGET_TARBALL}" "${DISTPACK_OUT_DIR}/"
  rm -rf "${DISTPACK_WORK_DIR}"
}

hash_toolchain() {
  local dir="$1"
  local out_file="$2"
  (
    cd "${dir}"
    {
      echo "bin/go"
      echo "bin/gofmt"
      find pkg/tool -type f | sort
    } | while IFS= read -r rel; do
      printf "%s  %s\n" "$(sha256_file "${rel}")" "${rel}"
    done
  ) > "${out_file}"
}

verify_src

case "${MODE}" in
  build)
    prepare_bootstrap
    build_target "${BOOTSTRAP_DIR}" "${PASS1_DIR}" "${LOG_DIR}/stage7-target-pass1.log"
    ;;
  verify)
    if [[ ! -x "${PASS1_DIR}/bin/go" ]]; then
      prepare_bootstrap
      build_target "${BOOTSTRAP_DIR}" "${PASS1_DIR}" "${LOG_DIR}/stage7-target-pass1.log"
    fi
    build_target "${PASS1_DIR}" "${PASS2_DIR}" "${LOG_DIR}/stage7-target-pass2.log"

    PASS1_SUMS="${ROOT_DIR}/out/pass1.sha256"
    PASS2_SUMS="${ROOT_DIR}/out/pass2.sha256"
    hash_toolchain "${PASS1_DIR}" "${PASS1_SUMS}"
    hash_toolchain "${PASS2_DIR}" "${PASS2_SUMS}"

    # Reproduce the official Go binary distribution archive via -distpack
    build_official_distpack "${PASS2_DIR}" "${LOG_DIR}/stage7-target-distpack.log"

    ACTUAL_OFFICIAL_SHA256="$(sha256_file "${DISTPACK_OUT_DIR}/${OFFICIAL_TARBALL}")"
    ACTUAL_SRC_DISTPACK_SHA256="$(sha256_file "${DISTPACK_OUT_DIR}/${TARGET_TARBALL}")"

    DOUBLE_OK=0
    if diff -u "${PASS1_SUMS}" "${PASS2_SUMS}" >/dev/null; then
      DOUBLE_OK=1
    fi

    OFFICIAL_OK=0
    if [[ "${ACTUAL_OFFICIAL_SHA256}" == "${OFFICIAL_SHA256}" ]] && \
       [[ "${ACTUAL_SRC_DISTPACK_SHA256}" == "${TARGET_SHA256}" ]]; then
      OFFICIAL_OK=1
    fi

    {
      echo "Go ${TARGET_VERSION} Reproducible Bootstrap Verification Report"
      echo "Date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
      echo "Host: $(uname -srm) (${HOST_GOOS}/${HOST_GOARCH})"
      echo "Source: ${TARGET_TARBALL} (sha256=${TARGET_SHA256})"
      echo "Pass 1 version: $("${PASS1_DIR}/bin/go" version)"
      echo "Pass 2 version: $("${PASS2_DIR}/bin/go" version)"
      echo ""
      echo "=== Check 1: Local ${HOST_GOOS}/${HOST_GOARCH} Double-Bootstrap (Pass 1 vs Pass 2) ==="
      if [[ "${DOUBLE_OK}" == "1" ]]; then
        echo "RESULT: PASS (bit-for-bit identical across all toolchain binaries)"
      else
        echo "RESULT: FAIL (differences detected between pass1 and pass2)"
        diff -u "${PASS1_SUMS}" "${PASS2_SUMS}" || true
      fi
      echo ""
      echo "=== Check 2: Official Go Distribution SHA256 Match (make.bash -distpack) ==="
      echo "Target archive: ${OFFICIAL_TARBALL}"
      echo "  official (go.dev/dl): ${OFFICIAL_SHA256}"
      echo "  rebuilt  (distpack):  ${ACTUAL_OFFICIAL_SHA256}"
      echo "Source archive: ${TARGET_TARBALL}"
      echo "  official (go.dev/dl): ${TARGET_SHA256}"
      echo "  rebuilt  (distpack):  ${ACTUAL_SRC_DISTPACK_SHA256}"
      if [[ "${HOST_GOOS}" == "darwin" ]]; then
        echo "Note: Official darwin-*.tar.gz binaries carry Google's Apple Developer ID"
        echo "      code signatures, so exact archive SHA256 verification uses ${OFFICIAL_TARBALL}."
      fi
      if [[ "${OFFICIAL_OK}" == "1" ]]; then
        echo "RESULT: PASS (bit-for-bit identical to official go.dev/dl archive)"
      else
        echo "RESULT: FAIL (rebuilt distpack archive does not match official SHA256)"
      fi
      echo ""
      echo "--- Local ${HOST_GOOS}/${HOST_GOARCH} Toolchain SHA256 (pass2) ---"
      cat "${PASS2_SUMS}"
    } | tee "${REPORT_FILE}"

    [[ "${DOUBLE_OK}" == "1" && "${OFFICIAL_OK}" == "1" ]]
    ;;
  *)
    echo "Usage: $0 [build|verify]" >&2
    exit 1
    ;;
esac
