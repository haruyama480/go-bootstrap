# ビルドパイプライン管理設計

- **ステータス**: 実装・実機検証完了
- **更新日**: 2026-12-30
- **前提資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [ビルド構成の設計判断](./architecture-decision.md)

---

## 1. 方針のまとめ

| 項目 | 決定内容 |
|---|---|
| **対応プラットフォーム** | macOS (`darwin/arm64`, `darwin/amd64`) および Linux (`linux/amd64`, `linux/arm64`)。`Makefile` が `uname` から自動判定し、単一の `Dockerfile` とスクリプトで処理する |
| **コンテナ段（Stage 1〜6 / 7）管理** | **Docker BuildKit マルチステージ `Dockerfile`**（legacy `docker build` フォールバック対応） |
| **途中成果物（`tar.gz`・ログ）の扱い** | メインチェーンのレイヤーには含めず、**サイドターゲット（`FROM scratch`）** として分岐定義し、必要なときだけ `--target` で取り出す |
| **全体オーケストレーション** | **ミニマルな `Makefile` ＋ 必要最小限のスクリプト**（外部ツール依存なし、Python 3 標準ライブラリのみ） |
| **バージョン・SHA256 管理（SSOT）** | `versions.env`（KEY=VALUE 形式）を単一の定義源とし、**`scripts/update-versions.py`（`make update-versions`）で `go.dev/dl/` 公式 JSON から自動生成**する |
| **汚染防止・オフラインビルド** | ソース取得（`fetch`）とビルドを分離。コンテナビルドは全段 **`--network=none`（かつ `apt-get` ゼロ）**、ローカルビルドは **`PATH` 隔離 + `GOTOOLCHAIN=local` + `GOPROXY=off`** を強制する |
| **再現性検証** | ローカルでの **ダブルブートストラップ一致検証（Check 1）** に加え、**`make.bash -distpack` による Go 公式配布バイナリ SHA256 完全一致検証（Check 2）** をオフラインで実施する |

---

## 2. ディレクトリ構成

```text
go-bootstrap/
├── versions.env              # SSOT（make update-versions で自動生成）
├── Dockerfile                # マルチプラットフォーム BuildKit マルチステージ (Stage 1..7 + サイドターゲット)
├── Makefile                  # ホスト OS/Arch 自動判定＋操作インターフェース
├── scripts/
│   ├── update-versions.py    # go.dev/dl/?mode=json&include=all から versions.env を自動生成＆要件チェック
│   ├── fetch.sh              # versions.env の STAGES をループして全ソース tarball を取得＆SHA256 検証
│   └── verify-local.sh       # ローカル Stage 7 ビルド + ダブルブートストラップ検証 + 公式 distpack SHA256 照合
├── doc/
│   ├── bootstrap-requirements.md
│   ├── architecture-decision.md
│   └── pipeline-design.md    # 本ドキュメント
├── cache/
│   └── src/                  # (.gitignore) 取得・SHA256 検証済みのソース tarball
└── out/                      # (.gitignore) bootstrap / target / distpack / logs / artifacts / verify-report.txt
```

---

## 3. BuildKit マルチステージ DAG 設計

### 3.1 レイヤー分離と遅延評価（サイドターゲット設計）

BuildKit は **指定した `--target` から到達可能なステージのみを実行する（DAG 遅延評価）** 特性を持つ。メインのブートストラップチェーンと、Docker 版最終段・途中成果物（`tar.gz`・ログ）の取得ターゲットを構造的に分離している。

