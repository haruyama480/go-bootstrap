# ビルド構成の設計判断

- **ステータス**: 採用・実装済み（案 C: Docker BuildKit マルチステージ完全完結を採用。実用 `runtime` イメージを併設）
- **更新日**: 2027-01-01
- **前提資料**:
  - [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)
  - [ビルドパイプライン管理設計](./pipeline-design.md)

---

## 1. 背景と目的

本リポジトリの目的は、**最新の Go（現在は Go 1.28）を C コンパイラからゼロから段階的にビルド（ブートストラップ）し、その過程と成果物を再現的に検証できるようにすること**である。

主対象は **Apple Silicon（`arm64`）** および **Linux（`amd64`, `arm64`）** とし、ホスト OS の個体差に左右されないシンプルで再現性の高い構成を目指す。ローカルでビルドした Go を使う用途には、検証済みのツールチェーンを載せた実行用コンテナイメージ（`make docker-image`）を提供する。

設計にあたっては、**「Stage 1〜7 のブートストラップからダブルブートストラップ検証・公式 `-distpack` SHA256 照合までをすべてダイジェスト固定の Linux コンテナ（`--network=none`）内で完結させつつ、Stage 3 以降はホスト CPU と同アーキテクチャでネイティブ実行する」** 方針を採った。

---

## 2. 設計上の技術的制約・考慮事項

Go 1.4 〜 Go 1.28 の全 7 段階および再現性検証を実行するにあたり、以下の 4 つの制約が存在する。

### 2.1 アーキテクチャ対応開始バージョンの壁
- **Go 1.4**: `darwin/arm64` にも **`linux/arm64` にも非対応**。
  - 対応する ARM は 32bit (`linux/arm`) のみだが、Apple Silicon はハードウェアとして AArch32 を実行できないためエミュレーションが必須になる。
  - したがって、Go 1.4 のビルドおよび実行は **`linux/amd64` コンテナ** に委ねる（`arm64` ホストでは Rosetta 2 / QEMU 経由、`amd64` ホストではネイティブ実行）。
