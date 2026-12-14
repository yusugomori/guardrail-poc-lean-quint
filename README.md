# guardrail-poc-lean-quint

本リポジトリは、AI エージェントが書いた Go 実装を、エージェント自身が書いたテストではなく**人間が所有する形式仕様**で検査する仕組みを、動くサンプルとして示す。
題材は**ポイント台帳**である（残高、2 相送金 Reserve → Commit | Cancel | Expire、手数料、冪等キー）。

- 設計と契約: [`docs/DESIGN.md`](docs/DESIGN.md)。§4 がドメイン仕様であり、Single Source of Truth である。
- エージェント規則: [`AGENTS.md`](AGENTS.md)。`CLAUDE.md` はこれを参照するだけである。
- 論文: [`docs/paper.md`](docs/paper.md)。
- 各コンポーネントの README（実装上の判断とミューテーションのアンカーを含む）:
  - Lean: [`examples/ledger/lean/README.md`](examples/ledger/lean/README.md)
  - Quint: [`examples/ledger/quint/README.md`](examples/ledger/quint/README.md)
  - Go: [`examples/ledger/go/README.md`](examples/ledger/go/README.md)

## 3 層のガードレール

```mermaid
flowchart TB
    SPEC["<b>人間が所有する仕様</b><br/>docs/DESIGN.md §4（自然言語・Single Source of Truth）"]:::human

    LEAN["<b>Lean</b> Spec・Statements（51 主張, [H:spec]）<br/>+ 証明 [A] → ledger-oracle（JSONL）"]:::art
    QUINT["<b>Quint</b> モデル [H:spec]<br/>→ ITF トレース（quint run --mbt）"]:::art
    GO["<b>Go</b> 実装 [A]<br/>ledger.Service"]:::art

    SPEC -->|"独立に書く<br/>（Lean エージェント）"| LEAN
    SPEC -->|"独立に書く<br/>（Quint エージェント）"| QUINT
    SPEC -->|"独立に書く<br/>（Go エージェント）"| GO

    CC{{"(C) Quint ↔ Lean<br/>トレースの各遷移を<br/>JSONL でオラクルに照合"}}:::check
    CB{{"(B) Go ↔ Quint<br/>各トレースを Go 実装に<br/>再生し状態を比較"}}:::check
    CA{{"(A) Go ↔ Lean（PBT）<br/>ランダムな (pre, op) → 実装<br/>→ (resp, post) をオラクルで照合"}}:::check

    QUINT --> CC
    LEAN --> CC
    QUINT --> CB
    GO --> CB
    CC ~~~ CA
    CB ~~~ CA
    LEAN --> CA
    GO --> CA

    CM["どれか 1 つの誤読は (A)(B)(C) の不一致として検出される。<br/>3 者に共通する誤読（共通モード誤読）は検出できない"]:::warn
    CC --> CM
    CB --> CM
    CA --> CM
    CM --> REV(["最後の防衛線: 人間による仕様のレビュー（DESIGN §6.4）<br/>§4・Statements.lean・Quint モデルを読む"]):::human

    classDef human fill:#fde2e1,stroke:#c0392b,color:#000
    classDef art fill:#eef2f7,stroke:#34495e,color:#000
    classDef check fill:#d6eaf8,stroke:#2471a3,color:#000
    classDef warn fill:#fff3cd,stroke:#b7950b,color:#000,stroke-dasharray: 4 3
```

*図: 概念。人間が所有する仕様から Lean・Quint・Go を独立に書き、(A)(B)(C) の 3 本の照合で互いの誤読を検出する。3 者に共通する誤読は人間のレビューで扱う。*

