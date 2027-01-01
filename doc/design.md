# 設計ドキュメント（アーキテクチャ選定・パイプライン設計）

- **ステータス**: 採用・実装済み
- **更新日**: 2027-01-01
- **関連資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [新しい Go バージョン追加時のアップデートガイド](./upgrade-guide.md)

---

## 1. 背景と技術的制約

本リポジトリの目的は、**最新の Go（現在は Go 1.28）を C コンパイラからゼロから段階的にビルド（ブートストラップ）し、公式配布アーカイブとのビット完全一致まで再現的に検証できるようにすること**である。対象環境は **macOS / Linux（`arm64` / `amd64`）** とする。

Go 1.4 〜 Go 1.28 の全 7 段階および再現性検証を実現するにあたり、以下の技術的制約が存在する。

1. **アーキテクチャ対応開始バージョンの壁**
   - Go 1.4 は `linux/arm64` に非対応（対応 ARM は AArch32 の `linux/arm` のみで、Apple Silicon ではハードウェア実行不可）のため、Go 1.4 のビルド・実行は **`linux/amd64` コンテナ** に委ねる。
   - Go 1.5 以降で `linux/arm64` をサポート（[Go 1.5 Release Notes](https://go.dev/doc/go1.5)）。
2. **現代の C コンパイラで Go 1.4 をビルドできない問題**
   - `go1.4-bootstrap-20171003` は 2014 年当時の C コードベースであり、現代の Apple Clang 17 や GCC 13/14+ では C23 デフォルト化（`bool` typedef 衝突）や暗黙宣言チェック・`-Werror` で失敗する。
   - 古い GCC を同梱したダイジェスト固定コンテナ（`gcc:8.5` `linux/amd64`）内で `CGO_ENABLED=0` ビルドすることで、`apt-get` ゼロかつ再現的に解決する。
3. **ホスト環境差異・汚染リスク**
   - 最終段や検証をホスト OS 上で実行すると、ホスト既存の `/usr/bin/go` 混入、`/usr/bin/cc` 干渉による `CGO_ENABLED` の非対称性、macOS の `LC_UUID` 欠如（[golang/go#68678](https://github.com/golang/go/issues/68678), [golang/go#69987](https://github.com/golang/go/issues/69987)）や Xcode 更新耐性、公式 `darwin-*.tar.gz` のコード署名差異、`/tmp` の `noexec` マウントなどホスト個体差への防御コードが肥大化する。

---

## 2. アーキテクチャ選定（ADR）

| 観点 | 案 A: Docker ハイブリッド（Stage 1〜6 Docker ＋ Stage 7 ローカル検証） | 案 B: Go 1.4 のみ Docker、Go 1.17〜1.28 をローカル実行 | 案 C（採用）: 完全コンテナ完結（Docker BuildKit マルチステージ） |
|---|---|---|---|
| **エミュレーション範囲（`arm64` ホスト時）** | Stage 1 (`1.4`) + Stage 2 のみ | Stage 1 (`1.4`) + Stage 2 のみ | **Stage 1 (`1.4`) + Stage 2 のみ（最小限）** |
| **ネイティブ実行** | Stage 3〜6 を `linux/${BUILD_ARCH}`、Stage 7 をホスト OS | Stage 3〜7 をすべてホスト OS | **Stage 3〜7 + `verify` をすべて `linux/${BUILD_ARCH}` ネイティブ** |
| **再現性・環境隔離** | 中〜高（ローカル段にホスト差異対策が必要） | 低い（OS / Xcode 更新で過去段が壊れやすい） | **非常に高い（全段 `--network=none`・ホスト依存ゼロ）** |
| **コードのシンプルさ** | 複雑（ホスト側検証スクリプト・OS 別分岐・クロス用段が必要） | 複雑（過去段のワークアラウンドが煩雑） | **最もシンプル（`Dockerfile` 一直線・パラメータは `BUILD_ARCH` のみ）** |
| **ローカルでの Go 利用** | ローカル出力バイナリまたは `runtime` イメージ | ローカル出力バイナリ | **`runtime` イメージ（`make docker-image`）でそのまま利用可能** |

### 採用理由（案 C）

1. **ホスト依存と複雑性を徹底的に排除できる**: ホスト側検証スクリプト・`PATH` 隔離・`/usr/bin/go` 対策・`CGO_ENABLED` 非対称性・ホスト OS 別分岐がすべて不要になり、`BUILD_ARCH`（`arm64` / `amd64`）のみで macOS・Linux の双方で同一のパイプラインが動く。
2. **ネイティブ速度と厳密な再現性を両立できる**: `arm64` ホストでは Stage 1〜2 のみ Rosetta 2 / QEMU、Stage 3 以降はすべて `linux/arm64` ネイティブ実行。`amd64` ホストでは全段ネイティブ実行（エミュレーションゼロ）。
3. **公式 `gorebuild` と同条件でオフライン完全一致検証ができる**: C コンパイラを含まない `debian:bookworm-slim`（`--network=none`）内で Pass 1・Pass 2・`make.bash -distpack` を連続実行し、`go.dev/dl/` の公式 SHA256 とのビット完全一致を証明できる。

---

## 3. BuildKit マルチステージ DAG と設計ポイント

BuildKit（`docker buildx`）の **DAG 遅延評価（指定した `--target` から到達可能なステージのみ実行）** を活かし、`Dockerfile` 上段に一直線のビルド・検証本体、下段に `export-*` / `archive-*` ターゲットをまとめている。

```mermaid
flowchart LR
    subgraph Build["ビルド＆検証本体（Dockerfile 上段 / Stage 1..7・verify は --network=none）"]
        S1["stage1-go14<br/>(linux/amd64)"]
        S2["stage2-go117<br/>(linux/amd64 + linux/BUILD_ARCH)"]
        S2B["stage2-bootstrap<br/>(linux/BUILD_ARCH 昇格)"]
        S3["stage3-go120<br/>(linux/BUILD_ARCH)"]
        S4["stage4-go122<br/>(linux/BUILD_ARCH)"]
        S5["stage5-go124<br/>(linux/BUILD_ARCH)"]
        S6["stage6-go126<br/>(linux/BUILD_ARCH)"]
        S7["stage7-target<br/>(linux/BUILD_ARCH, Pass 1)"]
        V["verify<br/>(Pass 2 + -distpack SHA256 照合)"]
        RT["runtime<br/>(make docker-image / 実用実行イメージ)"]
        S1 -->|"/out/go のみ"| S2 -->|"/out/go"| S2B -->|"/out/go"| S3 -->|"/out/go のみ"| S4 -->|"/out/go のみ"| S5 -->|"/out/go のみ"| S6 -->|"/out/go のみ"| S7
        S7 -->|"/out/go のみ"| V
        S7 -.->|"/out/go のみ"| RT
    end

    subgraph Export["Export ターゲット（Dockerfile 下段 / --target 指定時のみ実行）"]
        EV["export-verify<br/>(make verify)"]
        A1["archive-stage1..7<br/>(tar.gz + build.log 化)"]
        ES["export-stage1..7 /<br/>export-all-artifacts"]
        A1 --> ES
    end

    V --> EV
    S1 -.->|"/out/go + log"| A1
    S7 -.->|"/out/go + log"| A1
```

### 設計上の重要ポイント

1. **`BUILD_ARCH` 単一パラメータ化と Stage 2 クロス昇格**
   - プラットフォーム引数は `BUILD_ARCH`（`amd64` / `arm64`）のみで、ホスト OS に依存する分岐を持たない。
   - Stage 2〜7 はすべて `./make.bash` ベースの同一パターンで統一し、唯一のクロス境界である Stage 2 のみ後段 `stage2-bootstrap` で `linux/${BUILD_ARCH}` 向け `bin/` へ昇格して Stage 3 以降をネイティブ実行へ移行する。
2. **Stage 2 の Rosetta 2 / QEMU 安定化**
   - `arm64` ホスト上で `linux/amd64` トランスレーション／エミュレーション実行する Go 1.17 では、非同期プリエンプション（`SIGURG`）起因の間欠的な SIGSEGV を防ぐため、`stage2-go117` に **`GODEBUG=asyncpreemptoff=1`** を設定している。
3. **ベースイメージ固定と完全オフライン範囲**
   - Stage 1〜2: `gcc:8.5`（`linux/amd64`, `@sha256:...` 固定）— C コンパイラ・`bash`・`tar`・`sha256sum` 同梱。
   - Stage 3〜7・`verify`（`BUILD_*_BASE_IMAGE`）: `debian:bookworm-slim`（`linux/amd64` / `linux/arm64`, `@sha256:...` 固定）— パッケージ導入ゼロ・全 `RUN --network=none` で完全オフラインを保証。
   - `runtime`（`RUNTIME_*_BASE_IMAGE`）: ビルド用ベースと独立管理し、最小限の `apt-get` のみネットワークを許可（`apt-get` レイヤーを `COPY /usr/local/go` より前に配置して Go 更新時もキャッシュを再利用）。
4. **`stage7-target` と `runtime` の分離**
   - `stage7-target` 末尾で `pkg/bootstrap`・`pkg/obj`・`src/cmd/dist/dist`・`VERSION.cache`・`/root/.cache` を削除し、`CGO_ENABLED` を未設定のまま `./make.bash` することで、実行環境の C コンパイラ有無に応じて `CGO_ENABLED` が自動決定される公式 Go と同じ挙動にしている。
   - `runtime` ステージは `/out/go` のみをコピーし、通常の Go ビルド・テスト（外部モジュール・VCS・`cgo`・`-race` 等）がそのまま動く実用イメージとしている（導入パッケージの詳細は `Dockerfile` を参照）。
5. **キャッシュ単位の独立性**
   - 各ステージは自身が使用する単一のソース tarball のみを `COPY` して専用 `ARG` の SHA256 で検証する（`.dockerignore` で `cache/src/*.tar.gz` のみをコンテキスト転送）。`TARGET_VERSION` の更新（例: `1.28rc1` → `1.28.0` → `1.29.0`）を行っても Stage 1〜6 の BuildKit キャッシュは無効化されない。

---

## 4. `versions.env`（lockfile）と自動生成

`versions.env` は `Makefile`（`include`）と `bash`（`source`）の双方から外部ツールなしで直接読める `KEY=VALUE` 形式のビルド時参照用 lockfile とし、**`scripts/update-versions.py` 内の固定定義（ベースイメージダイジェスト・Go 1.4・`BOOTSTRAP_MINORS`）と `https://go.dev/dl/?mode=json&include=all` から決定論的に自動生成**する。

- **固定ベースイメージ**: `GCC_AMD64_BASE_IMAGE`, `BUILD_AMD64_BASE_IMAGE`, `BUILD_ARM64_BASE_IMAGE`, `RUNTIME_AMD64_BASE_IMAGE`, `RUNTIME_ARM64_BASE_IMAGE`
- **ステージ一覧**: `STAGES=GO14,GO117,GO120,GO122,GO124,GO126,TARGET`（`scripts/fetch.sh` が動的ループするため、将来 Stage が増えても `fetch.sh` は編集不要）
- **最終ターゲット変数**: `TARGET_VERSION`, `TARGET_TARBALL`, `TARGET_URL`, `TARGET_SHA256`（パッチ更新・RC→正式版・奇数マイナー更新は `make update-versions` のみで完結）
- **公式バイナリ照合用チェックサム**: `TARGET_OFFICIAL_LINUX_AMD64_*` / `TARGET_OFFICIAL_LINUX_ARM64_*`
- **ブートストラップ要件自動チェック**: Go のローリングポリシー（$M = N - 2$ 偶数切り捨て）を計算し、`BOOTSTRAP_MINORS` では不足する場合（例: Go 1.30 に対して Go 1.28 段がない場合）はエラーで手順を案内する。

---

## 5. 2 段階再現性検証（`verify` ステージ）

`Dockerfile` の `verify` ステージは `BUILD_BASE_IMAGE`（Go・C コンパイラ非同梱）および `RUN --network=none` の完全隔離環境で以下 2 つの再現性チェックを実行し、結果を `out/verify/verify-report.txt`（および `pass1.sha256`, `pass2.sha256`, 各ビルドログ）へ出力する。

1. **Check 1: ダブルブートストラップ一致検証（Pass 1 vs Pass 2）**
   - `stage7-target`（Pass 1: `Go 1.26 → Target`）を `/bootstrap` に配置し、Pass 1 と完全に同じ作業パス `/out/go`・同じ環境変数（`GOTOOLCHAIN=local`, `GOPROXY=off`, `GOSUMDB=off`, `TZ=UTC`, `LC_ALL=C`, `CGO_ENABLED` 未設定）で Pass 2（`Target → Target`）をビルドする。
   - Pass 1 と Pass 2 で生成された全ツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/linux_${BUILD_ARCH}/*`）の SHA256 を `diff -u` で比較し、ビット単位の完全一致を確認する。
2. **Check 2: Go 公式配布バイナリ SHA256 完全一致検証（`make.bash -distpack`）**
   - Pass 2 のツールチェーン（`/out/go`）を `GOROOT_BOOTSTRAP` とし、公式 `gorebuild` と同一のクリーン環境（`env -i`, `CGO_ENABLED` 未設定, `GOOS=linux`, `GOARCH=${BUILD_ARCH}`, `GOTOOLCHAIN=local`, `GOPROXY=off`）で `./make.bash -distpack` を実行する。
   - 生成された `go${TARGET_VERSION}.linux-${BUILD_ARCH}.tar.gz` および `go${TARGET_VERSION}.src.tar.gz` の SHA256 が、`versions.env` に記録した `go.dev/dl/` の公式チェックサムと 1 ビットも違わず一致することを完全オフラインで検証する（[Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild)）。

---

## 6. 参考リンク

- [Installing Go from source](https://go.dev/doc/install/source) — `GOROOT_BOOTSTRAP` およびソースビルドの公式解説
- [Go 1.5 Release Notes](https://go.dev/doc/go1.5) — `linux/arm64` サポート開始
- [golang/go#68678](https://github.com/golang/go/issues/68678) — cmd/link: LC_UUID not generated by go linker, resulting in failure to access local network on macOS
- [golang/go#69987](https://github.com/golang/go/issues/69987) — cmd/link: emit LC_UUID for internal link on Mac（Go 1.24 で対応）
- [Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild) — Go ツールチェーンの再現ビルド設計
