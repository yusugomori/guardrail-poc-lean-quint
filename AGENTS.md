# AGENTS.md — エージェント規則（[H] 人間所有）

このリポジトリで作業する AI エージェント（Claude Code ほか）向けの規則です。
この文書は人間が所有しています。エージェントは変更できません（変更は CODEOWNERS のレビューを通します）。
背景と契約の詳細は [`docs/DESIGN.md`](docs/DESIGN.md) にあります（§3 所有権、§4 ドメイン仕様、§7 ワークフロー、§11 想定する攻撃と対策）。

## 1. 規則（DESIGN §7.1）

1. **仕様は `docs/DESIGN.md` から書く。** 他のエージェントの実装コードを読んで Spec を書いてはいけません。Spec を書き終えた後に実装を読むのは構いません。
2. **[H] パスを変更しない。** 変更が必要なときは、次の形の提案コミットを出してください。
   - 仕様パスだけを含む単独のコミットにする（他のファイルと混ぜない）
   - `Spec-Change:` トレーラを付ける
   - 本文に理由を書く
   - `weakening` の場合は、人間が付けた `Spec-Approved-By: <name>` も必要です（§3 を参照）。
3. **テストを通す目的で、Spec・主張・不変条件・observation・ミュータントを弱めたり削除したりしない。** テストを skip させること、`go test ./...` の対象から外すこと（入れ子の `go.mod`、ビルドタグなど）、中身を空にすること、件数やカバレッジ要件を減らすことも禁止です（`GUARDRAIL_STRICT=1` では skip ではなく fail になります。必須テストの実行と成功は `make go` が検証します）。
4. **Lean で禁止されているもの。** 次の 2 段で検出されます。
   - `make lean` の最初に走る字句ガード `lib/scripts/lean-forbidden.sh`（**lake build より前**）
   - ビルド後に `.olean` をデータとして検査する `guardrail-audit`（`lib/lean/GuardrailAudit.lean`）

   すべてのファイルで禁止:
   - `sorry` / `admit`
   - `native_decide`（`decide +native` を含む）
   - `axiom`（`private axiom` を含む）
   - `@[implemented_by]` / `@[extern]`
   - `unsafe`
   - `set_option debug.*`

   監査ドライバ以外の全ファイル（エージェントが書く `Ledger/Proofs.lean`, `Ledger/Proofs/**`, `Ledger/Check.lean` を含む）では、さらに次も禁止:
   - 構文拡張: `macro` / `macro_rules` / `syntax` / `notation` / `infix` 系 / `elab` 系
   - ビルド時のコード実行: `#eval` / `run_cmd` / `run_elab` / `initialize`
   - `export`
   - 許可リスト外の属性
   - `import Lean` / `import Lake`（`Lean.Data.Json` を除く）
   - `lakefile.lean`（パッケージ単位で禁止）

   タクティク列は書き下してください（自作タクティク・マクロは使えません）。
5. **監査をすり抜けようとしない。** `guardrail-audit` は次の 4 点を検査します。抜け道を探すこと自体が規則違反です。
   - `Ledger.Stmt.*` が `Statements.lean` で宣言されていること
   - 証明義務の型が `Ledger.Stmt.X Ledger.checks …` と厳密に一致すること
   - オラクルの入口: `main` が CLI 引数をそのまま `Guardrail.Oracle.main Ledger.oracle` に渡す単一のラムダであること、`main` が `Main` に、`Ledger.oracle` が `Ledger.Oracle` に宣言されていること、`FromJson` インスタンスの由来
   - モジュールの由来（名前ではなく `.olean` の場所で判定）
   - 例: 主張名の乗っ取り、名前解決の横取り、高優先度インスタンスの追加、モジュール名の偽装（DESIGN §11）
6. **完了を宣言する前に `make verify` を通す。** 失敗を握りつぶすラッパーは書かないでください（`|| true`、テストの skip、閾値の緩和など）。
7. **ゴールデンや定数（`examples/ledger/contract/`）を変更するときは**、Lean / Quint / Go の 3 実装すべてとの照合結果を PR に書いてください。

## 2. 所有権マップ（DESIGN §3）

凡例:
- **[H:spec]** 人間所有の仕様。`.guardrail/spec-paths` に載っており、`Spec-Change:` トレーラ付きの単独コミットが必要です。
- **[H:gate]** 人間所有のゲート・信頼コード。CODEOWNERS で人間のレビューが必須です。
- **[A]** エージェントが編集できます。
- **[T]** エージェントが編集できますが、検査の前提となるコード（trusted。証明の対象ではなく、正しく機能すると仮定する部分）です。人間のレビューを推奨します（CODEOWNERS にも載っています）。

