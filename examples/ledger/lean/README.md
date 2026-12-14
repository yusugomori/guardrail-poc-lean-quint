# ledger (Lean) — 仕様・証明と `ledger-oracle`

Lake package `ledger`（Lean 4.36.0、コアのみ）である。汎用ライブラリ `lib/lean`（package `guardrail`）にパスで依存する。ここにあるものはすべて、`docs/DESIGN.md` の §4・§5.1・§6.1 だけから独立に書いた。

## ビルドと実行

```sh
make lean          # リポジトリのルートで。ゲート（下記）
make lean-audit    # 字句ガード単体
```

`make lean` は次の順に実行する。

1. `lib/scripts/lean-forbidden.sh lib/lean examples/ledger/lean` — **何かを elaborate する前に**実行する（Lean ファイルの elaborate はコードを実行しうる。`#eval`、`initialize`、マクロ、エラボレータ）。
   - 全ファイルで禁止: 証明の穴、ネイティブ評価、`axiom`（`private axiom` を含む）、`unsafe`、`implemented_by`、`extern`、`debug.*` オプション。
   - エージェントが所有するファイルではさらに禁止: 構文・エラボレーションの拡張すべて（`macro`, `macro_rules`, `syntax`, `notation`, `elab`, `initialize`, `#eval`, `run_cmd`, `export` など）、許可リスト外の属性、メタプログラミングの枠組みの import（`Lean`, `Lake`。`Lean.Data.Json` を除く）。
   - `lakefile.lean` は拒否する。`lakefile.toml` には許可リストのキーだけを書ける（`name`, `version`, `defaultTargets`, `[[require]] name/path`, `[[lean_lib]] name/roots`, `[[lean_exe]] name/root/supportInterpreter`。`moreLeanArgs`, `leanOptions`, `extern_lib`, `precompileModules` などは不可）。
2. `lib/lean`（ライブラリと実行ファイル `guardrail-audit`）と本 package（仕様、証明、`Ledger/Obligations.lean`、`ledger-oracle`）で `lake build` を実行する。
3. `guardrail-audit`（`lib/lean/GuardrailAudit.lean`, `lib/lean/Guardrail/Audit.lean`）— **これがゲートである**。ビルドした `.olean` を `importModules` で読み込み（elaborate せず、環境拡張の初期化子も実行しない）、データとして次を検査する。
   - モジュールの由来を、名前ではなく **`.olean` が見つかった場所**（toolchain の sysroot か workspace のビルドディレクトリか）で判定する。`Lake.*` という名前の workspace モジュールも、他と同じく監査する。
   - import: workspace のモジュールが import できる toolchain モジュールは、`Init` と `Lean.Data.Json` の閉包に限る。`Ledger.Spec.*`（`Statements` を含む）が import できるのは `Ledger.Spec.*` と `Guardrail.*` だけである。したがって、エージェントが書いた宣言・マクロ・記法は仕様のスコープに入らない。
   - workspace の全宣言（private・補助宣言を含む）について、`axiom`、`unsafe`、`opaque`/`partial`、`implemented_by`、`extern`、`export`、`init` がないこと。推移的な依存閉包が到達する公理は `propext`、`Classical.choice`、`Quot.sound` だけであること。コンパイラが自動生成する `T.ctorIdx` の置換だけを例外とする。
   - `Ledger.Stmt` 配下の全宣言が `Ledger.Spec.Statements` で宣言された `def … : Prop` であること（パラメタは `checks`/`oracle`/`dec`/`enc` だけ）。各主張 `X` について、`Ledger.Obligations` に定理 `Ledger.Obligation.X_holds` があり、その型が `Ledger.Stmt.X` を `Ledger.checks` / `Ledger.oracle` / `Ledger.Json.instFromJsonCase` / `Ledger.Json.caseToJson` に適用したもの（`--bind`）と**厳密に**一致すること。`Ledger.Obligation` 配下に他の宣言がないこと。
   - 実行ファイルの `main` が厳密に `fun args => Guardrail.Oracle.main Ledger.oracle args` であり、`main` が `Main` に、`Ledger.oracle` が `Ledger.Oracle` に宣言されていること（`--oracle-main`, `--oracle-entry`, `--oracle-module`）。`main` が使う `FromJson Case` インスタンスが、`Ledger.Json` で宣言された `Ledger.Json.instFromJsonCase`、すなわち `DecodeRoundTrip` を証明したデコーダであること（`--oracle-decoder`, `--oracle-instance`）。
   - `Ledger.Json`（デコーダ）が `Ledger.Spec.Types` と `Guardrail.List` だけに依存すること（`--isolate`）。チェッカー・実行器・証明のコードはデコーダから到達できない。
   - workspace の全宣言を、toolchain のモジュールだけを含む環境の上でカーネルに再検査させる（`leanchecker` と同じ処理）。

