# Go バージョン別ブートストラップ要件調査

- **調査日**: 2026-12-29
- **対象**: Go 1.0 〜 Go 1.28（2026-12-17 に `go1.28rc1` 公開済み、正式版 `go1.28.0` は 2027年2月リリース予定）

Go 1.5 以降、Go のコンパイラ（`gc`）およびツールチェーン自身は Go 言語で実装されている（セルフホスティング）。そのため、ソースコードから Go をビルドするには、ターゲットバージョンが要求する既存のコンパイラ（ブートストラップツールチェーン、`GOROOT_BOOTSTRAP`）が必須となる。

---

## 1. 各 Go バージョンの必須コンパイラ一覧

公式ドキュメント（Installing Go from source）、各バージョンのリリースノート、および `src/make.bash` 内の `bootgo` 定義・トラッキング Issue に基づく要件は以下の通り。

| ターゲット Go バージョン | 必須コンパイラ（下限） | `src/make.bash` の `bootgo` | 根拠・補足 |
|---|---|---|---|
| **Go 1.0 〜 1.4** | **C コンパイラ**（`gcc` / `clang`） | なし（C ビルド） | コンパイラ・ランタイムが C で実装されていた時代。ゼロからビルドの起点として公式アーカイブ [`go1.4-bootstrap-20171003.tar.gz`](https://dl.google.com/go/go1.4-bootstrap-20171003.tar.gz) が使われる。 |
| **Go 1.5 〜 1.19** | **Go 1.4** 以上 | `1.4` | [Go 1.5](https://go.dev/doc/go1.5) でコンパイラを Go で再実装（セルフホスト化）。[Go 1.19](https://go.dev/doc/go1.19) まで一貫して Go 1.4 が下限。 |
| **Go 1.20 〜 1.21** | **Go 1.17.13** 以上 | `1.17.13` | [Issue #44505](https://github.com/golang/go/issues/44505) / [Go 1.20 リリースノート](https://go.dev/doc/go1.20#bootstrap)。初めて Go 1.4 から下限を引き上げ。 |
| **Go 1.22 〜 1.23** | **Go 1.20.6** 以上 | `1.20.6` | [Issue #54265](https://github.com/golang/go/issues/54265) / [Go 1.22 リリースノート](https://go.dev/doc/go1.22#bootstrap)。リリースノートでは Go 1.20 の最終パッチ（`1.20.14`）以上を推奨、`make.bash` の下限は `1.20.6`。 |
| **Go 1.24 〜 1.25** | **Go 1.22.6** 以上 | `1.22.6` | [Issue #64751](https://github.com/golang/go/issues/64751) / [Go 1.24 リリースノート](https://go.dev/doc/go1.24#bootstrap)。 |
| **Go 1.26 〜 1.27** | **Go 1.24.6** 以上 | `1.24.6` | [Issue #69315](https://github.com/golang/go/issues/69315) / [Go 1.26 リリースノート](https://go.dev/doc/go1.26#bootstrap)。 |
| **Go 1.28** *(rc1)* | **Go 1.26.0** 以上 | `1.26.0` | [Issue #77341](https://github.com/golang/go/issues/77341) / [Go 1.28 リリースノート](https://go.dev/doc/go1.28#bootstrap)。次回は Go 1.30 で Go 1.28 のマイナーリリース以上を要求予定。 |

> **Go 1.4 ブートストラップアーカイブ情報**
> - URL: `https://dl.google.com/go/go1.4-bootstrap-20171003.tar.gz`
> - SHA256: `f4ff5b5eb3a3cae1c993723f3eab519c5bae18866b5e5f96fe1102f0cb5c3e52`

---

## 2. ローリングポリシー（Go 1.22 以降）

[Issue #54265](https://github.com/golang/go/issues/54265) で確立された方針により、Go プロジェクトは約 1 年に 1 回（偶数マイナーリリースごと）にブートストラップ要件を引き上げている。

- **一般則**: Go `1.N` をビルドするには **Go `1.M`** 以上のコンパイラが必要（$M = N - 2$ を偶数に切り捨てた値）。
  - 例: Go 1.24・1.25 → Go 1.22 系、Go 1.26・1.27 → Go 1.24 系、Go 1.28・1.29 → Go 1.26 系。
- **目的**: コンパイラ自身のコードベースで比較的新しい言語機能（ジェネリクス等）や標準ライブラリを利用可能にし、古いブートストラップ環境維持の保守コストを抑えること。

---

## 3. C コンパイラから Go 1.28 までの最短ブートストラップチェーン

C コンパイラから公式 `gc` コンパイラのみを用いてゼロから Go 1.28 をビルドする場合、途中でどのバージョンを選択しても **理論上最小 7 段階** のビルドが必須となる。

| 段階 | 入力コンパイラ | ビルド対象（許容範囲） | 推奨候補の例 |
|---|---|---|---|
| Stage 1 | C コンパイラ (`gcc` / `clang`) | Go 1.4 | `go1.4-bootstrap-20171003` |
| Stage 2 | Go 1.4 | Go 1.17.13 〜 1.19.13 | `go1.17.13` または `go1.19.13` |
| Stage 3 | Stage 2 の成果物 | Go 1.20.6 〜 1.21.13 | `go1.20.14` |
| Stage 4 | Stage 3 の成果物 | Go 1.22.6 〜 1.23.x | `go1.22.12` |
| Stage 5 | Stage 4 の成果物 | Go 1.24.6 〜 1.25.x | `go1.24.x`（最終パッチ） |
| Stage 6 | Stage 5 の成果物 | Go 1.26.0 〜 1.27.5 | `go1.26.12`（または `go1.26.x` 最新） |
| Stage 7 | Stage 6 の成果物 | **Go 1.28** | `go1.28rc1` / `go1.28.0` |

> **なぜ 6 段階以下に短縮できないか**
> 各段階で取り得る最大バージョンを選んでも、`1.4 → 1.19 → 1.21 → 1.23 → 1.25 → 1.27 → 1.28` となり、偶数下限ルート（`1.4 → 1.17.13 → 1.20.14 → 1.22.12 → 1.24.x → 1.26.x → 1.28`）と同じく 7 段階が必要になる。

---

## 4. 補足事項

### 4.1 代替ルート: `gccgo` によるブートストラップ
公式ドキュメント（[Installing Go from source](https://go.dev/doc/install/source)）では、`gc` の代わりに GCC 付属の `gccgo` を用いてブートストラップする手法も言及されている。

- GCC 12 / 13 の `gccgo` は Go 1.18 相当の標準ライブラリを実装しているが、**ジェネリクス（Go 1.18 導入）には未対応**（[Setting up and using gccgo](https://go.dev/doc/gccgo_install)）。
- そのため、近年の `gc` ソースツリー（Go 1.20 以降）を `gccgo` から直接ブートストラップしようとすると、内部パッケージや言語仕様の差異によりビルドエラーになりやすい。
- ゼロから一貫して公式 Go ソースツリーを辿る再現検証としては、**C → Go 1.4 起点の純粋 `gc` チェーン**の方が透明性・安定性ともに高い。

### 4.2 ツールチェーン内部の多段ビルドと再現ビルド
Go の `make.bash` は単なる 1 パスビルドではなく、ブートストラップコンパイラから内部的に複数段ビルド（`toolchain1 → toolchain2 → toolchain3`）を行ってブートストラップコンパイラ依存の影響を排除する仕組みを持つ。さらに **Go 1.21.0 以降** は公式ツールチェーンの完全再現ビルド（Reproducible Builds）と検証ツール `gorebuild` が導入されている（[Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild)）。

---

## 5. 参考リンク

### 公式ドキュメント・ブログ
- [Installing Go from source](https://go.dev/doc/install/source) — ブートストラップ要件の公式リファレンス
- [Release History](https://go.dev/doc/devel/release) — Go 各バージョンのリリース履歴
- [Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild) — Go 1.21 以降の再現ビルドと多段ブートストラップ解説
- [Setting up and using gccgo](https://go.dev/doc/gccgo_install) — `gccgo` の対応バージョンおよび制限事項

### 各バージョンのリリースノート
- [Go 1.5 Release Notes](https://go.dev/doc/go1.5) — セルフホスト化（Go in Go）および `linux/arm64` 対応
- [Go 1.16 Release Notes](https://go.dev/doc/go1.16) — `darwin/arm64`（Apple Silicon）正式対応
- [Go 1.19 Release Notes](https://go.dev/doc/go1.19) — Go 1.20 でのブートストラップ要件引き上げ予告
- [Go 1.20 Release Notes — Bootstrap](https://go.dev/doc/go1.20#bootstrap) — Go 1.17.13 要件
- [Go 1.22 Release Notes — Bootstrap](https://go.dev/doc/go1.22#bootstrap) — Go 1.20 要件
- [Go 1.24 Release Notes — Bootstrap](https://go.dev/doc/go1.24#bootstrap) — Go 1.22.6 要件
- [Go 1.26 Release Notes — Bootstrap](https://go.dev/doc/go1.26#bootstrap) — Go 1.24.6 要件
- [Go 1.28 Release Notes — Bootstrap](https://go.dev/doc/go1.28#bootstrap) — Go 1.26.0 要件

### GitHub トラッキング Issue (`golang/go`)
- [golang/go#44505](https://github.com/golang/go/issues/44505) — build: adopt Go 1.17 as bootstrap toolchain for Go 1.20
- [golang/go#54265](https://github.com/golang/go/issues/54265) — build: adopt Go 1.20 as bootstrap toolchain for Go 1.22（年次引き上げポリシー確立）
- [golang/go#64751](https://github.com/golang/go/issues/64751) — build: adopt Go 1.22 as bootstrap toolchain for Go 1.24
- [golang/go#69315](https://github.com/golang/go/issues/69315) — build: adopt Go 1.24 as bootstrap toolchain for Go 1.26
- [golang/go#77341](https://github.com/golang/go/issues/77341) — build: adopt Go 1.26 as bootstrap toolchain for Go 1.28