```mermaid
flowchart LR
    subgraph Main["メインチェーン（make bootstrap で実行される範囲）"]
        S1["stage1-go14<br/>(linux/amd64)"]
        S2["stage2-go117<br/>(linux/amd64 + linux/BUILD_ARCH)"]
        S2B["stage2-bootstrap<br/>(linux/BUILD_ARCH 昇格)"]
        S3["stage3-go120<br/>(linux/BUILD_ARCH)"]
        S4["stage4-go122<br/>(linux/BUILD_ARCH)"]
        S5["stage5-go124<br/>(linux/BUILD_ARCH)"]
        S6["stage6-go126<br/>(linux/BUILD_ARCH + HOST target)"]
        PB["pack-host-bootstrap<br/>(go-HOST_GOOS-HOST_GOARCH-bootstrap.tar.gz)"]
        EB["export-bootstrap<br/>(FROM scratch)"]
        S1 -->|"/out/go のみ"| S2 -->|"/out/go"| S2B -->|"/out/go"| S3 -->|"/out/go のみ"| S4 -->|"/out/go のみ"| S5 -->|"/out/go のみ"| S6 -->|"/out/go"| PB --> EB
    end

    subgraph Side["サイドターゲット（--target 指定時のみ実行・メインに含まれない）"]
        S7["stage7-target<br/>(Docker linux/BUILD_ARCH)"]
        A1["archive-stage1..7<br/>(tar.gz + build.log 化)"]
        ES["export-stage1..7 /<br/>export-all-artifacts<br/>(FROM scratch)"]
        S6 -.->|"/out/go のみ"| S7
        A1 --> ES
    end

    S1 -.->|"/out/go + log"| A1
    S7 -.->|"/out/go + log"| A1
```

### 3.2 設計上の重要ポイント

1. **マルチプラットフォーム引数化とステージ記述の統一（単一 `Dockerfile`）**
   - `BUILD_ARCH`（`amd64` / `arm64`）、`BUILD_BASE_IMAGE`、`HOST_GOOS`（`darwin` / `linux`）、`HOST_GOARCH` を `ARG` として受け取る。
   - `linux/amd64` ホストでは Stage 1〜7 すべてを `linux/amd64` ネイティブで実行（エミュレーションゼロ）。
   - `arm64` ホスト（Mac Studio / Linux `arm64`）では Stage 1〜2 のみ `linux/amd64`、Stage 3 以降は `linux/arm64` ネイティブで実行。
   - **Stage 2〜7 はすべて `./make.bash` ベースの同一パターンで記述を統一** しており、クロス境界である Stage 2（`stage2-bootstrap`）と Stage 6（`pack-host-bootstrap`）も対称な後段ステージでターゲット向け `bin/` 昇格と `pkg/bootstrap`・`pkg/obj` の削除を行う（Go 付属の `bootstrap.bash` が行う不要な `bzip2 -9` 圧縮も回避でき、`bzip2` 非同梱の `debian:bookworm-slim` でもそのまま動作する）。
2. **Stage 2 の Rosetta 2 / QEMU 安定化**
   - `arm64` ホスト上で `linux/amd64` トランスレーション／エミュレーション実行する Go 1.17 では、非同期プリエンプション（`SIGURG`）に起因する間欠的な SIGSEGV が発生し得るため、`stage2-go117` の `ENV` に **`GODEBUG=asyncpreemptoff=1`** を設定している。
3. **次ステージへの引き継ぎ最小化とサイドターゲットを末尾にまとめる理由**
   - 各ステージは `SHELL ["/bin/bash", "-euo", "pipefail", "-c"]` で `/out/build.log` にログを残すが、次ステージは `COPY --from=stageN /out/go /bootstrap` のみを行うため、ログや前段のソースは後続レイヤーに混入しない。
   - BuildKit (`docker-buildx`) なら `--target` から到達するステージしか実行されないが、**BuildKit 非使用（legacy `docker build`）環境では `Dockerfile` を上から `--target` まで線形にすべて実行する**。そのため、`archive-stage1..7` / `export-stage1..7` / `export-all-artifacts` はすべて `export-bootstrap` より下にまとめて配置し、legacy 環境でも `make bootstrap` 時に不要な `tar.gz` 圧縮が走らないようにしている。
4. **ベースイメージの固定と `apt-get` ゼロ**
   - Stage 1〜2: `gcc:8.5` (`linux/amd64`, `@sha256:...` 固定) — C コンパイラ・`bash`・`tar`・`sha256sum` 同梱。
   - Stage 3〜7: `debian:bookworm-slim` (`linux/amd64` / `linux/arm64`, `@sha256:...` 固定) — `CGO_ENABLED=0` のため C コンパイラ不要。
   - コンテナ内でパッケージ導入を一切行わないため、全段 `--network=none` で再現可能。
