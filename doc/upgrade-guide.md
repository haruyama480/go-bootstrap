# 新しい Go バージョン追加時のアップデートガイド

Go のブートストラップ要件はローリングポリシーに従い、**Go `1.N` には Go `1.M`（$M = N - 2$ を偶数に切り捨てたバージョン）** が必須です（詳細: [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)）。新しい Go バージョンが出たときは、ブートストラップ段数が増えるかどうかで手順が分かれます。

---

## ケース 1: パッチ更新・RC → 正式版・奇数マイナー更新（自動化済み）

- **対象例**:
  - `go1.28rc1` → `go1.28.0` → `go1.28.1` → `go1.29.0`（Go 1.28・1.29 はいずれも Go 1.26 以上でビルド可能なため段数変化なし）
  - 既存のブートストラップ段（`go1.26.12` → `go1.26.13` 等）のパッチ追従
- **手順**: `versions.env` を自動再生成して検証するだけです（`Dockerfile`・`Makefile`・`scripts/` の編集は不要）。

```bash
# go.dev/dl/ の最新（RC 含む）で versions.env を再生成
make update-versions

# 最新安定版をターゲットにする場合
make update-versions TARGET=latest-stable

# バージョンを明示指定する場合
make update-versions TARGET=1.28.0

# 更新が必要かだけ確認する場合（ファイル変更なし）
make check-versions

# 差分確認後、全段ビルド＆検証
git diff versions.env
make all
```

---

## ケース 2: 偶数マイナー更新でブートストラップ段が 1 段増える場合（手動対応あり）

- **対象例**: **Go 1.30**（Go 1.28 が必須）、**Go 1.32**（Go 1.30 が必須）など、新しい偶数マイナー系列の登場時。
- `make update-versions TARGET=1.30.0` を実行すると、ブートストラップ段不足が自動検知されてエラーになります。
- **編集が必要なのは以下の 3 ファイルのみ** です（`scripts/fetch.sh` と `scripts/verify-local.sh` は `STAGES` と `TARGET_*` を動的参照するため編集不要）：

1. **`scripts/update-versions.py`**
   - `BOOTSTRAP_MINORS` の末尾に新しいブートストラップ系列を追加します（例: Go 1.30 対応時は `[17, 20, 22, 24, 26, 28]`）。
2. **`Dockerfile`**
   - 先頭のグローバル `ARG` に新段の `GO128_TARBALL` / `GO128_SHA256` を追加。
   - 旧最終ブートストラップ段（`stage6-go126`）の `GOOS=${HOST_GOOS} GOARCH=${HOST_GOARCH}` を外し、Stage 3〜5 と同じ純粋な `linux/${BUILD_ARCH}` ビルドに変更。
   - 新しい最終ブートストラップ段（`stage7-go128`：`GOOS=${HOST_GOOS} GOARCH=${HOST_GOARCH} ./make.bash`）を追加し、`pack-host-bootstrap` の `COPY --from` を `stage7-go128` に変更。
   - Docker 版最終ターゲット段を `stage8-target`（`COPY --from=stage7-go128 /out/go /bootstrap`）・`runtime` の参照先を `stage8-target` へ更新し、下部の `archive-stage7` / `export-stage7` / `archive-stage8` / `export-stage8` / `export-all-artifacts` を更新。
3. **`Makefile`**
   - `DOCKER_BUILD_ARGS` に `--build-arg GO128_TARBALL=$(GO128_TARBALL)` / `GO128_SHA256=$(GO128_SHA256)` を追加。
   - `build-docker` ターゲットの `export-stage7` を `export-stage8` へ更新（あわせて `help` の Stage 数を更新）。

編集後、`versions.env` を自動生成して通し検証します：

```bash
make update-versions TARGET=1.30.0
make all
```

---

## ケース 3: ベース Docker イメージのダイジェストを更新したい場合

1. `docker manifest inspect <image>` で対象プラットフォーム（`linux/amd64` / `linux/arm64`）のダイジェストを確認。
2. `scripts/update-versions.py` 先頭の `GCC_AMD64_BASE_IMAGE` / `BUILD_AMD64_BASE_IMAGE` / `BUILD_ARM64_BASE_IMAGE` / `RUNTIME_AMD64_BASE_IMAGE` / `RUNTIME_ARM64_BASE_IMAGE` を更新。
3. `make update-versions` で `versions.env` に反映し、`make pull-base && make bootstrap NO_CACHE=1 && make verify` で再検証。
