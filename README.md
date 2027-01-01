# go-bootstrap

最新の Go（現在は Go 1.28）を **C コンパイラからゼロから段階的にビルド（ブートストラップ）** し、再現的に検証するためのリポジトリです。**macOS (`darwin/arm64`, `darwin/amd64`)** および **Linux (`linux/amd64`, `linux/arm64`)** に対応しています。

## 対応プラットフォームと実行方式

`Makefile` が `uname` からホスト OS / アーキテクチャを自動判定します（明示上書きも可能）。

| ホスト環境 | Docker (Stage 1〜6) | ローカル (Stage 7 + Verify) |
|---|---|---|
| **macOS `arm64`** (Mac Studio 等) | Stage 1〜2: `linux/amd64`（Rosetta 2 / QEMU）<br>Stage 3〜6: `linux/arm64`（ネイティブ）→ `darwin/arm64` bootstrap 出力 | ローカル `darwin/arm64` ビルド＋ダブル検証＋公式 `linux-arm64.tar.gz` SHA256 照合 |
| **Linux `amd64`** | **全段 `linux/amd64` ネイティブ（エミュレーションなし）** | ローカル `linux/amd64` ビルド＋ダブル検証＋公式 `linux-amd64.tar.gz` SHA256 照合 |
| **Linux `arm64`** | Stage 1〜2: `linux/amd64`（`binfmt_misc` / QEMU）<br>Stage 3〜6: `linux/arm64`（ネイティブ） | ローカル `linux/arm64` ビルド＋ダブル検証＋公式 `linux-arm64.tar.gz` SHA256 照合 |

## ブートストラップチェーン（全 7 段階）

| Stage | ビルド環境 | 入力 | 出力 |
|---|---|---|---|
| Stage 1 | Docker `linux/amd64` (`gcc:8.5` 固定) | C コンパイラ | Go 1.4 (`go1.4-bootstrap-20171003`) |
| Stage 2 | Docker `linux/amd64` (`gcc:8.5` 固定) + `stage2-bootstrap` | Go 1.4 | Go 1.17.x (`linux/${BUILD_ARCH}` ブートストラップ) |
| Stage 3 | Docker `linux/${BUILD_ARCH}` (`debian:bookworm-slim` 固定) | Go 1.17.x | Go 1.20.x (`linux/${BUILD_ARCH}`) |
| Stage 4 | Docker `linux/${BUILD_ARCH}` | Go 1.20.x | Go 1.22.x (`linux/${BUILD_ARCH}`) |
| Stage 5 | Docker `linux/${BUILD_ARCH}` | Go 1.22.x | Go 1.24.x (`linux/${BUILD_ARCH}`) |
| Stage 6 | Docker `linux/${BUILD_ARCH}` + `pack-host-bootstrap` | Go 1.24.x | Go 1.26.x (`linux/${BUILD_ARCH}` ＋ `${HOST_GOOS}/${HOST_GOARCH}` ブートストラップ) |
| Stage 7 (Local) | **ローカル `${HOST_GOOS}/${HOST_GOARCH}`** | Go 1.26.x | **Target Go** ＋ ダブルブートストラップ & 公式 `distpack` SHA256 検証 |
| Stage 7 (Docker) | Docker `linux/${BUILD_ARCH}` (`make build-docker` / `make docker-image`) | Go 1.26.x | **Target Go (`linux/${BUILD_ARCH}`)** または軽量実行イメージ (`runtime`) |

- 全ソースアーカイブおよび公式バイナリチェックサムは `versions.env` でピン留めし、`scripts/update-versions.py` で自動生成できます。
- Docker ビルド（Stage 1〜7）は **Docker BuildKit (`docker buildx`)** 前提で、全 `RUN` に `--network=none`（かつ `apt-get` ゼロ）を強制します。
- ローカル検証（Stage 7）は `PATH` からホストの既存 `go` を除外し、`GOTOOLCHAIN=local`・`GOPROXY=off`・`CGO_ENABLED=0` を強制して汚染を防ぎます。

## 前提環境

- macOS (`arm64` / `amd64`) または Linux (`amd64` / `arm64`)
- GNU Make / bash / Python 3（標準ライブラリのみ、`make update-versions` で使用）
- Docker ＋ **Docker BuildKit (`docker buildx`)**（必須）
  - macOS (Homebrew) 導入例:
    ```bash
    brew install docker-buildx
    mkdir -p ~/.docker/cli-plugins
    ln -sfn /opt/homebrew/opt/docker-buildx/bin/docker-buildx ~/.docker/cli-plugins/docker-buildx
    ```
  - `arm64` ホストでは Stage 1〜2 のため `linux/amd64` 実行環境が必要です（Colima の Rosetta 2 for Linux や Linux の `qemu-user-static` / `binfmt_misc`）。

## 使い方

