#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

CACHE_DIR="${ROOT_DIR}/cache/src"
mkdir -p "${CACHE_DIR}"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

fetch_and_verify() {
  local name="$1"
  local url="$2"
  local expected="$3"
  local dest="${CACHE_DIR}/${name}"

  if [[ -f "${dest}" ]]; then
    local actual
    actual="$(sha256_file "${dest}")"
    if [[ "${actual}" == "${expected}" ]]; then
      echo "[OK] ${name} (cached, sha256 verified)"
      return 0
    fi
    echo "[WARN] ${name} checksum mismatch (re-downloading)"
    rm -f "${dest}"
  fi

  echo "[FETCH] ${url}"
  curl -fL --retry 3 --retry-delay 2 -o "${dest}.tmp" "${url}"

  local actual
  actual="$(sha256_file "${dest}.tmp")"
  if [[ "${actual}" != "${expected}" ]]; then
    rm -f "${dest}.tmp"
    echo "[ERROR] SHA256 mismatch for ${name}" >&2
    echo "  expected: ${expected}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi

  mv "${dest}.tmp" "${dest}"
  echo "[OK] ${name} (downloaded, sha256 verified)"
}

IFS=, read -ra stage_list <<< "${STAGES}"
for prefix in "${stage_list[@]}"; do
  tarball_var="${prefix}_TARBALL"
  url_var="${prefix}_URL"
  sha_var="${prefix}_SHA256"
  fetch_and_verify "${!tarball_var}" "${!url_var}" "${!sha_var}"
done

echo "All source archives fetched and verified in ${CACHE_DIR}."
