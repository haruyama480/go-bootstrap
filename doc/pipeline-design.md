# ビルドパイプライン管理設計

- **ステータス**: 実装・実機検証完了
- **作成日**: 2026-12-29
- **前提資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [ビルド構成の設計判断（ADR）](./architecture-decision.md)

---

## 1. 方針のまとめ

| 項目 | 決定内容 |
|---|---|
| **コンテナ段（Stage 1〜6）管理** | **Docker BuildKit マルチステージ `Dockerfile`** を採用 |
| **途中成果物（`tar.gz`・ログ）の扱い** | メインチェーンのレイヤーには含めず、**サイドターゲット（`FROM scratch`）** として分岐定義し、必要なときだけ `--target` で取り出す |
| **全体オーケストレーション** | **ミニマルな `Makefile` ＋ 必要最小限のシェルスクリプト**（外部ツール依存なし） |
| **バージョン・SHA256 管理（SSOT）** | `versions.env`（KEY=VALUE 形式）を単一の定義源とし、`Makefile`・`Dockerfile`（`--build-arg`）・スクリプトすべてから参照する |
| **汚染防止・オフラインビルド** | ソース取得（`fetch`）とビルドを分離し、コンテナビルドは全段 **`RUN --network=none`**、ローカルビルドは **`PATH` 隔離 + `GOTOOLCHAIN=local` + `GOPROXY=off`** を強制する |

---

## 2. ディレクトリ構成

```text
go-bootstrap/
├── versions.env              # SSOT: 全7段のバージョン・URL・SHA256・ベースイメージダイジェスト
├── Dockerfile                # BuildKit マルチステージ (Stage 1〜6 + サイドエクスポートターゲット)
├── Makefile                  # ミニマルな操作インターフェース
├── scripts/
│   ├── fetch.sh              # versions.env に基づき全ソース tarball をダウンロード＆SHA256検証
│   └── verify-local.sh       # ローカル darwin/arm64 で Stage 7 ビルド + ダブルブートストラップ検証
├── doc/
│   ├── bootstrap-requirements.md
│   ├── architecture-decision.md
│   └── pipeline-design.md    # 本ドキュメント
├── cache/
│   └── src/                  # (.gitignore) 取得・SHA256検証済みのソース tarball
└── out/                      # (.gitignore) bootstrap / go1.28 / logs / artifacts / report
```

---

## 3. BuildKit マルチステージ DAG 設計

### 3.1 レイヤー分離と遅延評価（サイドターゲット設計）

BuildKit は **指定した `--target` から到達可能なステージのみを実行する（DAG 遅延評価）** 特性を持つ。これを活用し、メインのブートストラップチェーンと、途中成果物（`tar.gz`・ログ）の取得ターゲットを構造的に分離する。

```mermaid
flowchart LR
    subgraph Main["メインチェーン（make bootstrap で実行される範囲）"]
        S1["stage1-go14<br/>(linux/amd64)"]
        S2["stage2-go117<br/>(linux/amd64 → arm64 bootstrap)"]
        S3["stage3-go120<br/>(linux/arm64)"]
        S4["stage4-go122<br/>(linux/arm64)"]
        S5["stage5-go124<br/>(linux/arm64)"]
        S6["stage6-go126<br/>(linux/arm64 + darwin cross)"]
        PB["pack-darwin-bootstrap<br/>(darwin/arm64 tar.gz 整形)"]
        EB["export-bootstrap<br/>(FROM scratch)"]
        S1 -->|"/out/go のみ"| S2 -->|"/out/go のみ"| S3 -->|"/out/go のみ"| S4 -->|"/out/go のみ"| S5 -->|"/out/go のみ"| S6 -->|"/out/go"| PB -->|"darwin-arm64.tar.gz"| EB
    end

    subgraph Side["サイドターゲット（--target 指定時のみ実行・メインに含まれない）"]
        S7["stage7-go128<br/>(Docker linux/arm64)"]
        EL["export-logs<br/>(FROM scratch)"]
        A1["archive-stage1..7<br/>(tar.gz 化)"]
        ES["export-stage1..7 /<br/>export-all-artifacts<br/>(FROM scratch)"]
        S6 -.->|"/out/go のみ"| S7
        A1 --> ES
    end

    S1 -.->|"/out/build.log"| EL
    S7 -.->|"/out/build.log"| EL
    S1 -.->|"/out/go + log"| A1
    S7 -.->|"/out/go + log"| A1
```

