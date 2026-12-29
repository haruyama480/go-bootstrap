# go-bootstrap

最新の Go（Go 1.28）を **C コンパイラからゼロから段階的にビルド（ブートストラップ）** し、再現的に検証するためのリポジトリです。Mac Studio（Apple Silicon / `darwin/arm64`）環境を主対象に設計しています。

## ブートストラップチェーン（全 7 段階）

| Stage | ビルド環境 | 入力 | 出力 |
|---|---|---|---|
| Stage 1 | Docker `linux/amd64` (`gcc:8.5` 固定) | C コンパイラ | Go 1.4 (`go1.4-bootstrap-20171003`) |
| Stage 2 | Docker `linux/amd64` (`gcc:8.5` 固定) | Go 1.4 | Go 1.17.13 (`linux/arm64` クロスブートストラップ) |
| Stage 3 | Docker `linux/arm64` (`debian:bookworm-slim` 固定) | Go 1.17.13 | Go 1.20.14 (`linux/arm64`) |
| Stage 4 | Docker `linux/arm64` | Go 1.20.14 | Go 1.22.12 (`linux/arm64`) |
| Stage 5 | Docker `linux/arm64` | Go 1.22.12 | Go 1.24.13 (`linux/arm64`) |
| Stage 6 | Docker `linux/arm64` | Go 1.24.13 | Go 1.26.12 (`linux/arm64` ＋ `darwin/arm64` クロスブートストラップ) |
| Stage 7 (Local) | **ローカル macOS (`darwin/arm64`)** | Go 1.26.12 | **Go 1.28rc1 (`darwin/arm64`)** ＋ ダブルブートストラップ検証 |
| Stage 7 (Docker) | Docker `linux/arm64` (`make build-docker`) | Go 1.26.12 | **Go 1.28rc1 (`linux/arm64`)**（コンテナ内完結ビルド） |

- 全ソースアーカイブは `versions.env` で公式 SHA256 をピン留めし、ビルド前に検証します。
- Docker ビルド（Stage 1〜6）は全段 `--network=none`（かつ `apt-get` ゼロ）で実行します。
- ローカル検証（Stage 7）は `PATH` からホストの既存 `go` を除外し、`GOTOOLCHAIN=local`・`GOPROXY=off`・`CGO_ENABLED=0` を強制して汚染を防ぎます。

## 前提環境

- macOS (Apple Silicon / `darwin/arm64`)
- Docker（Colima / OrbStack / Docker Desktop 等、`linux/amd64` エミュレーション有効）
- `docker-buildx`（推奨: サイドターゲットによるキャッシュ再利用・遅延評価・`--output` に使用。未導入でも `make bootstrap` は legacy builder フォールバックで動作）
  - Homebrew での導入例: `brew install docker-buildx`（導入後、メッセージに従い CLI プラグインへリンク）

## 使い方

```bash
# 1. 全 Go ソースアーカイブを取得し、SHA256 を検証（cache/src/ へ保存）
make fetch

# 2. (任意) ベースイメージを事前取得
make pull-base

# 3. Docker で Stage 1〜6 を --network=none でビルドし、Go 1.26 darwin/arm64 bootstrap を生成
make bootstrap
# ※ キャッシュを使わず完全ゼロから通し検証する場合:
# make bootstrap NO_CACHE=1

# 4. ローカル Mac Studio で Go 1.28 をビルド（Pass 1）＋ 自身で再ビルド（Pass 2）し、
#    全ツールチェーンバイナリの SHA256 完全一致を検証
make verify
```

一括実行する場合:

```bash
make all
```

### 途中ステージのログ・`tar.gz` 取得（サイドターゲット）

メインチェーン（`export-bootstrap`）のレイヤーには含めず、必要なときだけ別ターゲットで取り出せます（キャッシュ再利用のため `docker-buildx` の利用を推奨）。

```bash
# 全ステージ（Stage 1〜7）のビルドログを out/logs/ へ出力
make export-logs

# 特定ステージの tar.gz + ビルドログを out/artifacts/ へ出力（stage1 〜 stage7）
make export-stage STAGE=stage3

# Docker 内で Stage 7（Go 1.28 linux/arm64）まで完結ビルドして out/docker-go128/ へ出力
make build-docker

# 全ステージの tar.gz + ビルドログを out/artifacts/ へ一括出力
make export-all-artifacts
```

## 検証結果の確認

`make verify` は以下 2 つの再現性チェックを実行し、結果を `out/verify-report.txt` に出力します。

1. **ローカル `darwin/arm64` ダブルブートストラップ一致検証**: Pass 1（`Go 1.26.12 → Go 1.28`）と Pass 2（`Go 1.28 → Go 1.28`）で生成された `bin/go`, `bin/gofmt`, `pkg/tool/darwin_arm64/*` の SHA256 がビット単位で完全一致することを確認。
2. **Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**: Pass 2 のツールチェーンで `go1.28rc1.linux-arm64.tar.gz` を再パッケージし、`go.dev/dl/` で配布されている公式 SHA256 と 1 ビットも違わず一致することをオフラインで検証（`darwin-arm64.tar.gz` は公式側に Google の Apple Developer ID コード署名が付与されているため、アーカイブ丸ごとの SHA256 照合には署名なしの `linux-arm64.tar.gz` を使用）。

## ドキュメント

- [doc/bootstrap-requirements.md](doc/bootstrap-requirements.md) — Go 1.0〜1.28 の必須コンパイラ一覧・ローリングポリシー調査
- [doc/architecture-decision.md](doc/architecture-decision.md) — Mac Studio / ARM64 環境における構成選定（ADR）
- [doc/pipeline-design.md](doc/pipeline-design.md) — BuildKit DAG 分岐・`versions.env`・`Makefile` のパイプライン管理設計