| 層 | 何を守るか | 仕組み |
|---|---|---|
| **Lean**（意味論・1 ステップ） | 各 API 呼び出し `(pre, op) → (resp, post)` が正しいこと | 宣言的な `Spec` と 51 個の主張（保存則、残高の非負性、分割送金で手数料を逃れられないこと、操作ごとの効果など）。Bool チェッカーと `Spec` の同値性、オラクルがそのチェッカーをそのまま使うこと、JSON デコーダが参照エンコーダの左逆であることを証明し、`ledger-oracle`（JSONL）として Go の PBT から呼ぶ。ゲートは 2 段である。lake build **前** の字句ガード（Lean の字句規則に合わせた解析器で、`sorry`・`axiom`・マクロ・`#eval` などを禁止する）と、ビルド **後** に `.olean` をデータとして検査する `guardrail-audit`（依存関係をたどった公理の検査、主張と証明義務の厳密な型照合、オラクル入口の形と宣言元、名前偽装の検出、カーネル再検査）である |
| **Quint**（プロトコル・多ステップ） | 再送、Commit と Expire の競合、期限切れを含む操作列 | 不変条件 11 個（2 状態の性質を含む）、非空虚性の observation 16 個、シナリオテスト 8 個。ITF トレースを Go 実装に再生する（conformance。≥1000 遷移と 33 ラベルのカバレッジを要求する） |
| **プロセス**（エージェント統制） | エージェントが仕様やゲートを黙って弱めないこと | 人間所有の仕様パス、`Spec-Change:` トレーラ、禁止トークン検査、必須テスト 44 件の検証（`.guardrail/required-go-tests`）、ゴールデンの最低条件、単一ゲート `make verify`、ミューテーションチェック、CODEOWNERS |

**三者照合**: Lean・Quint・Go は §4 から独立に書く。どれか 1 つの誤読は、残り 2 つとの不一致として (A)/(B)/(C) のいずれかで検出される。3 つが同じ誤読をした場合の扱いは「限界」節に書く。

## クイックスタート

