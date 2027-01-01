# go-bootstrap-from-c

最新の Go（現在は Go 1.28）を **C コンパイラからゼロから段階的にビルド（ブートストラップ）** し、再現的に検証するためのリポジトリです。**macOS (`darwin/arm64`, `darwin/amd64`)** および **Linux (`linux/amd64`, `linux/arm64`)** に対応しています。

## 対応プラットフォームと実行方式

`Makefile` が `uname` からホスト OS / アーキテクチャを自動判定します（明示上書きも可能）。

| ホスト環境 | Docker (Stage 1〜6) | ローカル (Stage 7 + Verify) |
|---|---|---|
| **macOS `arm64`** (Apple Silicon) | Stage 1〜2: `linux/amd64`（Rosetta 2 / QEMU）<br>Stage 3〜6: `linux/arm64`（ネイティブ）→ `darwin/arm64` bootstrap 出力 | ローカル `darwin/arm64` ビルド＋ダブル検証＋公式 `linux-arm64.tar.gz` SHA256 照合 |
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
- ローカル検証（Stage 7）は `PATH` 先頭にトラップ用 `go` / `gofmt` を配置してホスト既存 Go の混入を遮断し（`/usr/bin/go` がある Linux 環境でも動作）、`GOTOOLCHAIN=local`・`GOPROXY=off`・`CGO_ENABLED=0` を強制します。

### 信頼境界（Trust Anchor）

- **信頼するもの**: ダイジェスト固定したベースイメージ（`gcc:8.5`, `debian:bookworm-slim`）と、SHA256 固定した Go 公式ソースアーカイブ（`go.dev/dl/`）。
- **信頼しないもの**: Go 公式配布のコンパイラバイナリ（ブートストラップ入力には一切使わず、`make verify` で最終出力の SHA256 照合先としてのみ比較します）。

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

### コンテナ内の Go を使う

`make docker-image` で、ビルドした Go を使うための実行イメージ（`runtime` ステージ）をビルドできます。
Go ツールチェーン本体（Stage 1〜7）は `--network=none` で完全オフライン・再現性検証対象としてビルドされ、`runtime` ステージはその成果物を実用コンテナに載せる用途のため、`apt-get` による OS パッケージ導入部分のみネットワークを使用し再現対象外としています。

```bash
# 実行イメージ（go-bootstrap-from-c:<TARGET_VERSION>）をビルド
make docker-image

# コンテナ内の Go を実行
docker run --rm go-bootstrap-from-c:1.28rc1 go version

# カレントディレクトリの Go プロジェクトをビルド・テスト
docker run --rm -v "$PWD":/app -w /app go-bootstrap-from-c:1.28rc1 go test -race ./...

# ビルドした go-bootstrap-from-c:* Docker イメージを削除（他プロジェクトやベースイメージは削除しません）
make clean-images
```

### 途中ステージの `tar.gz`・ログ取得や別アーキテクチャの Docker ビルド

BuildKit の DAG 遅延評価により、通常ビルドでは不要なアーカイブ化ステージは実行されず、必要なときだけキャッシュ済みステージから取り出せます。

```bash
# 特定ステージの tar.gz + ビルドログを out/artifacts/ へ出力（stage1 〜 stage7）
make export-stage STAGE=stage3

# Docker 内で Stage 7（Target Go linux/${BUILD_ARCH}）まで完結ビルドして out/docker-target/ へ出力
make build-docker

# 例: Apple Silicon Mac 上から linux/amd64 向け Docker パイプラインをビルドする場合
make pull-base BUILD_ARCH=amd64
make build-docker HOST_GOOS=linux HOST_GOARCH=amd64 BUILD_ARCH=amd64

# 全ステージ（Stage 1〜7）の tar.gz + ビルドログを out/artifacts/ へ一括出力
make export-all-artifacts
```

## ビルド結果

### 検証結果の確認