```bash
# 1. 全 Go ソースアーカイブを取得し、SHA256 を検証（cache/src/ へ保存）
make fetch

# 2. (任意) ベースイメージを事前取得
make pull-base

# 3. Docker で Stage 1〜6 を --network=none でビルドし、ホスト向け Go 1.26 bootstrap を生成
make bootstrap
# ※ キャッシュを使わず完全ゼロから通し検証する場合:
# make bootstrap NO_CACHE=1

# 4. ローカルで Target Go をビルド（Pass 1）＋ 自身で再ビルド（Pass 2）し、
#    ダブルブートストラップ一致 & Go 公式配布アーカイブ SHA256 一致を検証
make verify
```

一括実行する場合:

```bash
make all
```

### コンテナ内の Go を使う（軽量実行イメージ）

`make docker-image` で、中間ブートストラップ層やビルドキャッシュを一切含まない軽量な実行専用イメージ（`debian:bookworm-slim` + `/usr/local/go` のみ、展開サイズ約 419 MB / 圧縮コンテンツサイズ約 100 MB）をビルドできます。

```bash
# 軽量実行イメージ（go-bootstrap:<TARGET_VERSION>）をビルド
make docker-image

# コンテナ内の Go を実行
docker run --rm go-bootstrap:1.28rc1 go version

# カレントディレクトリの Go コードをコンテナ内の Go でテスト・ビルド
docker run --rm -v "$PWD":/app -w /app go-bootstrap:1.28rc1 go test ./...

# ビルドした go-bootstrap:* Docker イメージを削除（他プロジェクトやベースイメージは削除しません）
make clean-images
```

*(※ 最小構成の `debian:bookworm-slim` ベースのため `git`・`ca-certificates`・`gcc` は同梱していません。標準ライブラリのみ／`vendor/` 済みの純 Go コードの実行・ビルド向けです。)*

### 途中ステージの `tar.gz`・ログ取得や別アーキテクチャの Docker ビルド

BuildKit の DAG 遅延評価により、通常ビルドでは不要なアーカイブ化ステージは実行されず、必要なときだけキャッシュ済みステージから取り出せます。

```bash
# 特定ステージの tar.gz + ビルドログを out/artifacts/ へ出力（stage1 〜 stage7）
make export-stage STAGE=stage3

# Docker 内で Stage 7（Target Go linux/${BUILD_ARCH}）まで完結ビルドして out/docker-target/ へ出力
make build-docker

# 例: Mac Studio 上から linux/amd64 向け Docker パイプラインをビルドする場合
make pull-base BUILD_ARCH=amd64
make build-docker HOST_GOOS=linux HOST_GOARCH=amd64 BUILD_ARCH=amd64

# 全ステージ（Stage 1〜7）の tar.gz + ビルドログを out/artifacts/ へ一括出力
make export-all-artifacts
```

## 検証結果の確認

`make verify` は以下 2 つの再現性チェックを実行し、結果を `out/verify-report.txt` に出力します。

1. **ローカルダブルブートストラップ一致検証**: Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）で生成された `bin/go`, `bin/gofmt`, `pkg/tool/${HOST_GOOS}_${HOST_GOARCH}/*` の SHA256 がビット単位で完全一致することを確認。
2. **Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**: Pass 2 のツールチェーンで `linux-${HOST_GOARCH}.tar.gz` を再パッケージし、`go.dev/dl/` で配布されている公式 SHA256 と 1 ビットも違わず一致することをオフラインで検証（`darwin-*.tar.gz` は公式側に Google の Apple Developer ID コード署名が付与されているため、アーカイブ丸ごとの SHA256 照合には署名なしの `linux-${HOST_GOARCH}.tar.gz` を使用）。

---

## 新しい Go バージョン追加時の対応ガイド

Go のブートストラップ要件はローリングポリシーに従い、**Go `1.N` には Go `1.M`（$M = N - 2$ を偶数に切り捨てたバージョン）** が必須です（詳細: [doc/bootstrap-requirements.md](doc/bootstrap-requirements.md)）。新しい Go バージョンが出たときは、ブートストラップ段数が増えるかどうかで手順が分かれます。

### ケース 1: パッチ更新・RC → 正式版・奇数マイナー更新（自動化済み）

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

### ケース 2: 偶数マイナー更新でブートストラップ段が 1 段増える場合（手動対応あり）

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

### ケース 3: ベース Docker イメージのダイジェストを更新したい場合

1. `docker manifest inspect <image>` で対象プラットフォーム（`linux/amd64` / `linux/arm64`）のダイジェストを確認。
2. `scripts/update-versions.py` 先頭の `GCC_AMD64_BASE_IMAGE` / `LINUX_AMD64_BASE_IMAGE` / `LINUX_ARM64_BASE_IMAGE` を更新。
3. `make update-versions` で `versions.env` に反映し、`make pull-base && make bootstrap NO_CACHE=1 && make verify` で再検証。

---

## ドキュメント

- [doc/bootstrap-requirements.md](doc/bootstrap-requirements.md) — Go 1.0〜1.28 の必須コンパイラ一覧・ローリングポリシー調査
- [doc/architecture-decision.md](doc/architecture-decision.md) — Mac Studio / Linux 環境における構成選定（ADR）
- [doc/pipeline-design.md](doc/pipeline-design.md) — BuildKit DAG 分岐・`runtime` イメージ・`versions.env`・`Makefile` のパイプライン管理設計