成功時の最終行:

```
guardrail-audit ok: 26 workspace modules, 983 workspace declarations, 7166 constants in the axiom closure, 51 statements with exact obligations, 983 declarations re-checked by the kernel
```

オラクル（`.lake/build/bin/ledger-oracle`）:

```sh
O=examples/ledger/lean/.lake/build/bin/ledger-oracle
$O < examples/ledger/contract/golden.jsonl ; echo $?   # g1 g2 g4 は ok、g3 g5–g16 は失敗 -> 終了コード 1
$O --constants                                         # JSON 1 行、終了コード 0
```

入出力の契約（DESIGN §5.1.2, §5.1.3）: 空でない入力行 1 行につき 1 行を、入力順に出力する。出力は `{"id":..,"ok":true,"failures":[]}`、`{"id":..,"ok":false,"failures":[..]}`、`{"id":<id|null>,"line":N,"ok":false,"error":"decode: .."}` のいずれかである。終了コードは 2（デコード・入出力のエラー）> 1（仕様違反）> 0 の優先順で、3 は使い方の誤り（引数が空でも `--constants` でもない）である。

## モジュールと所有権

| ファイル | 所有 | 内容 |
|---|---|---|
| `Ledger/Spec/Types.lean` | **[H]** | 定数、`Status`、`Hold`、`State`、`Op`、`Reason`、`Resp`、`Case`、読み取り用のビュー（`accounts`, `balanceOf`, `balance`, `holdAt`） |
| `Ledger/Spec/Fee.lean` | **[H]** | `fee` |
| `Ledger/Spec/Step.lean` | **[H]** | `WF`、`total`、`outcome`（判定表）、`OkEffect`（宣言的な効果）、`Spec` |
| `Ledger/Spec/Statements.lean` | **[H]** | §6.1 の主張 51 個を `def Ledger.Stmt.X : Prop` として置く（チェッカー・オラクル・デコーダに関する主張はそれらをパラメタに取る）。補助定義は、ゴールデンの具体値 `Ledger.Golden.*`（`S0`, `g3`, `g4post`, `g5`）と、失敗名の主張が使う `Ledger.Diag.*` である。import は `Ledger.Spec.*` と `Guardrail.*` だけ |
| `Ledger/Obligations.lean` | **[H]** | `theorem Ledger.Obligation.X_holds : Ledger.Stmt.X [Ledger.checks] [Ledger.oracle] := Ledger.Proofs.X` |
| `Ledger/Oracle.lean` | **[H]** | `Ledger.oracle`（`check c := failures (checks c)`。`OracleUsesChecks` で固定） |
| `Main.lean` | **[H]** | `def main args := Guardrail.Oracle.main Ledger.oracle args`（`--oracle-main` で固定） |
| `Ledger.lean`, `lakefile.toml`, `lake-manifest.json`, `lean-toolchain` | **[H]** | ビルド構成（何を、どの toolchain でビルドするか） |
| `Ledger/Proofs.lean`, `Ledger/Proofs/*.lean` | [A] | 証明と、`SpecTotal` のためだけの参照実行器 `exec`（`Exec.lean`） |
| `Ledger/Check.lean` | [A] | 名前付きの Bool チェック。意味は `ChecksSoundComplete` と `Check*` の主張で固定される |
| `Ledger/Json.lean` | **[H]**（検査の前提となるコード（trusted）） | JSON デコーダ（フィールドごとに独立したパーサで、フィールドをまたぐ処理はない）、参照エンコーダ `caseToJson`、`constantsJson`（Spec の定数から作る）。`DecodeRoundTrip`、`--isolate`、`--oracle-instance` で固定する |