`make verify` は以下 2 つの再現性チェックを実行し、結果を `out/verify-report.txt` に出力します。

1. **ローカルダブルブートストラップ一致検証**: Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）で生成された `bin/go`, `bin/gofmt`, `pkg/tool/${HOST_GOOS}_${HOST_GOARCH}/*` の SHA256 がビット単位で完全一致することを確認。*(ローカル Pass 1/2 はホストの C コンパイラへ依存しないよう意図的に `CGO_ENABLED=0` でビルドしているため、`out/go<VERSION>-pass2/bin/go` を直接 cgo ビルドに使う場合は `CGO_ENABLED=1` を明示してください。`out/distpack/` および `make docker-image` 版は公式 Go と同じく実行環境に応じて自動判定されます。)*
2. **Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**: Pass 2 のツールチェーンで `linux-${HOST_GOARCH}.tar.gz` を再パッケージし、`go.dev/dl/` で配布されている公式 SHA256 と 1 ビットも違わず一致することをオフラインで検証（`darwin-*.tar.gz` は公式側に Google の Apple Developer ID コード署名が付与されているため、アーカイブ丸ごとの SHA256 照合には署名なしの `linux-${HOST_GOARCH}.tar.gz` を使用）。

### ローカルに残るイメージとサイズ（`linux/arm64` 実測）

`make bootstrap` / `make build-docker` / `make export-*` は BuildKit の `--output type=local` で直接ホストへ書き出すため、**Stage 1〜7 の中間イメージは `docker images` に残りません**。

**ローカル Docker イメージ（`docker images`）**

| イメージ | 作成されるコマンド | サイズ (`DISK USAGE` / 圧縮) | 削除方法 |
|---|---|---|---|
| `go-bootstrap-from-c:<TARGET_VERSION>`（例: `go-bootstrap-from-c:1.28rc1`） | `make docker-image` | **893 MB** *(圧縮 196 MB)* | `make clean-images` |
| `gcc@sha256:...` (`gcc:8.5`, `linux/amd64`) | `make pull-base` *(任意)* | **1.61 GB** *(圧縮 409 MB)* | `docker rmi` |
| `debian@sha256:...` (`debian:bookworm-slim`) | `make pull-base` *(任意)* | **136 MB** *(圧縮 28.2 MB)* | `docker rmi` |

- `make docker-image` のみ実行した場合: **1 イメージ / 893 MB**
- `make pull-base` も実行した場合: **3 イメージ合計 約 2.64 GB**
- `DISK USAGE` は `docker images` 上の表示値（展開済みイメージ＋圧縮コンテンツ）です。

**BuildKit キャッシュ・ローカル出力**

| 場所 | 内容 | サイズ目安 | 削除方法 |
|---|---|---|---|
| BuildKit キャッシュ (`docker buildx du`) | Stage 1〜7・`runtime` のビルドキャッシュ | **約 8.5 GB** | `docker buildx prune` |
| `out/` | ブートストラップ・ローカルビルド (Pass 1/2)・検証出力 (`make all` 実行時) | **約 920 MB** | `make clean` |
| `cache/src/` | 取得済み Go ソースアーカイブ（全 7 ファイル） | **約 189 MB** | `make distclean` |

## ドキュメント

- [doc/bootstrap-requirements.md](doc/bootstrap-requirements.md) — Go 1.0〜1.28 の必須コンパイラ一覧・ローリングポリシー調査
- [doc/architecture-decision.md](doc/architecture-decision.md) — Apple Silicon macOS / Linux 環境における構成選定（ADR）
- [doc/pipeline-design.md](doc/pipeline-design.md) — BuildKit DAG 分岐・`runtime` イメージ・`versions.env`・`Makefile` のパイプライン管理設計
- [doc/upgrade-guide.md](doc/upgrade-guide.md) — 新しい Go バージョン追加時のアップデート手順（自動更新・ブートストラップ段追加・ベースイメージ更新）