5. **キャッシュ単位の独立性**
   - 各ステージは自身が使用する単一のソース tarball のみを `COPY` して専用 `ARG` の SHA256 で検証する。`TARGET_VERSION` の更新（例: `1.28rc1` → `1.28.0` → `1.29.0`）を行っても Stage 1〜6 のキャッシュは無効化されない。

---

## 4. SSOT（`versions.env`）と自動生成

`versions.env` は `Makefile`（`include`）と `bash`（`source`）の双方から外部ツールなしで直接読める `KEY=VALUE` 形式とし、**`scripts/update-versions.py` により `https://go.dev/dl/?mode=json&include=all` から決定論的に自動生成**する。

- **固定ベースイメージ**: `GCC_AMD64_BASE_IMAGE`, `LINUX_AMD64_BASE_IMAGE`, `LINUX_ARM64_BASE_IMAGE`
- **ステージ一覧**: `STAGES=GO14,GO117,GO120,GO122,GO124,GO126,TARGET`（`scripts/fetch.sh` がカンマ分割して動的ループするため、将来 Stage が増えても `fetch.sh` は編集不要）
- **最終ターゲット変数**: `TARGET_VERSION`, `TARGET_TARBALL`, `TARGET_URL`, `TARGET_SHA256`（バージョン番号をハードコードしないことで、パッチ更新・RC→正式版・奇数マイナー更新は `make update-versions` のみで完結）
- **公式バイナリ照合用チェックサム**: `TARGET_OFFICIAL_LINUX_AMD64_*` / `TARGET_OFFICIAL_LINUX_ARM64_*`
- **ブートストラップ要件自動チェック**: `scripts/update-versions.py` が Go のローリングポリシー（$M = N - 2$ 偶数切り捨て）を計算し、定義済み `BOOTSTRAP_MINORS` では不足する場合（例: Go 1.30 に対して Go 1.28 段がない場合）は明示的なエラーで手順を案内する。

---

## 5. `Makefile` ターゲット一覧

| ターゲット | 役割 | ネットワーク |
|---|---|---|
| `make update-versions [TARGET=latest\|latest-stable\|1.28.0]` | `go.dev/dl/` 公式 JSON から `versions.env` を自動再生成 | あり |
| `make check-versions [TARGET=latest]` | `versions.env` が最新かチェック（変更なし、差分があれば終了コード 1） | あり |
| `make fetch` | `versions.env` の全ソース tarball を `cache/src/` へ取得＆SHA256 検証 | あり |
| `make pull-base` | 対象 `BUILD_ARCH` 用の固定ベースイメージを事前取得 | あり |
| `make bootstrap` | Stage 1〜6 を Docker（`--network=none`）でビルドし `out/bootstrap/` へ出力（`NO_CACHE=1` でゼロ再ビルド） | 遮断 |
| `make build` | ローカル `${HOST_GOOS}/${HOST_GOARCH}` で Stage 7（Pass 1）をビルド | なし |
| `make build-docker` | Docker 内で Stage 7（`linux/${BUILD_ARCH}`）まで完結ビルドし `out/docker-target/` へ出力 | 遮断 |
| `make verify` | ローカルダブルブートストラップ検証（Check 1）＋ 公式 `distpack` SHA256 完全一致検証（Check 2） | なし |
| `make all` | `fetch` → `bootstrap` → `build` → `verify` を一気通貫実行 | - |
| `make export-stage STAGE=stage3` | 指定ステージの `tar.gz` とビルドログを `out/artifacts/` へ出力 | 遮断 |
| `make export-all-artifacts` | 全ステージ（Stage 1〜7）の `tar.gz` とログを `out/artifacts/` へ一括出力 | 遮断 |
| `make clean` / `make distclean` | `out/` のみ削除 / `out/` と `cache/` を全削除 | - |

---

## 6. ローカル段（Stage 7）の汚染防止と 2 段階再現性検証

`scripts/verify-local.sh` は以下の手順でローカル検証を行う。