汎用ライブラリ `lib/lean/**`（`Guardrail/{Check,List,Oracle}.lean`、監査ドライバ `Guardrail/Audit.lean` + `GuardrailAudit.lean`、`lakefile.toml`、`lean-toolchain`）は **[H]** であり、共有の検査の前提となるコード（trusted）である。仕様は `Guardrail.List` に、オラクルは `Guardrail.Oracle` に依存する。

**人間が所有し、読むべきファイル**は `Spec/*.lean`（`Statements.lean` を含む）、`Obligations.lean`、`Oracle.lean`、`Main.lean`、`Json.lean` である。`Json.lean` のうち、エンコーダの像の外の形式（キー順、余分なフィールド、`reason` の欠落と `null`）は検査の前提となるコード（trusted）であり、それ以外は `DecodeRoundTrip` で固定される。`Check.lean` と `Proofs/` の意味は主張で固定される。証明義務が欠けているか主張の型と厳密に一致しない場合、または禁止された公理・属性を使った場合、`guardrail-audit` が失敗する。

証明ファイルの構成:
- `Fee`: 手数料の補題（`omega`）
- `Basic`: `Spec`・`outcome`・効果の書き換え補題
- `Reject`: `Reject_*_Exact` 8 個と `NonOkUnchanged`
- `Step`: 決定性、効果、ライフサイクル、冪等性、期限
- `Invariants`: `WFPreserved`、`Conservation`、`NoOverdraft`
- `Exec`: `SpecTotal`
- `Effects`: `Commit/Cancel/ExpireOkEffect`、`TickEffect`、`Replayed_Exact`、`CommitAllowedAfterDeadline`
- `Checker`: `ChecksSoundComplete`
- `Diag`: `Check*`（各失敗名の意味）
- `Oracle`: `OracleUsesChecks`
- `Json`: `DecodeRoundTrip`
- `Witness`: 非空虚性。具体例をカーネルの `decide` で検査し、`ChecksSoundComplete` で移す

エージェントが所有するファイルではマクロ・記法を定義できない（`lean-forbidden.sh`）ので、タクティク列は書き下す。

## Spec の形（DESIGN §6.4 の 5）

`Spec pre op r post := r = outcome pre op ∧ (match r with | .ok => OkEffect pre op post | _ => post = pre)`。

`outcome` は pre-state に対する §4.4 の if 連鎖である。`OkEffect` は post-state を計算せず、pre-state との関係として書く。
- `BalancesChangedBy pre post δ`: 口座が同じ順で同じであり、各口座 `x` がちょうど `δ x` だけ変わる。
- `HoldInserted`: 新しい hold が、前のキーがすべて `<`、後のキーがすべて `>` となる位置に挿入される。
- `HoldReplaced`: キーは同じで、`key` の hold だけが置き換わる。
- `feePool` と `now` は単純な等式で書く。

## 実装上の判断

§6.1 の主張 51 個はすべて証明しており、弱めたものはない。保証の限界は DESIGN §8.3 にまとめてある。DESIGN に解釈の余地があった点について、次のように決めた。

