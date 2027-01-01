# ビルド構成の設計判断

- **ステータス**: 採用・実装済み（案 A をベースに Linux `amd64` / `arm64`・BuildKit 前提・軽量 `runtime` イメージにも対応）
- **更新日**: 2027-01-01
- **前提資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [ビルドパイプライン管理設計](./pipeline-design.md)

---

## 1. 背景と目的

本リポジトリの目的は、**最新の Go（現在は Go 1.28）を C コンパイラからゼロから段階的にビルド（ブートストラップ）し、その過程と成果物を再現的に検証できるようにすること**である。

主対象は **Apple Silicon（`darwin/arm64`）** としつつ、**Linux（`linux/amd64`, `linux/arm64`）** でも同一の設計で動作することを目指す（Windows は対象外とし、Unix 系に絞ることで構造をシンプルに保つ）。

- **主検証ホスト環境（2026-12-30 確認時点）**:
  - OS / Arch: macOS (`Darwin 25.6.0`, `arm64`)
  - Host C コンパイラ: Apple clang 17.0.0
  - コンテナランタイム: Docker 29.1.3 / Colima（Rosetta 2 for Linux 有効）

設計にあたっては、**「ホストのアーキテクチャでネイティブ実行できる部分は極力ネイティブ性能を活かしつつ、古い Go や最新 macOS との互換性問題・再現性劣化を招く部分は固定 Linux コンテナへ隔離する」** 方針を採った。

---

## 2. 設計上の技術的制約・考慮事項

Go 1.4 〜 Go 1.28 の全 7 段階を実行するにあたり、以下の 4 つの制約が存在する。

### 2.1 アーキテクチャ対応開始バージョンの壁
- **Go 1.4**: `darwin/arm64` にも **`linux/arm64` にも非対応**。
  - 対応する ARM は 32bit (`linux/arm`) のみだが、Apple Silicon はハードウェアとして AArch32 を実行できないためエミュレーションが必須になる。
  - したがって、Go 1.4 のビルドおよび実行は **`linux/amd64` コンテナ** に委ねる（`arm64` ホストでは Rosetta 2 / QEMU 経由、`linux/amd64` ホストではネイティブ実行）。
