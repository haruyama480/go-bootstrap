# go-bootstrap-from-c

最新の Go（現在は Go 1.28）を **C コンパイラからゼロから段階的にビルド（ブートストラップ）** し、公式配布アーカイブとのビット完全一致まで Docker 内で再現的に検証するためのリポジトリです。**Apple Silicon macOS / Linux（`arm64` / `amd64`）** に対応しています。

## 対応プラットフォームと実行方式

`Makefile` が `uname -m` から `BUILD_ARCH`（`arm64` / `amd64`）を自動判定し、Stage 1〜7 のビルドと再現性検証（`verify`）をすべて Docker（`--network=none`）内で完結させます（`BUILD_ARCH=amd64` 等での明示上書きも可能）。

| ホスト CPU | Docker ビルド＆検証（Stage 1〜7 + `verify`） |
|---|---|
| **`arm64`** (Apple Silicon macOS / Linux `arm64`) | Stage 1〜2: `linux/amd64`（Rosetta 2 / QEMU）<br>Stage 3〜7・`verify`: **`linux/arm64` ネイティブ** → 公式 `linux-arm64.tar.gz` SHA256 照合 |
| **`amd64`** (Linux `amd64` / Intel Mac) | **全段 `linux/amd64` ネイティブ（エミュレーションなし）** → 公式 `linux-amd64.tar.gz` SHA256 照合 |

## ブートストラップチェーン（全 7 段階＋検証）

| Stage | ビルド環境（すべて `--network=none`） | 入力 | 出力 |
|---|---|---|---|
| Stage 1 | `linux/amd64` (`gcc:8.5` 固定) | C コンパイラ | Go 1.4 (`go1.4-bootstrap-20171003`) |
| Stage 2 | `linux/amd64` (`gcc:8.5` 固定) + `stage2-bootstrap` | Go 1.4 | Go 1.17.x (`linux/${BUILD_ARCH}` ブートストラップ) |
| Stage 3 | `linux/${BUILD_ARCH}` (`debian:bookworm-slim` 固定) | Go 1.17.x | Go 1.20.x (`linux/${BUILD_ARCH}`) |
| Stage 4 | `linux/${BUILD_ARCH}` | Go 1.20.x | Go 1.22.x (`linux/${BUILD_ARCH}`) |
| Stage 5 | `linux/${BUILD_ARCH}` | Go 1.22.x | Go 1.24.x (`linux/${BUILD_ARCH}`) |
| Stage 6 | `linux/${BUILD_ARCH}` | Go 1.24.x | Go 1.26.x (`linux/${BUILD_ARCH}`) |
| Stage 7 | `linux/${BUILD_ARCH}` | Go 1.26.x | **Target Go (`linux/${BUILD_ARCH}`, Pass 1)** |
| Verify | `linux/${BUILD_ARCH}` (`make verify`) | Target Go (Pass 1) | Pass 2 ダブルブートストラップ一致 ＆ 公式 `-distpack` SHA256 照合 |
| Runtime | `linux/${BUILD_ARCH}` (`make docker-image`) | Target Go (Pass 1) | ローカルから使うための実行用コンテナイメージ (`go-bootstrap-from-c:<TARGET_VERSION>`) |

- 全ソースアーカイブおよび公式バイナリチェックサムは `versions.env`（lockfile）でピン留めし、`scripts/update-versions.py` で自動生成できます。
- Stage 1〜7 および `verify` は **Docker BuildKit (`docker buildx`)** 前提で、全 `RUN` に `--network=none`（かつ `apt-get` ゼロ）を強制します。

### 信頼境界（Trust Anchor）

- **信頼するもの**: ダイジェスト固定したベースイメージ（`gcc:8.5`, `debian:bookworm-slim`）と、SHA256 固定した Go 公式ソースアーカイブ（`go.dev/dl/`）。
- **信頼しないもの**: Go 公式配布のコンパイラバイナリ（ブートストラップ入力には一切使わず、`make verify` で最終出力の SHA256 照合先としてのみ比較します）。

