# ビルド構成の設計判断

- **ステータス**: 暫定採用（案 A）
- **作成日**: 2026-12-29
- **前提資料**: [Go バージョン別ブートストラップ要件調査](./bootstrap-requirements.md)

---

## 1. 背景と目的

本リポジトリの目的は、**最新の Go（Go 1.28）を C コンパイラからゼロから段階的にビルド（ブートストラップ）し、その過程と成果物を再現的に検証できるようにすること**である。

主な実行環境は **Mac Studio（Apple Silicon / `arm64`）** を想定している。

- **検証ホスト環境（2026-12-29 確認時点）**:
  - OS / Arch: macOS (`Darwin 25.6.0`, `arm64`)
  - Host C コンパイラ: Apple clang 17.0.0
  - コンテナランタイム: Docker 29.1.3 / Colima / Lima

設計にあたっては、**「ARM64 でネイティブ実行できる部分は極力ネイティブ性能を活かしつつ、ARM64 や最新 macOS で直接実行できない（または再現性を損なう）部分はコンテナ等の隔離環境で処理する」** 方針を検討した。

---

## 2. 設計上の技術的制約・考慮事項

Mac Studio（Apple Silicon）上で Go 1.4 〜 Go 1.28 の全 7 段階を実行するにあたり、以下の 4 つの制約が存在する。

### 2.1 アーキテクチャ対応開始バージョンの壁
- **Go 1.4**: `darwin/arm64` にも **`linux/arm64` にも非対応**。
  - 対応する ARM は 32bit (`linux/arm`) のみだが、Apple Silicon はハードウェアとして AArch32（32bit ARM）を実行できないため、どのみちエミュレーションが必要になる。
  - したがって、Go 1.4 のビルドおよび実行は **`linux/amd64` コンテナ（Rosetta 2 / QEMU 経由）** に委ねるのが最も現実的かつ安定している。