#### 設計上の重要ポイント
1. **次ステージには `/out/go` のみ引き継ぐ**
   - 各ステージ内で `/out/build.log` にビルドログを記録する（`set -o pipefail` 必須）。
   - 次のステージは `COPY --from=stageN /out/go /bootstrap` だけを行うため、前段のビルドログ・ソースコード・`tar.gz` は後続ステージのレイヤーに一切混入しない。
2. **通常ビルドでは `archive-stage*` を一切実行しない**
   - `make bootstrap`（`--target=export-bootstrap`）実行時、`tar.gz` 圧縮ステージは到達不能なためスキップされる。
   - 監査・デバッグ時に `make export-logs` や `make export-stage STAGE=stage3` を叩くと、キャッシュ済みの `stage1..6` を再利用して即座にログや `tar.gz` だけを取り出せる。
3. **ベースイメージでの `apt-get` を排除し、完全 `--network=none` を実現**
   - `linux/amd64` ベース（Stage 1〜2）: C コンパイラ・`bash`・`tar`・`sha256sum` がプリインストールされた公式 **`gcc` イメージ（古い安定系、ダイジェスト固定）** を採用する。EOL の Debian イメージで `apt-get` するリスクをなくし、全 `RUN` を `--network=none` で完結させる。
   - `linux/arm64` ベース（Stage 3〜6）: `CGO_ENABLED=0` のため C コンパイラ不要。`debian:bookworm-slim@sha256:...` 等の最小固定イメージをそのまま使用する。
4. **キャッシュ単位の独立性**
   - 各ステージは自分が使う単一のソース tarball のみを `COPY cache/src/${GOXX_TARBALL} /tmp/src.tar.gz` で受け取り、各ステージ専用の `ARG GOXX_SHA256` で検証してから同一 `RUN` 内で展開・ビルド・ソース削除を行う。
   - これにより、将来 `go1.28rc1` → `go1.28.0` へ更新しても **Stage 1〜6 のキャッシュは無効化されない**。

---

## 4. SSOT（`versions.env`）の設計

外部ツール（`jq` 等）に依存せず、`Makefile`・シェルスクリプト・`docker buildx` のすべてから直接参照できる `KEY=VALUE` 形式を採用する。

```dotenv
# ベースイメージ（@sha256:... ダイジェスト固定）
AMD64_BASE_IMAGE=gcc:8.5@sha256:...
ARM64_BASE_IMAGE=debian:bookworm-slim@sha256:...

# 各ステージのバージョン・ファイル名・公式 SHA256
GO14_TARBALL=go1.4-bootstrap-20171003.tar.gz
GO14_URL=https://dl.google.com/go/go1.4-bootstrap-20171003.tar.gz
GO14_SHA256=f4ff5b5eb3a3cae1c993723f3eab519c5bae18866b5e5f96fe1102f0cb5c3e52

GO117_VERSION=1.17.13
GO117_TARBALL=go1.17.13.src.tar.gz
GO117_SHA256=...
# ... Stage 3 (1.20.14) 〜 Stage 7 (1.28rc1 / 1.28.0) まで同様 ...
```

- `Makefile` は `include versions.env` で全変数を読み込み、`docker buildx build` へ `--build-arg` として渡す。
- `scripts/fetch.sh` も `source versions.env` で同じ定義を読み込み、`cache/src/` へダウンロードと SHA256 検証を行う。

---

## 5. `Makefile` ターゲット設計