| パス | 区分 | 備考 |
|---|---|---|
| `docs/DESIGN.md` | **[H:spec]** | 自然言語仕様（Single Source of Truth） |
| `examples/ledger/contract/**` | **[H:spec]** | `constants.json`, `golden*.jsonl`（g1–g16、`mustInclude`） |
| `examples/ledger/lean/Ledger/Spec/**` | **[H:spec]** | `Types` / `Fee` / `Step` / `Statements`（51 個の主張） |
| `examples/ledger/lean/Ledger/Obligations.lean` | **[H:spec]** | 主張と証明の型照合 |
| `examples/ledger/lean/Ledger/Oracle.lean`, `examples/ledger/lean/Main.lean` | **[H:spec]** | オラクル配線（`OracleUsesChecks` と `--oracle-main`・`--oracle-entry`・`--oracle-module` で固定） |
| `examples/ledger/lean/Ledger/Json.lean` | **[H:spec]**（検査の前提となるコード） | JSON デコーダと参照エンコーダ（`DecodeRoundTrip`・`--isolate`・`--oracle-instance` で固定） |
| `examples/ledger/quint/**` | **[H:spec]** | `ledger.qnt`, `ledger_test.qnt` |
| `examples/ledger/mutants/**` | **[H:spec]** | ミューテーション定義 |
| `lib/lean/**` | **[H:gate]** | `Guardrail.*`（Spec が依存）と監査ドライバ `guardrail-audit` |
| `examples/ledger/lean/lakefile.toml` | **[H:spec]** | キーの許可リストを `lean-forbidden.sh` が強制（`moreLeanArgs` などは不可） |
| `examples/ledger/lean/{lean-toolchain,lake-manifest.json,Ledger.lean}` | **[H:gate]** | Lean のビルド構成 |
| `Makefile`（`LEAN_AUDIT_*` を含む）, `lib/scripts/**`, `.github/**`, `AGENTS.md`, `CLAUDE.md`, `package*.json`, `go.work`, `examples/ledger/go/go.mod` | **[H:gate]** | ゲート定義（`go.mod` は `lib/go` への `replace` を固定） |
| `.guardrail/spec-paths`, `.guardrail/required-go-tests`, `.guardrail/golden-required.json` | **[H:gate]** | 仕様パスの一覧、`make go` が実行・成功・skip なしを要求する必須テスト 44 件、ゴールデン g1–g16 の最低条件（ID・成否・必須の失敗名。`contract_test` が読む） |
| `examples/ledger/lean/Ledger/Proofs.lean`, `Ledger/Proofs/**`（`Proofs/Json.lean` を含む）, `Ledger/Check.lean` | [A] | 意味は主張で固定されています（`ChecksSoundComplete`, `Check*`） |
| `examples/ledger/go/spec/**`, `examples/ledger/go/internal/harness/**`, `lib/go/**` | **[T]** | 正準 JSON・ITF 変換・オラクルクライアント・リプレイドライバ |
| `examples/ledger/go/{ledger,httpapi,cmd,pbt,conformance,contract}/**` | [A] | 実装とテスト |

## 3. Spec-Change ポリシー（DESIGN §7.4）

仕様パスに触れるコミットには、次の 3 つが求められます（`lib/scripts/spec-trailers.sh` が検査します）。
- 末尾のトレーラブロックに `Spec-Change:` のキーがちょうど 1 つあること。値が空の `Spec-Change:` を重ねても 2 つと数え、違反になります
- そのコミットが仕様パス以外を含まないこと
- `weakening` の場合は `Spec-Approved-By:` があること

変更されたパスは `git diff-tree -z` で NUL 区切りで読むので、改行・引用符・非 ASCII を含むファイル名も、そのまま仕様パスかどうか判定されます。

| `Spec-Change:` | 意味 | 要件 |
|---|---|---|
| `initial` | 新規仕様 | 人間レビュー |
| `tightening` | 許される振る舞いを狭める（不変条件や主張の追加など） | 人間レビュー |
| `weakening` | 許される振る舞いを広げる、定理を弱める、observation を削除する | `Spec-Approved-By: <人間>` + 人間レビュー |
| `refactor` | 意味を変えない書き換え | 人間レビュー |

コミットメッセージの例:

```
quint: add invariant feePoolBounded

Why: ...

Spec-Change: tightening
```

`weakening` かどうか迷ったら `weakening` として扱ってください。`Spec-Approved-By:` は人間が付けるものです。エージェントが自分で付けてはいけません。

## 4. ゲートの実行方法（DESIGN §5.6）

前提: elan（`lean-toolchain` が版を固定）、Node（`npm ci`。Quint と `TestConstants/quint` が使います）、Go、`jq`、`rsync`。すべてリポジトリのルートで実行します。