- **Go 1.5 以降**: `linux/arm64` をサポート（[Go 1.5 Release Notes](https://go.dev/doc/go1.5)）。
- **Go 1.16 以降**: `darwin/arm64`（Apple Silicon）を正式サポート（[Go 1.16 Release Notes](https://go.dev/doc/go1.16)）。

### 2.2 現代の C コンパイラで Go 1.4 をビルドできない問題
- `go1.4-bootstrap-20171003` は 2014 年当時の C コードベースであり、現代の Apple Clang 17 や GCC 13/14+ では C23 デフォルト化（`bool` typedef 衝突）や暗黙宣言チェック・`-Werror` によりビルドが失敗する。
- 古い GCC を同梱したダイジェスト固定コンテナイメージ（`gcc:8.5` `linux/amd64`）内で `CGO_ENABLED=0` として隔離ビルドすることで、`apt-get` ゼロかつ再現的に解決する。

### 2.3 最新 macOS 上で古い Go（1.17 〜 1.23）を直接実行するリスク
Go 1.16 以降は `darwin/arm64` 対応だが、最新の macOS（macOS 15 以降 / 現在の `Darwin 25.6.0`）上でのネイティブ実行には大きな互換性リスクがある。

- **`LC_UUID` ロードコマンド欠如問題**:
  - Go 1.23 以前の内部リンカ（`CGO_ENABLED=0`）は Mach-O バイナリに `LC_UUID` をデフォルト付与しない。
  - macOS 15 以降の `dyld` やシステム機構は `LC_UUID` 欠如に対して厳格であり、異常終了等の原因となる（[golang/go#68678](https://github.com/golang/go/issues/68678), [golang/go#69987](https://github.com/golang/go/issues/69987)）。
  - 内部リンカによる `LC_UUID` デフォルト付与は **Go 1.24 から**（一部 1.23 バックポート: [golang/go#69992](https://github.com/golang/go/issues/69992)）。
- **Xcode / Apple Clang リンカ（`ld_prime`）との非互換**:
  - 外部リンカへ切り替えても、Apple Clang 17 のリンカは Go 1.17〜1.21 時代のフラグ・オブジェクトと非互換になりやすい。
- **将来的な再現性の劣化**:
  - ホスト macOS / Command Line Tools の更新のたびに過去段のビルドが壊れるリスクを抱えることになる。

### 2.4 `make.bash` によるクロスブートストラップと後段昇格の統一
- `linux/amd64` 上の Go 1.4 から `GOOS=linux GOARCH=${BUILD_ARCH} ./make.bash` を実行し、後段ステージ（`stage2-bootstrap`）でターゲット向け `bin/` へ昇格すれば、**Stage 2（Go 1.17.x）で直ちにホストと同アーキテクチャの `linux/${BUILD_ARCH}` ネイティブ実行へ移行**できる。
- 同様に、ローカル Stage 7 向けのホスト別ブートストラップは `stage5-go124` から分岐した `pack-host-bootstrap` ステージで `GOOS=${HOST_GOOS} GOARCH=${HOST_GOARCH} ./make.bash` を実行し、ターゲット向け `bin/` 昇格・パッケージングを行う。Docker 向け本線（`stage6-go126` → `stage7-target`）から分離することで、`make docker-image` / `make build-docker` 時に不要なクロスビルドを走らせずキャッシュも共有でき、`bzip2` 非同梱の `debian:bookworm-slim` でもそのまま動作する。

---

## 3. 検討した構成案と比較

| 観点 | 案 A（採用）: Docker ハイブリッド (`linux/amd64` → `linux/${BUILD_ARCH}`) ＋ 最終段ローカル検証 | 案 B: Go 1.4 のみ Docker、Go 1.17〜1.28 をローカル `darwin/arm64` | 案 C: 完全コンテナ完結（Docker BuildKit マルチステージ） |
|---|---|---|---|
| **エミュレーション範囲（`arm64` ホスト時）** | Stage 1 (`1.4`) + Stage 2 のみ（最小限） | Stage 1 (`1.4`) + Stage 2 のみ | Stage 1 (`1.4`) + Stage 2 のみ |
| **ネイティブ実行** | Stage 3〜6 を `linux/${BUILD_ARCH}` ネイティブ、Stage 7 をローカル `${HOST_GOOS}/${HOST_GOARCH}` | Stage 3〜7 をすべてローカル `darwin/arm64` | Stage 3〜7 をすべて `linux/${BUILD_ARCH}` ネイティブ |
| **再現性・OS 更新耐性** | **高い**（古い Go を固定 Linux コンテナに隔離） | **低い**（Go 1.17〜1.23 が macOS / Xcode 更新で壊れやすい） | **非常に高い**（ホスト依存ゼロ、CI 転用も容易） |
| **ローカル実機検証** | **あり**（ホスト OS 上での最終ビルド・ダブル検証・公式 `distpack` SHA256 照合） | **あり**（ただし過去段のワークアラウンド管理が煩雑） | なし |
| **Docker 完結ビルドとの両立** | **可能**（サイドターゲット `stage7-target` / `make build-docker` を併設） | 不可 | 標準対応 |

---

## 4. 決定（Decision）

**案 A（Docker ハイブリッド `linux/amd64` → `linux/${BUILD_ARCH}` ネイティブ ＋ 最終段ローカル検証）** を採用し、あわせて Docker 内完結ビルド用のサイドターゲット（`stage7-target`）も併設する。

### 4.1 採用理由
1. **古いツールチェーンの環境汚染・互換性問題を完全に遮断できる**
   - C コンパイラ互換性問題（Go 1.4）および macOS `LC_UUID` / リンカ非互換問題（Go 1.17〜1.23）を、ダイジェスト固定の Linux コンテナ内に封じ込められる。
2. **Apple Silicon（`arm64`）でも Linux（`amd64` / `arm64`）でも同じ構造で高速に動く**
   - `arm64` ホストでは Stage 1〜2 のみ Rosetta 2 / QEMU（`GODEBUG=asyncpreemptoff=1` で安定化）、Stage 3 以降はすべてネイティブ実行。
   - `linux/amd64` ホストでは Stage 1〜7 すべてネイティブ実行（エミュレーションゼロ）。
   - macOS と Linux の差分は `Dockerfile` 全体で `pack-host-bootstrap` の数行の分岐のみであるため、`Dockerfile.linux` 等へ分離せず 1 ファイルに統一した。
3. **「ローカル実機検証」と「Go 公式バイナリとの完全一致証明」を両立できる**
   - `LC_UUID` 対応済みの Go 1.26 を境界としてホストへ引き渡し、ローカルで Stage 7 のダブルブートストラップ検証および `make.bash -distpack` による公式 `go.dev/dl/` 配布アーカイブとの SHA256 完全一致検証をオフラインで完結できる。

### 4.2 ビルドパイプライン構成

```mermaid
flowchart TD
    subgraph S0["Docker: linux/amd64 (gcc:8.5 固定)"]
        A["C コンパイラ"] --> B["Stage 1: Go 1.4<br/>(go1.4-bootstrap-20171003, CGO_ENABLED=0)"]
        B -->|"GOOS=linux GOARCH=BUILD_ARCH<br/>./make.bash + stage2-bootstrap"| C["Stage 2: Go 1.17.x<br/>(linux/BUILD_ARCH bootstrap)"]
    end

    subgraph S1["Docker: linux/BUILD_ARCH (debian:bookworm-slim 固定・ネイティブ実行)"]
        C --> D["Stage 3: Go 1.20.x"]
        D --> E["Stage 4: Go 1.22.x"]
        E --> F["Stage 5: Go 1.24.x"]
        F -->|"make bootstrap<br/>(GOOS=HOST_GOOS GOARCH=HOST_GOARCH)"| H["pack-host-bootstrap<br/>(go-HOST_GOOS-HOST_GOARCH-bootstrap.tar.gz)"]
        F -.->|"make build-docker / docker-image"| G["Stage 6: Go 1.26.x<br/>(linux/BUILD_ARCH)"]
        G -.-> K["Stage 7 (Docker): Target Go<br/>(linux/BUILD_ARCH)"]
        K -.->|"make docker-image"| R["runtime: 軽量実行イメージ<br/>(/usr/local/go のみ・キャッシュなし)"]
    end

    subgraph S2["ローカルホスト: HOST_GOOS/HOST_GOARCH"]
        H -->|"ホストへ export"| I["Stage 7 (Local): Target Go<br/>(Pass 1)"]
        I -->|"ダブルブートストラップ + distpack"| J["Pass 1 vs Pass 2 一致検証 &<br/>go.dev/dl 公式アーカイブ SHA256 一致検証"]
    end
```

---

## 5. 再現性検証の設計指針（実装済み）

1. **ソースアーカイブと公式バイナリチェックサムの自動ピン留め**
   - `scripts/update-versions.py`（`make update-versions`）が `https://go.dev/dl/?mode=json&include=all` から公式チェックサムを取得し、`versions.env` を自動生成する。
2. **ビルド環境の固定と汚染防止**
   - Docker ベースイメージはプラットフォーム別 `@sha256:...` ダイジェストで固定し、全段 `--network=none`（`apt-get` ゼロ）で実行する。
   - ローカル検証では `PATH` を最小限に絞ったうえで先頭にトラップ用 `go` / `gofmt`（呼ばれたら即エラー終了）を配置してホストの既存 Go 混入を遮断し、`GOTOOLCHAIN=local`, `GOPROXY=off`, `GOSUMDB=off`, `TZ=UTC`, `LC_ALL=C` を強制する。
3. **成果物の 2 段階検証（`make verify`）**
   - **Check 1（ダブルブートストラップ一致検証）**: Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）で生成された全ツールチェーンバイナリの SHA256 完全一致を確認する。
   - **Check 2（公式配布バイナリ SHA256 一致検証）**: Pass 2 のツールチェーンで `make.bash -distpack` を実行し、生成された `linux-${HOST_GOARCH}.tar.gz` および `.src.tar.gz` の SHA256 が `go.dev/dl/` の公式値とビット単位で一致することをオフラインで検証する（[Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild)）。

---

## 6. 参考リンク

- [Installing Go from source](https://go.dev/doc/install/source) — `bootstrap.bash` および `GOROOT_BOOTSTRAP` の公式解説
- [Go 1.5 Release Notes](https://go.dev/doc/go1.5) — `linux/arm64` サポート開始
- [Go 1.16 Release Notes](https://go.dev/doc/go1.16) — `darwin/arm64` サポート開始
- [golang/go#68678](https://github.com/golang/go/issues/68678) — cmd/link: LC_UUID not generated by go linker, resulting in failure to access local network on macOS
- [golang/go#69987](https://github.com/golang/go/issues/69987) — cmd/link: emit LC_UUID for internal link on Mac（Go 1.24 で対応）
- [golang/go#69992](https://github.com/golang/go/issues/69992) — 上記の Go 1.23 バックポート
- [Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild) — Go ツールチェーンの再現ビルド設計