1. **`Resp` は `ok | replayed | rejected (reason)` とする。** §6.1 の `r.outcome ≠ ok` は `r ≠ .ok` と書く。outcome と reason の不正な組み合わせは型として表現できず、デコードエラーになる（§5.1.1）。
2. **`WF` は正準形を含む。** 口座 ID と hold のキーは Lean の `String <`（ASCII ではバイト順）で狭義昇順とし、重複がないことはここから従う。`pre.wf` の検査が正準形も確かめる（§5.1.2）ので、`ChecksSoundComplete` を成り立たせるために必要である。`WF` は §4.3 の WF の箇条（`now ≥ 0` を含む）に従う。`expiresAt` は制約しない（Quint の `holdsWellFormed` とは異なり、PBT の `expiresAt ∈ [now−3, now+3]` の pre-state も WF である）。`now` の上限と ID の文字種は検査しない。
3. **拒否の主張は同値の形にする。** 形は `Spec pre op (.rejected R) post ↔ post = pre ∧ ∃ <op のパラメタ>, op = … ∧ <最初に当たる条件>` である。`HoldNotActive` の再送の例外は含意（`op = .commit key → status ≠ Committed`、`op = .cancel key → status ≠ Cancelled`）で書く。
4. **主張の形。** `ReserveOkEffect` は `post.accounts = pre.accounts` と全口座の新しい残高を明示する。`SettleOnlyFromHeld` は新しい status が op に対応することも述べる。`Reserve/Commit/CancelIdempotent` は `∀ r post, Spec mid op r post ↔ (r = .replayed ∧ post = mid)` と書く。`TerminalAbsorbing`、`SettleOnlyFromHeld`、`NonOkUnchanged`、`SpecDeterministic` は `WF` を前提に取らない。`WitnessOutcomes` は `replayed` の例も含む。
5. **手数料の主張の前提は §6.1 のとおりに保つ。** `FeeMonotone` は前提 `1 ≤ a` を保つ（実際にはすべての `Int` で成り立つ）。`FeeSubadditive` は前提 `1 ≤ a, b` を保つ（負の引数では成り立たない）。`FeeIsCeilBelowCap` は前提を持たない。Lean の `Int` の `/` は床除算なので、すべての `Int` で成り立つ。Go の `/` は 0 方向への切り捨てで、負の分子でだけ結果が異なるが、仕様は `amount < 1` の `fee` を計算しない。
6. **チェッカーの診断名。** `resp.outcome` は outcome と reason の両方を扱う（reason 専用の検査はない）。どの post の検査を走らせるかは、*期待する* outcome で決める。期待が ok 以外なら `post.unchanged`、ok なら `post.balances`、`post.holds`、`post.feePool`、`post.now` である。たとえば g3 と g5 はどちらも `["resp.outcome","post.unchanged"]` になる。
7. **オラクルの出力の細部。**
   - `id` は JSON の文字列のときだけそのまま返し、それ以外は `null` にする（Go の `*string` に合わせるため）。
   - 成功の行には `line` フィールドを付けない。デコードエラーの `line` は 1 始まりの*物理*行番号である（空行も数える）。
   - 各行は前後の空白を除いてから読む（`\r\n` を受け付ける）。フィールドの順序は §5.1.2 のとおりである。
   - `--constants` は Lean のオブジェクトの順序（アルファベット順）でキーを出力する: `{"FEE_BPS":300,"FEE_CAP":5,"FEE_DENOM":10000,"HOLD_TTL":3,"MAX_AMOUNT":1000000}`。`contract/constants.json` と意味として等しいが、バイト列としては等しくない。
   - 出力は 1 行ずつストリームで書く。大量のケースを渡すクライアントは、パイプのデッドロックを避けるため、stdin に書きながら stdout を並行に読み出す必要がある（例: `exec.Cmd` の `Stdout` に `bytes.Buffer` を設定する）。
8. **チェッカー・オラクルに関する主張はパラメタを取る。** `Statements.lean` はエージェントのコードを import できないので、`ChecksSoundComplete`、`CheckerRejects*`、`Check*` は `(checks : Case → Checks)` を、`OracleUsesChecks` はさらに `(oracle : Guardrail.Oracle Case)` を取る。`Obligations.lean` がこれらを `Ledger.checks` / `Ledger.oracle` に適用し、`guardrail-audit --bind` が定数そのものであることを確かめる（`Ledger.Obligation.Ledger.checks` のような名前解決の横取りは拒否される）。
9. **監査はビルドの外で行う。** エージェントから見えるファイルには監査コマンドを置かない。エージェントが import したマクロで再定義されうるからである。監査は workspace の**全**宣言の*推移的な*依存閉包をたどるので、`Ledger` が使う `Guardrail.*` の補題も対象になる。この監査で kill するミュータント（L1–L4、LA1–LA20。一貫した仕様の誤り「Cancel の返金先が dst」の LA11 を含む）は DESIGN §7.5 と §11 にある。