前提:
- [elan](https://github.com/leanprover/elan)。Lean 4.36.0 は各 `lean-toolchain` が固定し、初回に自動で取得される。
- Node.js（Quint 0.35 を `package-lock.json` で固定）
- Go 1.27 以上
- `jq`、`rsync`（ミューテーションチェック用）
- Java は任意ターゲット `make verify-apalache` でだけ使う。

```sh
npm ci            # Quint
make verify       # 単一ゲート: test-scripts → lean → lean-audit → quint → traces → go（GUARDRAIL_STRICT=1）
make mutation     # ミュータント 56 個がすべて kill されることを確認 → build/mutation/report.txt
make help         # 全ターゲット
```

| ターゲット | 内容 |
|---|---|
| `make test-scripts` | ゲートのスクリプト自身の回帰テスト（`lib/scripts/test-*.sh`。字句ガード・spec-trailers・mutate・Go のゲート）。`make verify` の最初に実行する |
| `make lean` | ① 字句ガード `lean-forbidden.sh`（**elaborate より前**）→ ② `lake build`（`lib/lean` と監査ドライバ、`examples/ledger/lean`）→ ③ `guardrail-audit`（ビルド外の監査。これがゲートである） |
| `make lean-audit` | 字句ガード単体。`sorry`・`axiom`・`native_decide`・`@[extern]`、エージェントのファイルでのマクロ・`#eval`・`import Lean`・許可外の属性、`lakefile.lean` を検出する。コメントとリテラルの中身は除外し（補間の穴の中は検査する）、`.lake/` は見ない |
| `make quint` | typecheck、`quint test`（シナリオテスト 8 個）、`quint run`（不変条件 11 個。10000 サンプル × 30 ステップ、固定シード）、`lib/scripts/quint-observe.sh`（observation 16 個） |
| `make traces` | `quint run --mbt` で ITF トレース 100 本を `build/traces/ledger/` に出力する |
| `make go` | `go-guard.sh`（モジュール構成の検査）→ `lib/go` と `examples/ledger/go` で `go test -race=true` と `-race=false` の 2 回（必須テスト 44 件の実行・成功・skip なしを `go-test-gate.sh` が検証）→ `go vet`。(A) PBT → Lean オラクル、(B) トレース再生、(C) Quint 遷移 → Lean オラクル、定数・ゴールデンの照合を含む |
| `make spec-trailers BASE=origin/main` | `BASE..HEAD` の Spec-Change ポリシー検査 |
| `make mutation` | `lib/scripts/mutate.sh examples/ledger/mutants/mutants.json`。`MUTATE_ONLY=id1,id2` で一部だけ実行できる |
| `make nightly` | ランダムシードで `traces go` を実行する。シードを表示するので再現できる |
| `make verify-apalache` | Apalache による有界モデル検査。任意であり、ゲートには含まない |

CI は [`.github/workflows/verify.yml`](.github/workflows/verify.yml) である。PR と main への push で、`verify` ジョブ（`make verify`）と `mutation` ジョブ（全ミュータント）を並列に実行し、どちらもブロッキングである。nightly ではランダムシードで実行する。

### ミューテーションチェック

`examples/ledger/mutants/mutants.json` は 56 個のミュータントを定義する（Go 22、Lean 31、Quint 3）。`make mutation` は各ミュータントをリポジトリのコピーに入れて対象のゲートを実行し、`expect` に一致する失敗で kill されることを確認する。現在の結果は、56 個すべてが kill、SURVIVED 0、INVALID 0 である。

- **Go（M1–M22）**:
  - M1–M13, M15, M16, M20, M21 は `TestStepAgainstOracle`（(A) Go ↔ Lean）が kill する。
  - M14（mutex の削除）は `-race` 付きの実行で検出される。
  - M17, M18（本番 `Clock` の単位）は `TestUnixClockUnits`、M19（sweeper の起動漏れ）は `TestRunStartsSweeper`、M22（停止時に処理中の要求を捨てる）は `TestRunGracefulShutdown` が kill する。
- **Lean（31 個）**:
  - L1–L4 は仕様の誤り（L1, L2）と禁止された証明（L3 `sorry`、L4 `native_decide`）である。
  - LA1–LA20 は、エージェントが書けるファイルだけでゲートを Green にする攻撃の回帰である（DESIGN §11）。例: マクロによる監査の無効化、主張名の乗っ取り、オラクル配線の差し替え（`main` の引数や宣言元を含む）、デコーダの横取りと正規化、カーネルの迂回、lakefile のビルド引数、ビルド時の `#eval`。LA11 は 3 者に共通する一貫した仕様の誤り（Cancel の返金先を dst にする）、LA17 は WF 判定から `now ≥ 0` を外す変異である。
  - 残る 7 個（`*_semantic`）は、字句ガードを外した `make lean-semantic` でも同じ変異を kill できること、すなわち意味論層だけでも検出できることを示す。
- **Quint（Q1–Q3）**: Q1（Expire が status を見ない）と Q2（手数料の切り捨て）は `quint test` が、Q3（拒否で `now` が進む）は 2 状態の不変条件が kill する。

想定する攻撃と対策は [DESIGN §11](docs/DESIGN.md) に、ミュータントの一覧は DESIGN §7.5 にある。`make mutation` の後、`build/mutation/report.txt` に kill の根拠（失敗したテスト名・監査項目）が出力される。

## ディレクトリ

```
lib/                     再利用ライブラリ（ledger を知らない）
  lean/                  Lake package `guardrail`: Check / Oracle / List、監査ドライバ guardrail-audit   [H]
  go/                    module `example.com/guardrail`: itf / replay / oracle / quint / pbt            [T]
  scripts/               lean-forbidden.{sh,awk}, go-guard.sh, go-test-gate.sh, spec-trailers.sh,
                         quint-observe.sh, mutate.sh, test-*.sh                                        [H]
examples/ledger/         利用例（ポイント台帳）
  contract/              constants.json, golden*.jsonl（g1–g16）                     [H]
  lean/                  Spec・Statements・Obligations・Oracle・Main・Json・ビルド構成 [H]、Proofs・Check [A]
  quint/                 ledger.qnt, ledger_test.qnt                                    [H]
  go/                    実装とテスト [A]（spec/, internal/harness/ は [T]）
  mutants/mutants.json   ミューテーション定義（56 個）                                 [H]
Makefile, .github/, AGENTS.md, CLAUDE.md                                                [H]
.guardrail/              spec-paths, required-go-tests（必須テスト 44 件）, golden-required.json   [H]
build/                   生成物（gitignore）: traces/, oracle/, quint/, go/, mutation/
```

[H] / [A] / [T] の意味と詳細な所有権マップは [`AGENTS.md`](AGENTS.md) §2 にある。[T] は、エージェントが編集できるが検査の前提となるコード（trusted）である。

## `lib/` を別のアプリに再利用する

`lib/` はアプリについて何も知らない。新しいアプリ `examples/<app>/` を作る手順は次のとおりである。

1. **契約を書く**: DESIGN に相当する自然言語仕様と、`contract/`（定数・ゴールデンケース）を人間が書いて固定する。
2. **Lean**: 新しい Lake package に `[[require]] name = "guardrail", path = "<相対パス>/lib/lean"` を書く。
   - 書くもの: `Spec`（宣言的）、`Statements`（`def X : Prop`）、`Proofs`、`Check`（`Guardrail.Checks` を返す名前付きチェック）。`Check` については `failures (checks c) = [] ↔ WF ∧ Spec` を証明する。
   - `Obligations.lean` に `theorem <OblNs>.X_holds : <StmtNs>.X [checks] [oracle] := …` を並べる。
   - `Main.lean` は `def main args := Guardrail.Oracle.main <oracle> args` だけにする。JSONL の入出力と終了コードは `Guardrail.Oracle` が DESIGN §5.1 どおりに実装している。
   - 監査は `lib/lean` の `guardrail-audit` がビルド後に行う。アプリ固有の値はすべて引数で渡す（`Makefile` の `LEAN_AUDIT_ARGS` を参照）: `--pkg`, `--import`, `--spec`, `--toolchain-allow`, `--stmts`, `--obligations`, `--bind`, `--oracle-main`, `--oracle-entry`, `--oracle-module`, `--oracle-decoder`, `--oracle-instance`, `--isolate`。
   - 監査ドライバ自身のファイルは、`GUARDRAIL_LEAN_META_FILES` で字句ガードのメタ例外にする。
3. **Quint**: `step = any { … }` の各分岐で名前付きアクションを直接呼ぶ（`mbt::actionTaken` を正しく出すため）。不変条件は `invariant`、非空虚性は `observation` で宣言する。
4. **Go**（module に `replace example.com/guardrail => <相対パス>/lib/go` を書く）:
   - `replay.Adapter[A]`（`Init` / `Apply` / `Observe` / `Abstract`）を実装し、`replay.Dir` でトレースを再生する。`Options.Require`（`#meta.status`・初期 action）と `Options.Coverage` + `NewLabel`（カバレッジのラベル）で空虚な再生を防ぐ。(C) 用の遷移列は `replay.Transitions` で取得する。
   - `oracle.Client` で Lean オラクルを呼ぶ。
   - `pbt.Seed` / `pbt.CaseID` でシードを管理する。
   - `itf` で ITF の値をデコードする。
5. **スクリプトと Makefile**:
   - `lib/scripts/*.sh` は引数だけで動く（bash 3.2 と BSD・GNU の標準ツールで動作する）。
   - `Makefile` では「app layout」節の変数（`LEAN_PKGS`, `QUINT_SPEC`, `OBSERVATIONS`, `ORACLE_BIN`, `GO_APP_DIR`, `MUTANTS` など）と、テスト用の環境変数を差し替える。
   - 次をアプリに合わせて書く: `.guardrail/spec-paths`（仕様パス）、`.guardrail/required-go-tests`（必須テスト）、ゴールデンの最低条件、`.github/CODEOWNERS`（プレースホルダのチーム名を実在のチームに置き換える）、`mutants.json`（`find` は対象ファイルにちょうど 1 回だけ現れる文字列にし、`expect` に kill の根拠となる出力を正規表現で書く）。

スクリプトの仕様:

| スクリプト | 使い方 | 失敗する条件 |
|---|---|---|
| `lean-forbidden.sh DIR...` | `.lean` を Lean の字句規則で走査する（`.lake/` は除外、コメントとリテラルの中身は無視）。lake build の **前** に実行する | 禁止トークン・構文拡張・許可外の属性・`import Lean` がある／Lean と同じに分類できない入力（CR、不正な UTF-8、閉じていない文字列・コメントなど）がある／`lakefile.lean` がある、または `lakefile.toml` に許可リスト外のキーがある／DIR に `.lean` が 1 つもない |
| `go-guard.sh ROOT MODULE_DIR...` | Go のモジュール構成を検査する | 許可したモジュール以外の `go.mod`、ルート以外の `go.work`、`race` タグで変わるパッケージがある |
| `go-test-gate.sh MODULES MODULE_DIR REQUIRED_TESTS JSON_OUT -race=…` | `go test -json` を実行し、必須テストを検証する | 必須テストが実行されない・失敗する・skip される／GOFLAGS に許可外のフラグがある／`go test` が失敗する |
| `spec-trailers.sh BASE [SPEC_PATHS_FILE]` | `BASE..HEAD` の非マージコミットを走査する（パスは NUL 区切りで読む） | トレーラがない・値が不正・複数ある（値が空のものも数える）／仕様パスとそれ以外が同じコミットにある／`weakening` なのに `Spec-Approved-By:` がない |
| `quint-observe.sh SPEC SEED MAX_SAMPLES MAX_STEPS OBS...` | observation ごとに `quint run --observation` を実行する | 観測されないものがある／SPEC で宣言されているのに OBS に列挙されていないものがある |
| `mutate.sh MUTANTS_JSON` | リポジトリのコピーに変異を入れてゲートを実行する（実ツリーは変更しない） | 生き残ったミュータントがある／INVALID（`expect` に一致しない失敗、タイムアウト、ビルドの失敗）がある／`find` が stale である／字句ガードか変異なしのゲートが Red である |

## 限界

保証の前提と限界の詳細は DESIGN §8 にある。要点は次のとおりである。

- **Go の保証はテストによる。** PBT が生成した入力と、Quint トレースが到達した状態列の上での一致であり、Go のコードは形式検証していない。Quint の不変条件も有界ランダムシミュレーションでの検査であり、証明ではない。
- **検査の前提となるコード（trusted）がある。** JSON の形式（`Ledger/Json.lean` の `DecodeRoundTrip` は参照エンコーダの出力だけを縛る）、Go 側のエンコード（`go/spec`）、抽象化写像、Go のテストハーネス（`lib/go`, `internal/harness`）、監査ドライバとその引数、字句ガードである。ビルド時のコード実行を止めるのは、elaborate 前の字句ガードだけである。
- **数値の範囲と ID の形式は三者照合の外にある。** Go が扱う範囲（総量 1e15 以下、時刻 `[0, MaxTime]`）の外と、口座 ID・キーの文字種は、Go の入力検査と単体テストだけで扱う。
- **HTTP 層・並行性・本番 `Clock`・sweeper はテストだけで確かめる。** 並行性は `-race` 付きテストによる実行時の検出である。M14, M17–M19, M22 を kill するテストは Go エージェントが書いた [A] のテストであり、その期待値が §5.3 の契約と合っているかは人間のレビューに依存する。
- **共通モード誤読は検出できない。** 3 者が §4 を同じように誤読し、ゴールデンやシナリオテストも同じ誤りを含めば、機械的な検査では検出できない。人間による §4・`Statements.lean`・Quint モデルのレビュー（DESIGN §6.4）で扱う。
- **カーネル再検査は Lean 自身のカーネルで行う。** 独立実装ではない。監査は `.olean` を検査し、リンク済みのバイナリは検査しない。
- **[H] の保護は運用に依存する。** CODEOWNERS（ブランチ保護で有効化が必要）・トレーラ検査・レビューで担保する。マージコミットは `spec-trailers.sh` の対象外である。