| ターゲット | 役割 | ネットワーク |
|---|---|---|
| `make fetch` | `versions.env` に基づき全ソース tarball を `cache/src/` へ取得＆SHA256 検証 | あり |
| `make bootstrap` | BuildKit で Stage 1〜6 を実行し、`out/bootstrap/go-darwin-arm64-bootstrap.tar.gz` を出力（`NO_CACHE=1` でキャッシュ無効化） | 遮断（`--network=none`）※初回ベースイメージ pull のみ |
| `make build` | ローカル `darwin/arm64` で Stage 7（Go 1.26 → Go 1.28）をビルドし `out/go1.28-pass1/` へ出力 | なし（`GOTOOLCHAIN=local`, `GOPROXY=off`, `PATH` 隔離） |
| `make verify` | `out/go1.28-pass1` 自身を `GOROOT_BOOTSTRAP` にして `out/go1.28-pass2/` を再ビルドし、主要バイナリの SHA256 完全一致を検証 | なし |
| `make all` | `fetch` → `bootstrap` → `build` → `verify` を一気通貫実行 | - |
| `make export-logs` | サイドターゲット `export-logs` で全段のビルドログを `out/logs/` へ出力 | 遮断 |
| `make export-stage STAGE=stage3` | 指定ステージの `tar.gz` とビルドログを `out/artifacts/` へ出力 | 遮断 |
| `make export-all-artifacts` | 全ステージ（Stage 1〜6）の `tar.gz` とログを `out/artifacts/` へ一括出力 | 遮断 |
| `make clean` | `out/` を削除（`cache/src/` は保持） | - |
| `make distclean` | `out/` と `cache/` を全削除 | - |

---

## 6. ローカル段（Stage 7 + ダブルブートストラップ検証）の汚染防止

`scripts/verify-local.sh`（または `Makefile` からの呼び出し）では、Mac Studio 上にインストール済みの既存 Go（例: `/usr/local/go/bin/go`）が混入しないよう以下を徹底する。

1. **クリーンな `PATH` 構築**: `/usr/bin:/bin:/usr/sbin:/sbin` 等のみで構成し、`command -v go` が空（見つからない）ことを事前アサートする。
2. **ツールチェーン自動取得の禁止**: `GOTOOLCHAIN=local`, `GOPROXY=off`, `GOSUMDB=off` を強制設定する。
3. **パス・環境変数の正規化**:
   - `GOROOT_BOOTSTRAP` には `out/bootstrap/` から展開した `go-darwin-arm64-bootstrap`（Pass 1）または `out/go1.28-pass1`（Pass 2）のみを指定する。
   - Pass 1 と Pass 2 で生成されたツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/darwin_arm64/*`）の SHA256 を比較し、完全一致を検証する（同一の作業パス `out/stage7-work/go` でビルドすることでビルドパス差異による影響を排除）。

---

## 7. 実機検証結果（2026-12-29）

- **環境**: Mac Studio (`Darwin 25.6.0 arm64`) / Colima (Docker Engine 29.2.1 `linux/arm64`)
- **Stage 1〜6 (`make bootstrap`, `--network=none`)**: 成功（所要時間: 10 分 28 秒）
  - エミュレーション区間（Stage 1〜2: `linux/amd64`）: 約 5 分
  - ネイティブ区間（Stage 3〜6: `linux/arm64`）: 約 5 分（1 段あたり約 1 分強）
  - 出力: `out/bootstrap/go-darwin-arm64-bootstrap.tar.gz`（65.6 MB, `go1.26.12 darwin/arm64`）
- **Stage 7 + ダブルブートストラップ (`make verify`, ローカル `darwin/arm64`)**: 成功（所要時間: 1 分 19 秒）
  - Pass 1（`go1.26.12 → go1.28rc1`）と Pass 2（`go1.28rc1 → go1.28rc1`）で全 11 ツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/darwin_arm64/*`）の SHA256 が **ビット単位で完全一致**。
- **運用上の補足（`docker-buildx` の有無）**:
  - `Makefile` は `docker buildx` を優先し、未導入時は legacy `docker build` + `docker cp` へフォールバックする。
  - ただし legacy builder では別 `--target`（`export-logs`, `export-stage` 等）の実行時にキャッシュ共有や DAG 遅延評価が効かず Stage 1 から再ビルドが走るため、サイドターゲットを活用する場合は `docker-buildx` の導入を推奨する。
