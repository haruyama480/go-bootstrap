# ビルドパイプライン管理設計

- **ステータス**: 実装・実機検証完了
- **更新日**: 2027-01-01
- **前提資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [ビルド構成の設計判断](./architecture-decision.md)

---

## 1. 方針のまとめ

| 項目 | 決定内容 |
|---|---|
| **対応プラットフォーム** | macOS (`darwin/arm64`, `darwin/amd64`) および Linux (`linux/amd64`, `linux/arm64`)。`Makefile` が `uname` から自動判定し、単一の `Dockerfile` とスクリプトで処理する |
| **コンテナ段（Stage 1〜7 + `runtime`）管理** | **Docker BuildKit (`docker buildx`) 前提**のマルチステージ `Dockerfile`。全 `RUN` に `--network=none` を明記し、`--output type=local`・DAG 遅延評価・ターゲット横断キャッシュを利用する |
| **途中成果物（`tar.gz`・ログ）の扱い** | ビルド本体のレイヤーには含めず、**ファイル末尾にまとめた Export ターゲット（`FROM scratch`）** として定義し、必要なときだけ `--target` で取り出す |
| **コンテナ内実行用イメージ** | `stage7-target` からビルドキャッシュ・一時ファイルを除外した `/out/go` を独立したベース（`RUNTIME_BASE_IMAGE`）へコピーし、`ca-certificates`・`git`・`gcc`・`libc6-dev` を入れた **`runtime` ステージ**（`make docker-image`）を提供する |
| **全体オーケストレーション** | **ミニマルな `Makefile` ＋ 必要最小限のスクリプト**（外部ツール依存なし、Python 3 標準ライブラリのみ） |
| **バージョン・SHA256 管理（lockfile）** | `versions.env`（KEY=VALUE 形式）をビルド時の単一参照ファイル（lockfile）とし、**`scripts/update-versions.py` 内の固定定義（ベースイメージ・Go 1.4・`BOOTSTRAP_MINORS`）と `go.dev/dl/` 公式 JSON から自動生成**する |
| **汚染防止・オフラインビルド** | ソース取得（`fetch`）とビルドを分離。コンテナビルドは全段 **`RUN --network=none`（かつ `apt-get` ゼロ）**、ローカルビルドは **`PATH` 隔離 + `GOTOOLCHAIN=local` + `GOPROXY=off`** を強制する |
| **再現性検証** | ローカルでの **ダブルブートストラップ一致検証（Check 1）** に加え、**`make.bash -distpack` による Go 公式配布バイナリ SHA256 完全一致検証（Check 2）** をオフラインで実施する |

---

## 2. ディレクトリ構成

```text
go-bootstrap-from-c/
├── versions.env              # ビルド時参照用の lockfile（make update-versions で自動生成）
├── Dockerfile                # BuildKit 必須マルチステージ (Stage 1..7 + runtime + Export Targets)
├── Makefile                  # ホスト OS/Arch 自動判定＋操作インターフェース
├── scripts/
│   ├── update-versions.py    # go.dev/dl/?mode=json&include=all から versions.env を自動生成＆要件チェック
│   ├── fetch.sh              # versions.env の STAGES をループして全ソース tarball を取得＆SHA256 検証
│   └── verify-local.sh       # ローカル Stage 7 ビルド + ダブルブートストラップ検証 + 公式 distpack SHA256 照合
├── doc/
│   ├── bootstrap-requirements.md
│   ├── architecture-decision.md
│   ├── pipeline-design.md    # 本ドキュメント
│   └── upgrade-guide.md      # 新しい Go バージョン追加時のアップデート手順
├── cache/
│   └── src/                  # (.gitignore) 取得・SHA256 検証済みのソース tarball
└── out/                      # (.gitignore) bootstrap / target / distpack / logs / artifacts / verify-report.txt
```

---

## 3. BuildKit マルチステージ DAG 設計

### 3.1 レイヤー分離と遅延評価