- **Go 1.5 以降**: `linux/arm64` をサポート（[Go 1.5 Release Notes](https://go.dev/doc/go1.5)）。
- **Go 1.16 以降**: `darwin/arm64`（Apple Silicon）を正式サポート（[Go 1.16 Release Notes](https://go.dev/doc/go1.16)）。

### 2.2 現代の C コンパイラで Go 1.4 をビルドできない問題
- `go1.4-bootstrap-20171003` は 2014 年当時の C コードベースであり、現代の Apple Clang 17 や GCC 13/14+ では C23 デフォルト化（`bool` typedef 衝突）や暗黙宣言チェック・`-Werror` によりビルドが失敗する。
- 古い GCC を同梱したダイジェスト固定コンテナイメージ（`gcc:8.5` `linux/amd64`）内で `CGO_ENABLED=0` として隔離ビルドすることで、`apt-get` ゼロかつ再現的に解決する。

### 2.3 ホスト環境差異・汚染リスク
最終段や検証をホスト OS 上で直接実行する場合、以下のようなホスト個体差への防御コードが肥大化しやすい。

- **ホスト既存 Go の混入**: Debian/Ubuntu 等で `apt install golang` している環境では `/usr/bin/go` が存在し、`PATH` 制限だけでは隔離できない。
- **ホスト C コンパイラ干渉と `CGO_ENABLED` の非対称性**: ホストの `/usr/bin/cc` 依存を避けるため `CGO_ENABLED=0` を強制すると、公式 Go（`CGO_ENABLED` 未設定）とデフォルト挙動がずれる。
- **macOS 固有の互換性・コード署名制約**: 古い Go（1.17〜1.23）の `LC_UUID` 欠如（[golang/go#68678](https://github.com/golang/go/issues/68678), [golang/go#69987](https://github.com/golang/go/issues/69987)）や Xcode 更新耐性、さらに公式 `darwin-*.tar.gz` には Google の Apple Developer ID コード署名が付与されるため、アーカイブ丸ごとの SHA256 照合には結局 `linux-*.tar.gz` が必要になる。
- **その他ホスト制約**: `/tmp` の `noexec` マウントや OS ごとのコマンド差異（`sha256sum` vs `shasum` 等）。

ビルドおよび検証をすべて Docker コンテナ（`debian:bookworm-slim` + `--network=none`）内へ統一すれば、これらのホスト差異対策をコードベースから丸ごと排除できる。

### 2.4 `make.bash` による Stage 2 クロスブートストラップとネイティブ昇格
- `linux/amd64` 上の Go 1.4 から `GOOS=linux GOARCH=${BUILD_ARCH} ./make.bash` を実行し、後段ステージ（`stage2-bootstrap`）でターゲット向け `bin/` へ昇格すれば、**Stage 2（Go 1.17.x）で直ちにホストと同アーキテクチャの `linux/${BUILD_ARCH}` ネイティブ実行へ移行**できる。
- `arm64` ホスト上で `linux/amd64` トランスレーション／エミュレーション実行する Go 1.17 では非同期プリエンプション（`SIGURG`）に起因する間欠的な SIGSEGV を防ぐため、`stage2-go117` に `GODEBUG=asyncpreemptoff=1` を設定している。

---

## 3. 検討した構成案と比較

| 観点 | 案 A: Docker ハイブリッド（Stage 1〜6 Docker ＋ Stage 7 ローカル検証） | 案 B: Go 1.4 のみ Docker、Go 1.17〜1.28 をローカル実行 | 案 C（採用）: 完全コンテナ完結（Docker BuildKit マルチステージ） |
|---|---|---|---|
| **エミュレーション範囲（`arm64` ホスト時）** | Stage 1 (`1.4`) + Stage 2 のみ | Stage 1 (`1.4`) + Stage 2 のみ | **Stage 1 (`1.4`) + Stage 2 のみ（最小限）** |
| **ネイティブ実行** | Stage 3〜6 を `linux/${BUILD_ARCH}`、Stage 7 をホスト OS | Stage 3〜7 をすべてホスト OS | **Stage 3〜7 + `verify` をすべて `linux/${BUILD_ARCH}` ネイティブ** |
| **再現性・環境隔離** | 中〜高（ローカル段にホスト差異対策が必要） | 低い（macOS / Xcode 更新で過去段が壊れやすい） | **非常に高い（全段 `--network=none`・ホスト依存ゼロ）** |
| **コードのシンプルさ** | 複雑（`verify-local.sh`・`HOST_GOOS` 分岐・クロス用段が必要） | 複雑（過去段のワークアラウンドが煩雑） | **最もシンプル（`Dockerfile` 一直線・パラメータは `BUILD_ARCH` のみ）** |
| **ローカルでの Go 利用** | ローカル出力バイナリまたは `runtime` イメージ | ローカル出力バイナリ | **`runtime` イメージ（`make docker-image`）でそのまま利用可能** |

---

## 4. 決定（Decision）

**案 C（Docker BuildKit マルチステージ完全完結）** を採用し、Stage 1〜7 のビルドと 2 段階再現性検証（`verify`）をすべて `--network=none` のコンテナ内で完結させる。あわせて、ビルドした Go をローカルから手軽に使うための実用実行イメージ（`runtime` / `make docker-image`）を併設する。

### 4.1 採用理由
1. **ホスト依存と複雑性を徹底的に排除できる**
   - `verify-local.sh`・ホスト `PATH` 隔離・`/usr/bin/go` 対策・`CGO_ENABLED` 非対称性・`HOST_GOOS`/`HOST_GOARCH` 分岐がすべて不要になり、`BUILD_ARCH`（`arm64` / `amd64`）のみで macOS・Linux の双方で同一のパイプラインが動く。
2. **ネイティブ速度と厳密な再現性を両立できる**
   - `arm64` ホスト（Apple Silicon / Linux `arm64`）では Stage 1〜2 のみ Rosetta 2 / QEMU、Stage 3〜7・`verify` はすべて `linux/arm64` ネイティブ実行。
   - `amd64` ホストでは Stage 1〜7・`verify` すべて `linux/amd64` ネイティブ実行（エミュレーションゼロ）。
3. **公式 `gorebuild` と同条件でオフライン完全一致検証ができる**
   - C コンパイラを含まない `debian:bookworm-slim`（`--network=none`）内で Pass 1・Pass 2・`make.bash -distpack` を連続実行し、`go.dev/dl/` の公式 SHA256 とのビット完全一致を証明できる。

### 4.2 ビルドパイプライン構成

```mermaid
flowchart TD
    subgraph S0["Docker: linux/amd64 (gcc:8.5 固定 / --network=none)"]
        A["C コンパイラ"] --> B["Stage 1: Go 1.4<br/>(go1.4-bootstrap-20171003, CGO_ENABLED=0)"]
        B -->|"GOOS=linux GOARCH=BUILD_ARCH<br/>./make.bash + stage2-bootstrap"| C["Stage 2: Go 1.17.x<br/>(linux/BUILD_ARCH bootstrap)"]
    end

    subgraph S1["Docker: linux/BUILD_ARCH (debian:bookworm-slim 固定 / --network=none)"]
        C --> D["Stage 3: Go 1.20.x"]
        D --> E["Stage 4: Go 1.22.x"]
        E --> F["Stage 5: Go 1.24.x"]
        F --> G["Stage 6: Go 1.26.x"]
        G --> H["Stage 7: Target Go (Pass 1)"]
        H -->|"make verify"| V["verify: Pass 2 ダブルブートストラップ &<br/>go.dev/dl 公式 -distpack SHA256 照合"]
    end

    subgraph S2["実用コンテナ (make docker-image)"]
        H -.->|"COPY /out/go"| R["runtime: 実行イメージ<br/>(ca-certificates / git / gcc / libc6-dev)"]
    end
```

---

## 5. 信頼境界と再現性検証の設計指針

1. **信頼境界（Trust Anchor）**
   - **信頼するもの**: プラットフォーム別 `@sha256:...` ダイジェストで固定したベースイメージ（`gcc:8.5`, `debian:bookworm-slim`）と、`versions.env` で SHA256 固定した Go 公式ソースアーカイブ。
   - **信頼しないもの**: Go 公式配布のコンパイラバイナリ（ブートストラップ入力には一切使わず、`verify` での最終 SHA256 照合先としてのみ比較する）。
   - ※ `runtime` ステージは日常開発向けの実用イメージであり、OS パッケージ導入（`apt-get`）部分はネットワークを使用し、再現性検証の対象は Stage 1〜7 + `verify` とする。
2. **2 段階再現性検証（`make verify`）**
   - **Check 1（ダブルブートストラップ一致検証）**: Pass 1（`Go 1.26 → Target`）と Pass 2（`Target → Target`）を同一パス `/out/go` でビルドし、全ツールチェーンバイナリ（`bin/go`, `bin/gofmt`, `pkg/tool/*`）の SHA256 完全一致を確認する。
   - **Check 2（公式配布バイナリ SHA256 一致検証）**: Pass 2 のツールチェーンで `make.bash -distpack` を実行し、生成された `linux-${BUILD_ARCH}.tar.gz` および `.src.tar.gz` の SHA256 が `go.dev/dl/` の公式値とビット単位で一致することを完全オフラインで検証する（[Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild)）。

---

## 6. 参考リンク

- [Installing Go from source](https://go.dev/doc/install/source) — `GOROOT_BOOTSTRAP` およびソースビルドの公式解説
- [Go 1.5 Release Notes](https://go.dev/doc/go1.5) — `linux/arm64` サポート開始
- [Go 1.16 Release Notes](https://go.dev/doc/go1.16) — `darwin/arm64` サポート開始
- [golang/go#68678](https://github.com/golang/go/issues/68678) — cmd/link: LC_UUID not generated by go linker, resulting in failure to access local network on macOS
- [golang/go#69987](https://github.com/golang/go/issues/69987) — cmd/link: emit LC_UUID for internal link on Mac（Go 1.24 で対応）
- [Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild) — Go ツールチェーンの再現ビルド設計