### 6.1 汚染防止
1. **クリーンな `PATH` 構築**: `PATH="/usr/bin:/bin:/usr/sbin:/sbin"` に限定し、`command -v go` が空であることを事前アサートしてホストの既存 Go 混入を防止する。
2. **自動ダウンロードの完全禁止**: `GOTOOLCHAIN=local`, `GOPROXY=off`, `GOSUMDB=off` を強制する。
3. **同一作業パスでのビルド**: Pass 1・Pass 2 ともに固定パス `out/stage7-work/go` でビルドしてから退避し、パス差異によるバイナリ差分を排除する。

### 6.2 2 段階の再現性チェック（`make verify`）
1. **Check 1: ローカルダブルブートストラップ一致検証**
   - Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）で生成された全ツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/${HOST_GOOS}_${HOST_GOARCH}/*`）の SHA256 を比較し、ビット単位の一致を確認する。
2. **Check 2: Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**
   - Pass 2 のツールチェーンを `GOROOT_BOOTSTRAP` とし、公式 `gorebuild` と同一のクリーン環境（`env -i`, `CGO_ENABLED` 未設定, `GOOS=linux`, `GOARCH=${HOST_GOARCH}`, `GOTOOLCHAIN=local`, `GOPROXY=off`）で `./make.bash -distpack` を実行する。
   - 生成された `go${TARGET_VERSION}.linux-${HOST_GOARCH}.tar.gz` および `go${TARGET_VERSION}.src.tar.gz` の SHA256 が、`versions.env` に記録した `go.dev/dl/` の公式チェックサムと 1 ビットも違わず一致することを完全オフラインで検証する。
   - ※ macOS 向け公式 `darwin-*.tar.gz` 内の実行バイナリには Google の Apple Developer ID コード署名が付与されるため（`gorebuild` 仕様）、公式バイナリをダウンロードせずにアーカイブ全体の SHA256 を照合できるよう署名なしの `linux-${HOST_GOARCH}.tar.gz` を照合対象としている。

---

## 7. 実機検証結果（2026-12-30）

- **環境**: Mac Studio (`Darwin 25.6.0 arm64`) / Colima (Docker Engine 29.2.1 `linux/arm64`, Rosetta 2 for Linux 有効)
- **`make bootstrap`**（Stage 1〜6, `--network=none`）: PASS（所要時間: 7 分 34 秒、Stage 3〜5 キャッシュ利用時 / フルビルド時 約 10 分 28 秒）
  - Stage 2 の `GODEBUG=asyncpreemptoff=1` により Rosetta 2 上でも安定動作。
  - 出力: `out/bootstrap/go-darwin-arm64-bootstrap.tar.gz`（65.6 MB, `go1.26.12 darwin/arm64`）
- **`make build-docker`**（Docker Stage 7, `linux/arm64`, `--network=none`）: PASS
  - 出力: `out/docker-target/stage7-target.tar.gz`（69 MB, `go1.28rc1 linux/arm64`）＋ `stage7-target.log`
- **`make verify`**（ローカル `darwin/arm64`, 完全オフライン）: PASS（所要時間: 2 分 6 秒）
  - **Check 1**: Pass 1 / Pass 2 の全 11 ツールチェーンバイナリがビット単位で完全一致。
  - **Check 2**: 再パッケージした `go1.28rc1.linux-arm64.tar.gz` が公式 SHA256 `75498418ef33eb9bc372edc6da2844ab06e6b3e88ddec5bf095168ef998e1e7a` と完全一致、`go1.28rc1.src.tar.gz` も公式 SHA256 `5a3034baa92b62f89165c62094a346343438bf57eb6938ef60767835da2dddc2` と完全一致。
- **運用上の補足（`docker-buildx` の有無）**:
  - `Makefile` は `docker buildx` を優先し、未導入時は legacy `docker build` + `docker cp`（`dev/ etc/ proc/ sys/` 掃除込み）へフォールバックする。
  - ただし legacy builder では別 `--target` 間でキャッシュ共有や DAG 遅延評価が効かないため、サイドターゲット（`export-stage`, `export-all-artifacts` 等）を高速に使う場合は `docker-buildx` の導入を推奨する。