BuildKit は **指定した `--target` から到達可能なステージのみを実行する（DAG 遅延評価）** 特性を持つ。`Dockerfile` 上段にビルドチェーン本体（Stage 1〜7 + `runtime`）、下段に `export-*` / `archive-*` ターゲットをまとめることで可視性と保守性を両立している。

```mermaid
flowchart LR
    subgraph Build["ビルドチェーン本体（Dockerfile 上段）"]
        S1["stage1-go14<br/>(linux/amd64)"]
        S2["stage2-go117<br/>(linux/amd64 + linux/BUILD_ARCH)"]
        S2B["stage2-bootstrap<br/>(linux/BUILD_ARCH 昇格)"]
        S3["stage3-go120<br/>(linux/BUILD_ARCH)"]
        S4["stage4-go122<br/>(linux/BUILD_ARCH)"]
        S5["stage5-go124<br/>(linux/BUILD_ARCH)"]
        S6["stage6-go126<br/>(linux/BUILD_ARCH)"]
        PB["pack-host-bootstrap<br/>(go-HOST_GOOS-HOST_GOARCH-bootstrap.tar.gz)"]
        S7["stage7-target<br/>(Docker linux/BUILD_ARCH)"]
        RT["runtime<br/>(make docker-image / 軽量実行イメージ)"]
        S1 -->|"/out/go のみ"| S2 -->|"/out/go"| S2B -->|"/out/go"| S3 -->|"/out/go のみ"| S4 -->|"/out/go のみ"| S5
        S5 -->|"/out/go のみ"| PB
        S5 -.->|"/out/go のみ"| S6 -.->|"/out/go のみ"| S7 -->|"/out/go のみ"| RT
    end

    subgraph Export["Export ターゲット（Dockerfile 下段 / --target 指定時のみ実行）"]
        EB["export-bootstrap<br/>(make bootstrap)"]
        A1["archive-stage1..7<br/>(tar.gz + build.log 化)"]
        ES["export-stage1..7 /<br/>export-all-artifacts"]
        A1 --> ES
    end

    PB --> EB
    S1 -.->|"/out/go + log"| A1
    S7 -.->|"/out/go + log"| A1
```

### 3.2 設計上の重要ポイント

1. **マルチプラットフォーム引数化とステージ記述の統一（単一 `Dockerfile`）**
   - `BUILD_ARCH`（`amd64` / `arm64`）、`BUILD_BASE_IMAGE`、`HOST_GOOS`（`darwin` / `linux`）、`HOST_GOARCH` を `ARG` として受け取る。
   - `linux/amd64` ホストでは Stage 1〜7 すべてを `linux/amd64` ネイティブで実行（エミュレーションゼロ）。
   - `arm64` ホスト（Apple Silicon / Linux `arm64`）では Stage 1〜2 のみ `linux/amd64`、Stage 3 以降は `linux/arm64` ネイティブで実行。
   - **Stage 2〜7 はすべて `./make.bash` ベースの同一パターンで記述を統一** している。`stage6-go126` は純粋な `linux/${BUILD_ARCH}` ネイティブビルドに保ち、ローカル Stage 7 向けのホスト別クロスビルドは `stage5-go124` から分岐した `pack-host-bootstrap` ステージに分離することで、`make docker-image` / `make build-docker` 実行時に不要な `darwin` クロスビルドが走らず `HOST_GOOS` / `HOST_GOARCH` によるキャッシュ汚染も防いでいる。
2. **Stage 2 の Rosetta 2 / QEMU 安定化**
   - `arm64` ホスト上で `linux/amd64` トランスレーション／エミュレーション実行する Go 1.17 では、非同期プリエンプション（`SIGURG`）に起因する間欠的な SIGSEGV が発生し得るため、`stage2-go117` の `ENV` に **`GODEBUG=asyncpreemptoff=1`** を設定している。