- **Go 1.5 以降**: `linux/arm64` をサポート（[Go 1.5 Release Notes](https://go.dev/doc/go1.5)）。
- **Go 1.16 以降**: `darwin/arm64`（Apple Silicon）を正式サポート（[Go 1.16 Release Notes](https://go.dev/doc/go1.16)）。

### 2.2 現代の C コンパイラで Go 1.4 をビルドできない問題
- `go1.4-bootstrap-20171003` は 2014 年当時の C コードベースであり、現代の Apple Clang 17 や GCC 13/14+ では以下の理由でそのままではビルドに失敗する。
  - C23 デフォルト化に伴う `bool` typedef 衝突エラー
  - 暗黙の関数宣言・ポインタ型変換の厳格化
  - `-Werror` による警告のエラー昇格
- 古い GCC を含む固定コンテナイメージ（例: Debian 10 / Ubuntu 18.04 相当）、または `CFLAGS="-std=gnu89 -w"` + `CGO_ENABLED=0` で隔離ビルドする必要がある。

### 2.3 最新 macOS 上で古い Go（1.17 〜 1.23）を直接実行するリスク
Go 1.16 以降は `darwin/arm64` 対応だが、最新の macOS（macOS 15 以降 / 現在の `Darwin 25.6.0`）上でのネイティブ実行には大きな互換性リスクがある。

- **`LC_UUID` ロードコマンド欠如問題**:
  - Go 1.23 以前の内部リンカ（`CGO_ENABLED=0`）は Mach-O バイナリに `LC_UUID` をデフォルト付与しない。
  - macOS 15 以降の `dyld` やシステムセキュリティ機構は `LC_UUID` の欠如に対して厳格になっており、実行時エラーや異常終了の原因となる（[golang/go#68678](https://github.com/golang/go/issues/68678), [golang/go#69987](https://github.com/golang/go/issues/69987)）。
  - 内部リンカによる `LC_UUID` のデフォルト付与は **Go 1.24 から**（一部 1.23 バックポートあり: [golang/go#69992](https://github.com/golang/go/issues/69992)）。
- **Xcode / Apple Clang リンカ（`ld_prime`）との非互換**:
  - `CGO_ENABLED=1` や外部リンカに切り替えても、Apple Clang 17 のリンカは Go 1.17〜1.21 時代のフラグやオブジェクト生成と衝突しやすい。
- **将来的な再現性の劣化**:
  - ホスト macOS や Command Line Tools のアップデートのたびに過去バージョンのビルドが壊れるリスクを抱えることになる。

### 2.4 `src/bootstrap.bash` によるクロスブートストラップの活用
Go のソースツリーには `src/bootstrap.bash` が標準で含まれており、あるプラットフォーム上の Go から別プラットフォーム向けのブートストラップツールチェーンを生成できる。

- `linux/amd64` 上の Go 1.4 から `GOOS=linux GOARCH=arm64 ./bootstrap.bash` を実行すれば、**Go 1.17.13（または 1.19.13）の段階で直ちに `linux/arm64` ネイティブ実行へ脱出**できる。
- 同様に、`linux/arm64` 上の Go 1.26（`LC_UUID` 対応済み）から `GOOS=darwin GOARCH=arm64 ./bootstrap.bash` を実行すれば、**最新 macOS 上で安全に動作する `darwin/arm64` ブートストラップ一式**を取り出せる。

---

## 3. 検討した構成案と比較

| 観点 | 案 A（採用）: Docker ハイブリッド (`amd64` → `linux/arm64`) ＋ 最終段ローカル `darwin/arm64` | 案 B: Go 1.4 のみ Docker、Go 1.17〜1.28 をローカル `darwin/arm64` | 案 C: 完全コンテナ完結（Docker BuildKit マルチステージ） |
|---|---|---|---|
| **エミュレーション範囲** | Stage 1 (`1.4`) + Stage 2 のクロス生成のみ（最小限） | Stage 1 (`1.4`) + Stage 2 のクロス生成のみ | Stage 1 (`1.4`) + Stage 2 のクロス生成のみ |
| **ARM64 ネイティブ実行** | Stage 3〜6 を `linux/arm64` ネイティブ、Stage 7 をローカル `darwin/arm64` | Stage 3〜7 をすべてローカル `darwin/arm64` | Stage 3〜7 をすべて `linux/arm64` ネイティブ |
| **再現性・OS 更新耐性** | **高い**（古い Go を固定 Linux コンテナに隔離） | **低い**（Go 1.17〜1.23 が macOS / Xcode 更新で壊れやすい） | **非常に高い**（ホスト環境依存ゼロ、CI 転用も容易） |
| **ローカル macOS 実機検証** | **あり**（`darwin/arm64` ネイティブでの最終ビルド・テスト・ダブルブートストラップを実行） | **あり**（ただし古い段のワークアラウンド管理が煩雑） | なし（成果物をホストへ export して別途テストする必要あり） |
| **キャッシュ・反復性** | BuildKit キャッシュで Go 1.28 の RC→正式版更新が高速 | ローカルディレクトリ管理を自前実装する必要あり | BuildKit キャッシュで最も宣言的・シンプル |

---

## 4. 決定（Decision）

**案 A（Docker ハイブリッド `linux/amd64` → `linux/arm64` ネイティブ ＋ 最終段ローカル `darwin/arm64` 検証）** を採用する。

### 4.1 採用理由
1. **古いツールチェーンの環境汚染・互換性問題を完全に遮断できる**
   - C コンパイラ互換性問題（Go 1.4）および macOS `LC_UUID` / リンカ非互換問題（Go 1.17〜1.23）を、すべてダイジェスト固定の Linux コンテナ内に封じ込められる。
2. **Mac Studio の Apple Silicon 性能を最大限活かせる**
   - `linux/amd64` エミュレーションが必要なのは Go 1.4 から最初の ARM64 ブートストラップ（Go 1.17.13 / 1.19.13）を生成する部分のみ。それ以降の段はすべて `linux/arm64` コンテナまたはローカル `darwin/arm64` でのネイティブ実行となる。
3. **「Mac Studio ローカルでの実機検証」と「再現性」を両立できる**
   - `LC_UUID` 対応済みの Go 1.26（`darwin/arm64`）を境界としてホストに引き渡すことで、最終ターゲットである Go 1.28 のビルド・テスト・セルフホスト再ビルド検証をローカル macOS 上でクリーンに実施できる。
4. **案 C への拡張・CI 統合も自然に行える**
   - Stage 1〜6 を Docker BuildKit のマルチステージ `Dockerfile` として記述しておけば、そのまま GitHub Actions 等の Linux CI でも再利用でき、ローカルでは最終段のみホスト実行する構成にできる。

### 4.2 ビルドパイプライン構成

```mermaid
flowchart TD
    subgraph S0["Docker: linux/amd64 (固定古いGCC / エミュレーション)"]
        A["C コンパイラ"] --> B["Stage 1: Go 1.4<br/>(go1.4-bootstrap-20171003, CGO_ENABLED=0)"]
        B -->|"GOOS=linux GOARCH=arm64<br/>./bootstrap.bash"| C["Stage 2: Go 1.17.13 or 1.19.13<br/>(linux/arm64 bootstrap)"]
    end

    subgraph S1["Docker: linux/arm64 (Mac Studio ネイティブ ARM64 実行)"]
        C --> D["Stage 3: Go 1.20.14"]
        D --> E["Stage 4: Go 1.22.12"]
        E --> F["Stage 5: Go 1.24.x"]
        F --> G["Stage 6: Go 1.26.x<br/>(linux/arm64)"]
        G -->|"GOOS=darwin GOARCH=arm64<br/>./bootstrap.bash"| H["Go 1.26.x<br/>(darwin/arm64 bootstrap)"]
    end

    subgraph S2["ローカル Mac Studio: darwin/arm64"]
        H -->|"ホストへ export"| I["Stage 7: Go 1.28<br/>(darwin/arm64 ビルド)"]
        I -->|"ダブルブートストラップ検証"| J["Go 1.28 で Go 1.28 を再ビルド<br/>SHA256 一致・公式比較検証"]
    end
```

---

## 5. 再現性検証のための設計指針

実装フェーズでは、以下の原則を必須要件として組み込む。

1. **ソースアーカイブの完全ピン留め**
   - 使用する全バージョンの `.src.tar.gz` および `go1.4-bootstrap-20171003.tar.gz` のダウンロード URL と公式 SHA256 チェックサムをマニフェストファイルに固定し、展開前に必ず検証する。
2. **ビルド環境の固定と正規化**
   - Docker ベースイメージはタグではなく `@sha256:...` ダイジェストで固定する。
   - 中間ステージでは `CGO_ENABLED=0`, `TZ=UTC`, `LC_ALL=C` を統一し、ホスト依存のノイズを排除する。
3. **成果物の検証ステップ**
   - **ダブルブートストラップ一致検証**: ローカルでビルドした Go 1.28（1回目）を `GOROOT_BOOTSTRAP` にして Go 1.28（2回目）をビルドし、主要バイナリ（`bin/go`, `pkg/tool/darwin_arm64/compile`, `link` 等）の SHA256 が完全一致することを確認する。
   - **（任意）公式リリースとの比較検証**: Go 1.21+ の再現ビルド仕様（[Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild)）に基づき、公式配布アーカイブとの比較を行える余地を残す。

---

## 6. 今後の設計余地・後続設計

- **パイプライン管理・オーケストレーション**: BuildKit マルチステージ `Dockerfile`（サイドターゲット分離）＋ ミニマルな `Makefile` ＋ `versions.env`（SSOT）に決定。詳細は [ビルドパイプライン管理設計](./pipeline-design.md) を参照。
- **Stage 2 のバージョン選定**: 下限最小の `go1.17.13` にするか、Go 1.4 でビルドできる上限の `go1.19.13` にするか（いずれも `linux/arm64` での `bootstrap.bash` 動作実績を確認して選定）。
- **Go 1.28 のバージョン切替**: 2026年12月時点では `go1.28rc1` をターゲットとし、2027年2月の `go1.28.0` 正式リリース時に `versions.env` 更新のみで追従できる構造にする。

---

## 7. 参考リンク

- [Installing Go from source](https://go.dev/doc/install/source) — `bootstrap.bash` および `GOROOT_BOOTSTRAP` の公式解説
- [Go 1.5 Release Notes](https://go.dev/doc/go1.5) — `linux/arm64` サポート開始
- [Go 1.16 Release Notes](https://go.dev/doc/go1.16) — `darwin/arm64` サポート開始
- [golang/go#68678](https://github.com/golang/go/issues/68678) — cmd/link: LC_UUID not generated by go linker, resulting in failure to access local network on macOS
- [golang/go#69987](https://github.com/golang/go/issues/69987) — cmd/link: emit LC_UUID for internal link on Mac（Go 1.24 で対応）
- [golang/go#69992](https://github.com/golang/go/issues/69992) — 上記の Go 1.23 バックポート
- [Perfectly Reproducible, Verified Go Toolchains](https://go.dev/blog/rebuild) — Go ツールチェーンの再現ビルド設計