## 前提環境

- macOS または Linux（`arm64` / `amd64`）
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

# 3. Docker 内で Stage 1〜7 を --network=none でビルドし、
#    ダブルブートストラップ一致 ＆ Go 公式配布アーカイブ SHA256 一致を検証
make verify
# ※ キャッシュを使わず完全ゼロから通し検証する場合:
# make verify NO_CACHE=1

# 4. ビルドした Go をローカルから使うための実行イメージをビルド
make docker-image
```

一括実行する場合（`fetch` → `verify` → `docker-image`）：

```bash
make all
```

### コンテナ内の Go を使う

`make docker-image` で、ビルドした Go を使うための実行イメージ（`runtime` ステージ）をビルドできます。
Go ツールチェーン本体（Stage 1〜7 および `verify`）は `--network=none` で完全オフライン・再現性検証対象としてビルドされ、`runtime` ステージはその成果物を実用コンテナに載せる用途のため、`apt-get` による OS パッケージ導入部分のみネットワークを使用し再現対象外としています。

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

### 途中ステージの `tar.gz`・ログ取得や別アーキテクチャの検証

BuildKit の DAG 遅延評価により、通常ビルドでは不要なアーカイブ化ステージは実行されず、必要なときだけキャッシュ済みステージから取り出せます。

```bash
# 特定ステージの tar.gz + ビルドログを out/artifacts/ へ出力（stage1 〜 stage7）
make export-stage STAGE=stage3

# 全ステージ（Stage 1〜7）の tar.gz + ビルドログを out/artifacts/ へ一括出力
make export-all-artifacts

# 例: Apple Silicon Mac 上から linux/amd64 向けパイプラインを検証する場合
make pull-base BUILD_ARCH=amd64
make verify BUILD_ARCH=amd64
```

## ビルド結果

### 検証結果の確認

`make verify` は Docker 内（`--network=none`）で以下 2 つの再現性チェックを実行し、結果を `out/verify/verify-report.txt` に出力します。

1. **ダブルブートストラップ一致検証**: Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）を同一パス `/out/go` でビルドし、`bin/go`, `bin/gofmt`, `pkg/tool/linux_${BUILD_ARCH}/*` の SHA256 がビット単位で完全一致することを確認。
2. **Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**: Pass 2 のツールチェーンで `go<TARGET>.linux-${BUILD_ARCH}.tar.gz` および `go<TARGET>.src.tar.gz` を再パッケージし、`go.dev/dl/` で配布されている公式 SHA256 と 1 ビットも違わず一致することをオフラインで検証。

### ローカルに残るイメージとサイズ（`linux/arm64` 実測）

`make verify` / `make export-*` は BuildKit の `--output type=local` で直接ホストへ書き出すため、**Stage 1〜7・`verify` の中間イメージは `docker images` に残りません**。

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
| BuildKit キャッシュ (`docker buildx du`) | Stage 1〜7・`verify`・`runtime` のビルドキャッシュ | **約 8〜10 GB** | `docker buildx prune` |
| `cache/src/` | 取得済み Go ソースアーカイブ（全 7 ファイル） | **約 189 MB** | `make distclean` |
| `out/` | 検証レポート・ログ（`out/verify/`） | **約 5.5 KB** | `make clean` |

## ドキュメント

- [doc/bootstrap-requirements.md](doc/bootstrap-requirements.md) — Go 1.0〜1.28 の必須コンパイラ一覧・ローリングポリシー調査
- [doc/architecture-decision.md](doc/architecture-decision.md) — Docker BuildKit 完全完結構成の選定（ADR）
- [doc/pipeline-design.md](doc/pipeline-design.md) — BuildKit DAG・`verify` / `runtime` ステージ・`versions.env`・`Makefile` のパイプライン管理設計
- [doc/upgrade-guide.md](doc/upgrade-guide.md) — 新しい Go バージョン追加時のアップデート手順（自動更新・ブートストラップ段追加・ベースイメージ更新）