3. **実行イメージ（`runtime` ステージ）の分離とベース独立化**
   - ビルドステージ（`stage7-target`）は前段の `COPY /bootstrap`（約 360 MB）や `COPY src.tar.gz`（約 37 MB）が下位レイヤーに残るため約 1.1 GB になる。
   - `stage7-target` 末尾で `pkg/bootstrap`・`pkg/obj`・`src/cmd/dist/dist`・`VERSION.cache`・`/root/.cache` を削除し、かつ `CGO_ENABLED` を未設定のまま `./make.bash` することで、実行環境の C コンパイラ有無に応じて `CGO_ENABLED` が自動決定される公式 Go と同じ挙動にしている。
   - `runtime` ステージはビルド用ベース（`BUILD_*_BASE_IMAGE`）と明確に分離した `RUNTIME_*_BASE_IMAGE` を使い、`ca-certificates`・`git`・`gcc`・`libc6-dev`（`--no-install-recommends`）を導入して外部モジュール・VCS スタンピング・`cgo`・`go test -race` がそのまま動作する実行イメージ（展開約 697 MB / 圧縮約 196 MB）としている。
4. **ベースイメージの固定と Stage 1〜7 の完全 `--network=none`**
   - Stage 1〜2: `gcc:8.5` (`linux/amd64`, `@sha256:...` 固定) — C コンパイラ・`bash`・`tar`・`sha256sum` 同梱。
   - Stage 3〜7 (`BUILD_*_BASE_IMAGE`): `debian:bookworm-slim` (`linux/amd64` / `linux/arm64`, `@sha256:...` 固定) — パッケージ導入ゼロ・全 `RUN --network=none` で Go ツールチェーン本体の完全オフラインビルドを保証。
   - `runtime` (`RUNTIME_*_BASE_IMAGE`): `BUILD_*_BASE_IMAGE` と独立管理し、最小限の `apt-get` のみネットワークを許可（`apt-get` レイヤーを `COPY /usr/local/go` より前に配置して Go 更新時もキャッシュを再利用）。
5. **キャッシュ単位の独立性**
   - 各ステージは自身が使用する単一のソース tarball のみを `COPY` して専用 `ARG` の SHA256 で検証する。`TARGET_VERSION` の更新（例: `1.28rc1` → `1.28.0` → `1.29.0`）を行っても Stage 1〜6 の BuildKit キャッシュは無効化されない。

---

## 4. `versions.env`（lockfile）と自動生成

`versions.env` は `Makefile`（`include`）と `bash`（`source`）の双方から外部ツールなしで直接読める `KEY=VALUE` 形式のビルド時参照用 lockfile とし、**`scripts/update-versions.py` 内の固定定義（ベースイメージダイジェスト・Go 1.4・`BOOTSTRAP_MINORS`）と `https://go.dev/dl/?mode=json&include=all` から決定論的に自動生成**する。

- **固定ベースイメージ**: `GCC_AMD64_BASE_IMAGE`, `BUILD_AMD64_BASE_IMAGE`, `BUILD_ARM64_BASE_IMAGE`, `RUNTIME_AMD64_BASE_IMAGE`, `RUNTIME_ARM64_BASE_IMAGE`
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
| `make bootstrap` | Stage 1〜6 を BuildKit（`--network=none`）でビルドし `out/bootstrap/` へ出力（`NO_CACHE=1` でゼロ再ビルド） | 遮断 |
| `make build` | ローカル `${HOST_GOOS}/${HOST_GOARCH}` で Stage 7（Pass 1）をビルド | なし |
| `make build-docker` | Docker 内で Stage 7（`linux/${BUILD_ARCH}`）まで完結ビルドし `out/docker-target/` へ出力 | 遮断 |
| `make docker-image` | 実行イメージ（`$(IMAGE_NAME):$(IMAGE_TAG)`、デフォルト `go-bootstrap-from-c:<TARGET_VERSION>`）を BuildKit でビルド＆ロード | Stage 1〜7 は遮断 / `runtime` の `apt-get` のみあり |
| `make verify` | ローカルダブルブートストラップ検証（Check 1）＋ 公式 `distpack` SHA256 完全一致検証（Check 2） | なし |
| `make all` | `fetch` → `bootstrap` → `build` → `verify` を一気通貫実行 | - |
| `make export-stage STAGE=stage3` | 指定ステージの `tar.gz` とビルドログを `out/artifacts/` へ出力 | 遮断 |
| `make export-all-artifacts` | 全ステージ（Stage 1〜7）の `tar.gz` とログを `out/artifacts/` へ一括出力 | 遮断 |
| `make clean` / `make distclean` | `out/` のみ削除 / `out/` と `cache/` を全削除 | - |
| `make clean-images` | このリポジトリがビルドした `$(IMAGE_NAME):*` イメージのみ安全に削除 | - |

