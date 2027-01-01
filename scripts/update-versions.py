#!/usr/bin/env python3
"""Generate versions.env from official Go download metadata (https://go.dev/dl/?mode=json&include=all)."""

from __future__ import annotations

import argparse
import json
import re
import sys
import urllib.request
from pathlib import Path

DL_JSON_URL = "https://go.dev/dl/?mode=json&include=all"

# Pinned container base images (update manually when refreshing base images)
# gcc:8.5 (linux/amd64) - Stage 1..2 (Go 1.4 C bootstrap + Go 1.17 cross-bootstrap)
GCC_AMD64_BASE_IMAGE = "gcc@sha256:4717f1177825f3e6b08171d9d4355f9f599a968477805b0c7abd81d013a1e84d"
# Build base (Stage 3..7): debian:bookworm-slim (linux/amd64 & linux/arm64)
BUILD_AMD64_BASE_IMAGE = "debian@sha256:89752e4ca018819124905ecbc6990f385c0e2aab3b7cf7ccb104d7ad3fc5ab5b"
BUILD_ARM64_BASE_IMAGE = "debian@sha256:898b9f95fe67a02cfcc6bf94ad4876c4294e434edc9052e858cb430c2af40ec5"
# Runtime base (`runtime` stage): separated from build base so runtime OS/packages can evolve independently
RUNTIME_AMD64_BASE_IMAGE = "debian@sha256:89752e4ca018819124905ecbc6990f385c0e2aab3b7cf7ccb104d7ad3fc5ab5b"
RUNTIME_ARM64_BASE_IMAGE = "debian@sha256:898b9f95fe67a02cfcc6bf94ad4876c4294e434edc9052e858cb430c2af40ec5"

# Stage 1 (Go 1.4 C bootstrap) is not listed in go.dev/dl JSON and is permanently fixed.
GO14 = {
    "key": "GO14",
    "version": "1.4-bootstrap-20171003",
    "tarball": "go1.4-bootstrap-20171003.tar.gz",
    "url": "https://dl.google.com/go/go1.4-bootstrap-20171003.tar.gz",
    "sha256": "f4ff5b5eb3a3cae1c993723f3eab519c5bae18866b5e5f96fe1102f0cb5c3e52",
}

# Intermediate bootstrap minor lines wired in Dockerfile (Stage 2..N-1).
# When adding a new bootstrap stage (e.g. Go 1.28 for Go 1.30), append 28 here
# and update Dockerfile / Makefile per doc/upgrade-guide.md.
BOOTSTRAP_MINORS = [17, 20, 22, 24, 26]

# Unsigned official binary archives used for offline bit-for-bit distpack SHA256 verification.
OFFICIAL_TARGETS = [
    ("linux", "amd64", "LINUX_AMD64"),
    ("linux", "arm64", "LINUX_ARM64"),
]

VERSION_RE = re.compile(r"^go1\.(\d+)(?:\.(\d+))?(?:(beta|rc)(\d+))?$")


def parse_version(v: str) -> tuple[int, int, int, int] | None:
    """Return sortable tuple (minor, patch, pre_rank, pre_num) for go1.X... versions.

    pre_rank: 0=beta, 1=rc, 2=final release (so 1.28.0 > 1.28rc2 > 1.28rc1 > 1.28beta1).
    """
    m = VERSION_RE.match(v)
    if not m:
        return None
    minor = int(m.group(1))
    patch = int(m.group(2)) if m.group(2) is not None else 0
    pre_kind = m.group(3)
    pre_num = int(m.group(4)) if m.group(4) is not None else 0
    if pre_kind is None:
        pre_rank = 2
    elif pre_kind == "rc":
        pre_rank = 1
    else:
        pre_rank = 0
    return (minor, patch, pre_rank, pre_num)