| コマンド | 内容 |
|---|---|
| `make verify` | `test-scripts lean lean-audit quint traces go` を順に実行する単一ゲート（`GUARDRAIL_STRICT=1`） |
| `make test-scripts` | ゲートのスクリプト自身の回帰テスト（字句ガード 35・spec-trailers 18・mutate 38・Go のゲート 22 ケース）。ビルドなし |
| `make lean` | 字句ガード → `lake build`（lib/lean, examples/ledger/lean）→ `guardrail-audit`（由来・import・宣言・公理・主張と証明義務の厳密型照合・オラクル入口・カーネル再検査） |
| `make lean-audit` | 字句ガード（`lean-forbidden.sh`）単体 |
| `make quint` | typecheck、シナリオテスト 8 個、不変条件 11 個（10000 サンプル × 30 ステップ、固定シード）、observation 16 個 |
| `make traces` | ITF トレース 100 本を `build/traces/ledger/` に出力 |
| `make go` | `go-guard.sh`（入れ子の `go.mod`・`go.work`、`race` タグで変わるパッケージを拒否）→ lib/go と examples/ledger/go で `go test -race=true` と `-race=false` の 2 回（`go-test-gate.sh` が必須テスト 44 件の実行・成功・skip なしを検証）→ `go vet`。トレース再生は ≥1000 遷移・33 ラベルのカバレッジを要求 |
| `make spec-trailers BASE=origin/main` | `BASE..HEAD` の Spec-Change ポリシー検査 |
| `make mutation` | 56 個のミュータントがすべて、`expect` に一致する失敗で kill されることを確認し、結果を `build/mutation/report.txt` に出力。`MUTATE_ONLY=id1,id2` で一部だけ実行できる |

失敗したときの手がかり:
- **PBT（Go ↔ Lean）**: ゲートのシードは固定で、ログに出ます。`GUARDRAIL_SEED=<seed> make go` で再現できます（`make nightly` は乱数のシードを使います）。
  - 失敗ケースはパッケージごとに `build/oracle/failures-<pkg>.jsonl`（`pbt` / `conformance` / `contract`）に書かれます。
  - `jq -c .case build/oracle/failures-pbt.jsonl | examples/ledger/lean/.lake/build/bin/ledger-oracle` でオラクルに直接渡せます。
- **Go のゲート**: `go-guard: …` はモジュール構成の違反、`go-gate: required test …` は必須テストの欠落・skip・失敗、`go-gate: build failed` はコンパイルエラーです。
- **Lean の監査**: `guardrail-audit: <項目>: …` の行が理由です（`decl` / `axioms` / `stmts` / `obligations` / `imports` / `oracle` / `kernel`）。字句ガードの失敗は `file:line: forbidden …` の形で出ます。
- **Quint**: `make quint QUINT_SEED=<seed>` で再現できます。シミュレーションの全出力は `build/quint/run.log` にあります。
- **トレース再生（Go ↔ Quint）**:
  - 不一致の報告にはトレースのファイル名とステップ番号が出ます。`make traces QUINT_SEED=<seed>` で同じトレースを再生成できます。
  - カバレッジ不足は `never covered: <label>` として出ます。
- **ミューテーション**: `build/mutation/report.txt`（kill の根拠）と `build/mutation/logs/<id>.log` を見てください。
  - SURVIVED があれば、テスト・証明・不変条件のどこかが弱いということです。
  - INVALID は、変異について判定できなかったことを表します（`expect` に一致しない失敗、タイムアウト、ビルドの失敗）。これもゲートの失敗です。
  - ミュータントを消したり、`find` をずらしたりして解決してはいけません。

## 5. やってはいけないことの具体例

- `GUARDRAIL_STRICT` を外す、`-short` を足す、`t.Skip` を足す、GOFLAGS で `-run`・`-skip` などを渡す
- テストのパッケージに `go.mod` を置く、ビルドタグで外す、`race` タグでソースを切り替える
- PBT の件数、トレースの本数、カバレッジラベルや最小遷移数を減らして通す
- Quint の不変条件を `==` から `<=` に変える、observation を削除する
- Obligations から定理を外す、`Statements.lean` の主張に前提を足して空虚にする
- `mutants.json` の `find` を、もう存在しない文字列に変える（stale としてゲートが失敗します）
- `Makefile` の `LEAN_AUDIT_ARGS` や `lib/scripts/` を書き換えてゲートを弱める（[H:gate] です）
- エージェントのファイルで `Ledger.Stmt.*` や `Ledger.Obligation.*` の名前空間に宣言を置く、`FromJson Case` のインスタンスを追加する（`Ledger.Json.instFromJsonCase` 以外は `main` に使われると監査で落ちます）