---

## 6. ローカル段（Stage 7）の汚染防止と 2 段階再現性検証

`scripts/verify-local.sh` は以下の手順でローカル検証を行う。

### 6.1 汚染防止
1. **トラップ付きクリーン `PATH` 構築**: `PATH` を `/usr/bin:/bin:/usr/sbin:/sbin` に絞ったうえで、先頭に一時ディレクトリ（`mktemp -d`、`trap ... EXIT` で自動削除）のダミー `go` / `gofmt`（実行されると即エラー終了するトラップ）を配置する（`build_official_distpack` の `env -i` 内も同様に統一）。これにより Debian/Ubuntu 等の `/usr/bin/go` が存在する Linux 環境でも実行できつつ、万が一ビルド中に素の `go` が呼ばれた場合は即座に検知・失敗させられる。
2. **自動ダウンロードの完全禁止**: `GOTOOLCHAIN=local`, `GOPROXY=off`, `GOSUMDB=off` を強制する。
3. **同一作業パスでのビルド**: Pass 1・Pass 2 ともに固定パス `out/stage7-work/go` でビルドしてから退避し、パス差異によるバイナリ差分を排除する。
4. **ホスト C コンパイラ非依存のための `CGO_ENABLED=0`（Docker Stage 7 / `distpack` との意図的な非対称性）**: ローカル環境には `/usr/bin/cc` が存在するため、`CGO_ENABLED` 未設定でネイティブビルドするとホストの C コンパイラへ依存してしまう。そのためローカル Pass 1・Pass 2 は意図的に `CGO_ENABLED=0` でビルドしている（結果として `out/go<VERSION>-pass2/bin/go` はデフォルト `CGO_ENABLED=0` となるため、手元で cgo ビルドに使う場合は `CGO_ENABLED=1` を明示する。一方、C コンパイラを含まない `BUILD_BASE_IMAGE` でビルドする Docker `stage7-target` および `distpack` は公式 Go と同じく `CGO_ENABLED` 未設定でビルドしている）。

### 6.2 2 段階の再現性チェック（`make verify`）
1. **Check 1: ローカルダブルブートストラップ一致検証**
   - Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）で生成された全ツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/${HOST_GOOS}_${HOST_GOARCH}/*`）の SHA256 を比較し、ビット単位の一致を確認する。
2. **Check 2: Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**
   - Pass 2 のツールチェーンを `GOROOT_BOOTSTRAP` とし、公式 `gorebuild` と同一のクリーン環境（`env -i`, `CGO_ENABLED` 未設定, `GOOS=linux`, `GOARCH=${HOST_GOARCH}`, `GOTOOLCHAIN=local`, `GOPROXY=off`）で `./make.bash -distpack` を実行する。
   - 生成された `go${TARGET_VERSION}.linux-${HOST_GOARCH}.tar.gz` および `go${TARGET_VERSION}.src.tar.gz` の SHA256 が、`versions.env` に記録した `go.dev/dl/` の公式チェックサムと 1 ビットも違わず一致することを完全オフラインで検証する。
   - ※ macOS 向け公式 `darwin-*.tar.gz` 内の実行バイナリには Google の Apple Developer ID コード署名が付与されるため（`gorebuild` 仕様）、公式バイナリをダウンロードせずにアーカイブ全体の SHA256 を照合できるよう署名なしの `linux-${HOST_GOARCH}.tar.gz` を照合対象としている。