def required_bootstrap_minor(target_minor: int) -> int:
    """Return minimum required Go 1.M bootstrap minor version per Go's rolling policy."""
    if target_minor <= 4:
        return 0
    if target_minor <= 19:
        return 4
    if target_minor <= 21:
        return 17
    return ((target_minor - 2) // 2) * 2


def fetch_releases() -> list[dict]:
    req = urllib.request.Request(DL_JSON_URL, headers={"User-Agent": "go-bootstrap-from-c/update-versions"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def find_file(release: dict, *, kind: str, os_name: str = "", arch: str = "", suffix: str = ".tar.gz") -> dict:
    for f in release.get("files", []):
        if f.get("kind") != kind:
            continue
        if os_name and f.get("os") != os_name:
            continue
        if arch and f.get("arch") != arch:
            continue
        if suffix and not f.get("filename", "").endswith(suffix):
            continue
        return f
    raise RuntimeError(
        f"Could not find file (kind={kind}, os={os_name}, arch={arch}, suffix={suffix}) "
        f"in release {release.get('version')}"
    )


def resolve_latest_in_minor(releases: list[dict], minor: int, *, include_prerelease: bool = False) -> dict:
    candidates: list[tuple[tuple[int, int, int, int], dict]] = []
    for rel in releases:
        parsed = parse_version(rel.get("version", ""))
        if parsed is None or parsed[0] != minor:
            continue
        if not include_prerelease and parsed[2] < 2:
            continue
        candidates.append((parsed, rel))
    if not candidates:
        raise RuntimeError(f"No release found for Go 1.{minor}")
    candidates.sort(key=lambda item: item[0])
    return candidates[-1][1]


def resolve_target(releases: list[dict], target_spec: str) -> dict:
    if target_spec in ("latest", "latest-stable"):
        include_pre = target_spec == "latest"
        candidates: list[tuple[tuple[int, int, int, int], dict]] = []
        for rel in releases:
            parsed = parse_version(rel.get("version", ""))
            if parsed is None:
                continue
            if not include_pre and parsed[2] < 2:
                continue
            candidates.append((parsed, rel))
        if not candidates:
            raise RuntimeError(f"No releases matched target={target_spec}")
        candidates.sort(key=lambda item: item[0])
        return candidates[-1][1]

    normalized = target_spec if target_spec.startswith("go") else f"go{target_spec}"
    for rel in releases:
        if rel.get("version") == normalized:
            return rel
    raise RuntimeError(f"Target release {normalized!r} not found in {DL_JSON_URL}")


def strip_go_prefix(v: str) -> str:
    return v[2:] if v.startswith("go") else v


def render_versions_env(releases: list[dict], target_spec: str) -> str:
    target_rel = resolve_target(releases, target_spec)
    target_ver_full = target_rel["version"]
    target_parsed = parse_version(target_ver_full)
    if target_parsed is None:
        raise RuntimeError(f"Unsupported version format: {target_ver_full}")

    target_minor = target_parsed[0]
    req_minor = required_bootstrap_minor(target_minor)
    max_boot_minor = max(BOOTSTRAP_MINORS)
    if req_minor > max_boot_minor:
        raise RuntimeError(
            f"{target_ver_full} requires Go 1.{req_minor} for bootstrap, "
            f"but the current Dockerfile chain only bootstraps up to Go 1.{max_boot_minor}.\n"
            f"Add a Go 1.{req_minor} bootstrap stage to Dockerfile / Makefile / "
            f"scripts/update-versions.py (see doc/upgrade-guide.md)."
        )
    if target_minor <= max_boot_minor:
        raise RuntimeError(
            f"{target_ver_full} is not newer than the final bootstrap stage Go 1.{max_boot_minor} "
            f"(BOOTSTRAP_MINORS={BOOTSTRAP_MINORS}).\n"
            f"This pipeline targets Go 1.{max_boot_minor + 1} or newer; to build an older version, "
            f"adjust BOOTSTRAP_MINORS and Dockerfile stages accordingly."
        )

    lines = [
        "# Generated by scripts/update-versions.py from https://go.dev/dl/?mode=json&include=all",
        "# Do not edit manually for patch/minor bumps; run `make update-versions` instead.",
        "",
        "# Base images (pinned by platform-specific digest)",
        "# Stage 1..2 (gcc:8.5 linux/amd64) - includes gcc 8.5, bash, tar, coreutils (no apt-get needed)",
        f"GCC_AMD64_BASE_IMAGE={GCC_AMD64_BASE_IMAGE}",
        "# Stage 3..7 build base (debian:bookworm-slim) - minimal offline build environment",
        f"BUILD_AMD64_BASE_IMAGE={BUILD_AMD64_BASE_IMAGE}",
        f"BUILD_ARM64_BASE_IMAGE={BUILD_ARM64_BASE_IMAGE}",
        "# Runtime stage base (separated from build base for independent lifecycle)",
        f"RUNTIME_AMD64_BASE_IMAGE={RUNTIME_AMD64_BASE_IMAGE}",
        f"RUNTIME_ARM64_BASE_IMAGE={RUNTIME_ARM64_BASE_IMAGE}",
        "",
    ]

    stage_keys = [GO14["key"]] + [f"GO1{m}" for m in BOOTSTRAP_MINORS] + ["TARGET"]
    lines.append(f'STAGES={",".join(stage_keys)}')
    lines.append("")

    # Stage 1: Go 1.4
    lines.extend([
        "# Stage 1: Go 1.4 bootstrap (C -> Go 1.4, linux/amd64)",
        f"GO14_VERSION={GO14['version']}",
        f"GO14_TARBALL={GO14['tarball']}",
        f"GO14_URL={GO14['url']}",
        f"GO14_SHA256={GO14['sha256']}",
        "",
    ])

    # Intermediate bootstrap stages
    prev_label = "Go 1.4"
    for idx, minor in enumerate(BOOTSTRAP_MINORS, start=2):
        rel = resolve_latest_in_minor(releases, minor)
        ver = strip_go_prefix(rel["version"])
        src = find_file(rel, kind="source")
        key = f"GO1{minor}"
        if idx == 2:
            desc = f"Stage {idx}: Go {ver} ({prev_label} -> linux/BUILD_ARCH bootstrap)"
        else:
            desc = f"Stage {idx}: Go {ver} ({prev_label} -> Go {ver}, linux/BUILD_ARCH)"
        lines.extend([
            f"# {desc}",
            f"{key}_VERSION={ver}",
            f"{key}_TARBALL={src['filename']}",
            f"{key}_URL=https://go.dev/dl/{src['filename']}",
            f"{key}_SHA256={src['sha256']}",
            "",
        ])
        prev_label = f"Go {ver}"

    # Final target stage
    target_ver = strip_go_prefix(target_ver_full)
    target_src = find_file(target_rel, kind="source")
    final_stage_num = len(BOOTSTRAP_MINORS) + 2
    lines.extend([
        f"# Stage {final_stage_num}: Target Go {target_ver} ({prev_label} -> Go {target_ver})",
        f"TARGET_VERSION={target_ver}",
        f"TARGET_TARBALL={target_src['filename']}",
        f"TARGET_URL=https://go.dev/dl/{target_src['filename']}",
        f"TARGET_SHA256={target_src['sha256']}",
        "",
        f"# Official Go {target_ver} binary distribution checksums (from {DL_JSON_URL})",
        "# Verified offline in Docker via `./make.bash -distpack` against our from-scratch build output.",
    ])
    for os_name, arch, label in OFFICIAL_TARGETS:
        target_bin = find_file(target_rel, kind="archive", os_name=os_name, arch=arch)
        lines.extend([
            f"TARGET_OFFICIAL_{label}_TARBALL={target_bin['filename']}",
            f"TARGET_OFFICIAL_{label}_SHA256={target_bin['sha256']}",
        ])
    lines.append("")

    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--target",
        default="latest",
        help="Target Go version (e.g. 'latest', 'latest-stable', '1.28.0', 'go1.28rc1'). Default: latest",
    )
    parser.add_argument(
        "--output",
        default=str(Path(__file__).resolve().parent.parent / "versions.env"),
        help="Path to write versions.env",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Check whether versions.env is up to date without modifying it (exit 1 if outdated).",
    )
    args = parser.parse_args()

    releases = fetch_releases()
    rendered = render_versions_env(releases, args.target)
    out_path = Path(args.output)

    if args.check:
        current = out_path.read_text(encoding="utf-8") if out_path.exists() else ""
        if current == rendered:
            print(f"[OK] {out_path.name} is up to date (target={args.target}).")
            return 0
        print(f"[DIFF] {out_path.name} differs from target={args.target}. Run 'make update-versions' to update.")
        return 1

    out_path.write_text(rendered, encoding="utf-8")
    print(f"[OK] Updated {out_path} (target={args.target}).")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        raise SystemExit(1)
