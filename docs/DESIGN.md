# DESIGN: Quint × Lean ガードレール PoC（ポイント台帳・送金）

- 対象: ポイント台帳（残高・2相送金・手数料・冪等キー）を Go で実装し、Lean / Quint / プロセスの 3 層ガードレールで囲う
- 本書の目的は、3 つの実装エージェント（Lean / Quint / Go）が **互いに会話せず並行実装できる** ように、契約（名前・型・JSON・コマンド）を固定することである。
  - §4 と §5 が Single Source of Truth である。
  - 各エージェントは **他エージェントのコードではなく本書から** 仕様を書くこと。

---

## 1. ゴール / 非ゴール

### ゴール
1. AI エージェントが書いた Go 実装を、**AI 自身の自己確認ループではなく外部の根拠（人間がレビューした形式仕様）** で検査する仕組みを、動くサンプルで示す。
2. 3 層ガードレール:
   - **Lean 層（意味論・1 ステップ）**: 各 API 呼び出し `(pre, op) → (resp, post)` の正しさを宣言的 Spec として定義し、性質（保存則・過振込なし・手数料の分割耐性など）を証明。Bool チェッカー ⇔ Spec を証明し、`lean_exe` オラクルとして Go の PBT から使う。
   - **Quint 層（プロトコル・多ステップ）**: 冪等キー付き 2 相送金（Reserve → Commit | Cancel | Expire）、クライアント再送、Commit と Expire の競合をモデル化。不変条件を検査し、ITF トレースを生成して Go 実装に再生（conformance）。
   - **プロセス層（エージェント統制）**: 人間所有の仕様ディレクトリ、`Spec-Change:` トレーラ、`sorry`/公理監査、単一ゲート `make verify`、ミューテーションチェック。
3. **三者照合**: 同じ §4 から独立に書かれた 3 つの成果物を相互検査する（Go↔Lean, Go↔Quint, Quint↔Lean）。1 エージェントの誤読は残り 2 つとの不一致として検出される。
4. **ライブラリ化**: ガードレール機構（ITF パーサ、汎用リプレイドライバ、JSONL オラクル基盤、公理監査、ゲートスクリプト）を `lib/` に app 非依存で切り出し、ledger はその利用例 `examples/ledger/` とする。

### 非ゴール（PoC では扱わない）
- 永続化（DB）、認証、マルチテナント、通貨・小数。ストレージはインメモリ + `sync.Mutex`。
- Go コードそのものの形式検証（Go→Lean 変換など）。Go は **テスト（PBT / トレース再生）でのみ** 仕様に照合する。
- Quint の liveness（「いつか必ず決済される」）や Apalache による網羅検証のゲート化（任意ターゲットとしてのみ用意）。
- Go 内部の並行性（ロック粒度）の形式検証。`go test -race` によるストレステストのみ（非形式、限界として明記）。
- freee 型の「実行時に証明を要求する」ランタイムガードは扱わない（§10.4）。

### 参照記事との対応

| 参照 | 取り込む要素 | 本 PoC での置き場所 |
|---|---|---|
| m3tech (Lean API 検証) | 宣言的 Spec、名前付きチェック、`checkSpec_iff`（健全+完全）、JSONL を読む `lean_exe`、PBT で実 API を駆動、CI で `sorry` 禁止 | Lean 層 §5.1/§6.1、`lib/lean/Guardrail/{Check,Oracle}`、Go PBT |
| google/anneal | 人間のレビュー面 = Spec + 検査の前提となるコード（TCB）の一覧、Spec 先行・凍結、`Spec-Change:` 分類とweakening の人間承認、anti-echo、非空虚性 witness、mutation test、`sorry`/独自公理/`native_decide`/`@[implemented_by]` 拒否 | プロセス層 §7、`Statements.lean`（人間所有）/`Proofs`（エージェント所有）分離、`guardrail-audit`、`mutants.json` |
| freee (Lean ランタイムガード) | ビジネスルールを Lean モジュール化、「書き込み前に命題を満たすことを示す」、`#print axioms` チェック | 公理監査（ビルド外ドライバ `guardrail-audit`）。ランタイム証明要求は扱わない（§10.4） |

---

## 2. 全体像

```mermaid
flowchart TB
    SPEC["<b>人間がレビューする仕様</b><br/>docs/DESIGN.md §4（自然言語・Single Source of Truth）"]:::human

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

    CM["どれか 1 つの誤読は (A)(B)(C) の不一致として検出される。<br/>3 者が同じ誤読（common-mode）をした場合は検出できない"]:::warn
    CC --> CM
    CB --> CM
    CA --> CM
    CM --> REV(["最後の砦: 人間による Spec レビュー（§6.4）<br/>§4・Statements.lean・Quint モデルを読む"]):::human

    classDef human fill:#fde2e1,stroke:#c0392b,color:#000
    classDef art fill:#eef2f7,stroke:#34495e,color:#000
    classDef check fill:#d6eaf8,stroke:#2471a3,color:#000
    classDef warn fill:#fff3cd,stroke:#b7950b,color:#000,stroke-dasharray: 4 3
```

*図 2-1: 概念。§4 から 3 つの成果物を独立に書き（Lean の Spec・Statements と Quint モデルは [H:spec] として人間がレビューする）、(A)(B)(C) で相互に照合する。common-mode の誤読は照合では捕まらないので、人間の Spec レビューが最後の砦になる。*

- (A) **Go ↔ Lean**: 到達不能な状態も含む任意の pre-state で 1 ステップを網羅的に検査（境界値重視）。
- (B) **Go ↔ Quint**: 到達可能な多ステップ列（再送・競合・期限切れ）で実装状態がモデル状態と一致するか。
- (C) **Quint ↔ Lean**: Quint トレースの全遷移をオラクルに通し、2 つの仕様が探索範囲で一致することを確認。
- 3 者が **同じ誤読** をした場合（common-mode）は検出できない → 人間による Spec レビュー（§6.4）が最後の砦。

---

## 3. リポジトリ構成と所有権

凡例:
- **[H]** 人間所有。エージェントは `Spec-Change` 手続きなしに変更できない。次の 2 種類がある。
  - **[H:spec]**: `.guardrail/spec-paths` に列挙され、`Spec-Change:` トレーラと単独コミットが必要。
  - **[H:gate]**: ゲート定義・信頼コード。CODEOWNERS で人間レビューが必須。トレーラは不要。
- **[A]** エージェントが編集できる。
- **[T]** エージェントが編集できるが、検査の前提となるコード（trusted。証明の対象ではなく、正しく機能すると仮定する部分）であり、人間レビューを推奨する。CODEOWNERS にも載せる。

```mermaid
flowchart TB
    subgraph ROOT["リポジトリ直下・docs/（仕様・ゲート定義）"]
        direction LR
        DESIGN["docs/DESIGN.md"]:::spec
        CI[".github/workflows/verify.yml<br/>.github/CODEOWNERS"]:::gate
        MK["Makefile<br/>単一ゲート・LEAN_AUDIT_ARGS"]:::gate
        GR[".guardrail/（spec-paths・required-go-tests<br/>golden-required.json）<br/>AGENTS.md / CLAUDE.md・go.work"]:::gate
    end

    subgraph APP["examples/ledger/ — 利用例（ポイント台帳）"]
        direction LR
        subgraph ALEAN["lean/ — Lake package ledger"]
            LPRF["Ledger/Proofs.lean, Proofs/**<br/>Ledger/Check.lean"]:::agent
            LSPEC["Spec/Types・Fee・Step、Statements（51）<br/>Obligations・Oracle・Main・Json<br/>lakefile.toml"]:::spec
            LCFG["lean-toolchain, lake-manifest.json<br/>Ledger.lean"]:::gate
        end
        subgraph AGO["go/ — module example.com/ledger"]
            GTEST["pbt/, conformance/, contract/<br/>(A)(B)(C)・定数・ゴールデン"]:::agent
            GIMPL["ledger/, httpapi/, cmd/ledgerd/<br/>実装"]:::agent
            GTCB["spec/, internal/harness/<br/>正準 JSON・op 適用・オラクル一括照合"]:::tcb
            GMOD["go.mod"]:::gate
        end
        QNT["quint/<br/>ledger.qnt, ledger_test.qnt"]:::spec
        CONTRACT["contract/<br/>constants.json, golden*.jsonl"]:::spec
        MUT["mutants/<br/>mutants.json（56 個）"]:::spec
    end

    subgraph LIB["lib/ — 再利用ライブラリ（ledger を知らない）"]
        direction LR
        subgraph LLEAN["lean/ — Lake package guardrail"]
            GLIB["Guardrail.Check / Oracle / List<br/>Spec が依存する補題・オラクル I/O"]:::gate
            GAUD["Guardrail.Audit + GuardrailAudit.lean<br/>lean_exe guardrail-audit"]:::gate
        end
        GOLIB["go/ — module example.com/guardrail<br/>itf / replay / oracle / quint / pbt"]:::tcb
        SCR["scripts/<br/>lean-forbidden.{sh,awk}・go-guard.sh・go-test-gate.sh<br/>spec-trailers.sh・quint-observe.sh・mutate.sh・test-*.sh"]:::gate
    end

    subgraph LEGEND["凡例（所有権）"]
        direction LR
        K1["[H:spec] 人間所有<br/>Spec-Change トレーラ必須"]:::spec
        K2["[H:gate] 人間所有<br/>CODEOWNERS レビュー必須"]:::gate
        K3["[A] エージェントが編集"]:::agent
        K4["[T] エージェントが編集<br/>検査の前提となるコード・人間レビュー推奨"]:::tcb
    end

    LPRF -->|"証明・チェッカー"| LSPEC
    LSPEC -->|"[[require]] path = lib/lean"| GLIB
    GTEST -->|"テスト対象"| GIMPL
    GTEST --> GTCB
    AGO -->|"go.work use / go.mod replace => lib/go"| GOLIB
    GAUD -.->|"ビルド後に全 .olean を監査・カーネル再検査"| ALEAN
    CI -->|"make test-scripts / lean / lean-audit / quint / traces / go<br/>spec-trailers / mutation / nightly"| MK
    MK -->|"字句ガード・Go のゲート・observation・トレーラ検査・mutate"| SCR
    MK -->|"guardrail-audit LEAN_AUDIT_ARGS"| GAUD
    SCR -.->|"mutate.sh が読む"| MUT
    APP ~~~ LEGEND

    classDef spec fill:#fde2e1,stroke:#c0392b,color:#000
    classDef gate fill:#fff3cd,stroke:#b7950b,color:#000
    classDef agent fill:#d4edda,stroke:#1e8449,color:#000
    classDef tcb fill:#d6eaf8,stroke:#2471a3,color:#000
```

*図 3-1: 構成と所有権。色が所有権（赤 [H:spec]・黄 [H:gate]・緑 [A]・青 [T]）、矢印が主な依存（ledger の Lean → `lib/lean`、ledger の Go → `lib/go`、Makefile/CI → スクリプトと監査ドライバ）。`lib/` は ledger を知らない。ファイル単位の詳細は下のツリー。*

```
guardrail-poc-lean-quint/
├─ docs/DESIGN.md                        [H:spec] 本書
├─ AGENTS.md, CLAUDE.md                  [H:gate] エージェント規則（§7.1）。CLAUDE.md は AGENTS.md を参照するだけ
├─ .github/CODEOWNERS                    [H:gate] [H]/[T] パスを人間チームに割当（チーム名はプレースホルダ）
├─ .github/workflows/verify.yml          [H:gate] CI（§7.3）
├─ .github/actions/setup-toolchains/     [H:gate] CI の共通セットアップ（elan / Node / Go / .lake キャッシュ）
├─ .guardrail/                           [H:gate]
│  ├─ spec-paths                         仕様パスのプレフィクス一覧（トレーラ検査が使用）
│  ├─ required-go-tests                  `make go` が実行・成功・skip なしを要求する Go のテスト 44 件（§7.3）
│  └─ golden-required.json               ゴールデン g1–g16 の最低条件（ID・成否・必須の失敗名。§5.1.4）
├─ Makefile                              [H:gate] 単一ゲート（§5.6）。`LEAN_AUDIT_*` 変数（監査ポリシー）を含む
├─ package.json / package-lock.json      [H:gate] Quint 0.35.0（npx quint）
├─ go.work                                         lib/go と examples/ledger/go を束ねる
├─ .gitignore                                      build/, **/.lake/, node_modules/, _apalache-out/
├─ build/                                          生成物（gitignore）: traces/, oracle/, quint/, mutation/
│
├─ lib/                                  ── 再利用ライブラリ（ledger を一切知らない）
│  ├─ lean/                              [H:gate] Lake package `guardrail`（core のみ、Mathlib なし）。全体が信頼コード
│  │  ├─ lakefile.toml, lean-toolchain, lake-manifest.json   (leanprover/lean4:v4.36.0)
│  │  ├─ Guardrail.lean, Guardrail/{Check,Oracle,List}.lean  Spec が依存する補題・オラクル I/O
│  │  ├─ Guardrail/Audit.lean            監査ロジック（§5.4.1）
│  │  └─ GuardrailAudit.lean             `lean_exe guardrail-audit` のエントリ
│  ├─ go/                                [T] module `example.com/guardrail`（stdlib のみ）
│  │  └─ itf/ replay/ oracle/ quint/ pbt/
│  └─ scripts/                           [H:gate]
│     ├─ lean-forbidden.sh   字句ガード（lake build の前に実行）。解析器の本体は lean-forbidden.awk
│     ├─ lean-keywords.txt   字句ガードが使う Lean のキーワード表（ツールチェーンの更新時に作り直す）
│     ├─ go-guard.sh         Go のモジュール構成の検査（`make go` の最初に実行）
│     ├─ go-test-gate.sh     `go test -json` を読み、必須テストの実行と成功を検証する
│     ├─ spec-trailers.sh    Spec-Change トレーラ検査
│     ├─ quint-observe.sh    observation（非空虚性）を 1 つずつ検査
│     ├─ mutate.sh           ミューテーションランナー
│     └─ test-*.sh           上のスクリプト自身の回帰テスト（`make test-scripts`）
│
└─ examples/ledger/                      ── 利用例（ポイント台帳）
   ├─ contract/                          [H:spec]
   │  ├─ constants.json                  §4.1 の定数（3 実装が照合）
   │  ├─ golden.jsonl                    §5.1.4 のゴールデンケース（g1–g16）
   │  └─ golden.expected.jsonl           その期待出力（`ok` と任意の `mustInclude`）
   ├─ lean/                              Lake package `ledger`（guardrail を path require）
   │  ├─ lakefile.toml                    [H:spec]（キー許可リストを字句ガードが強制）
   │  ├─ lean-toolchain, lake-manifest.json, Ledger.lean   [H:gate] ビルド構成
   │  ├─ Ledger/Spec/Types.lean          型・定数                  [H:spec]
   │  ├─ Ledger/Spec/Fee.lean            手数料定義                [H:spec]
   │  ├─ Ledger/Spec/Step.lean           WF, total, outcome, OkEffect, Spec [H:spec]
   │  ├─ Ledger/Spec/Statements.lean     定理の「主張」51 個を `def X : Prop` で列挙（ほかに補助定義 `Golden.*` 4 個・`Diag.*` 5 個） [H:spec]
   │  ├─ Ledger/Obligations.lean         主張と証明の型照合（証明義務 `X_holds : Stmt.X [checks] [oracle]`） [H:spec]
   │  ├─ Ledger/Oracle.lean              `Ledger.oracle`（check = failures ∘ checks） [H:spec]
   │  ├─ Main.lean                       `main args := Guardrail.Oracle.main Ledger.oracle args` [H:spec]
   │  ├─ Ledger/Proofs.lean, Ledger/Proofs/*.lean   証明（`Proofs/Json.lean` の `DecodeRoundTrip` を含む）・witness・参照実行関数 `exec` [A]
   │  ├─ Ledger/Check.lean               名前付き Bool チェック     [A]（Spec と同値・各診断名の意味を証明済み）
   │  └─ Ledger/Json.lean                FromJson インスタンス・参照エンコーダ `caseToJson`・`constantsJson` [H:spec]（検査の前提となるコード）
   ├─ quint/                             [H:spec]
   │  ├─ ledger.qnt                      module `ledger`
   │  └─ ledger_test.qnt                 module `ledger_test`（シナリオテスト）
   ├─ go/                                module `example.com/ledger`
   │  ├─ go.mod                          require example.com/guardrail v0.0.0 + replace => ../../../lib/go [H:gate]
   │  ├─ ledger/                         実装（Service, fee, clock, sweeper）[A]
   │  ├─ httpapi/, cmd/ledgerd/          HTTP 薄層・サーバ           [A]
   │  ├─ spec/                           正準 State/Case JSON と変換（impl→, ITF→）[T]
   │  ├─ internal/harness/               生成物の場所・op 適用・Result.Hold 検査・競合のラベル付け・オラクル一括照合 [T]
   │  ├─ pbt/                            (A) PBT → オラクル        [A]
   │  ├─ conformance/                    (B)+(C) トレース再生・カバレッジ要件 [A]
   │  └─ contract/                       定数・ゴールデン照合テスト [A]
   └─ mutants/mutants.json               ミューテーション定義（§7.5）[H:spec]
```

`.guardrail/spec-paths`:
```
docs/DESIGN.md
examples/ledger/contract/
examples/ledger/lean/Ledger/Spec/
examples/ledger/lean/Ledger/Obligations.lean
examples/ledger/lean/Ledger/Oracle.lean
examples/ledger/lean/Ledger/Json.lean
examples/ledger/lean/Main.lean
examples/ledger/lean/lakefile.toml
examples/ledger/quint/
examples/ledger/mutants/
```

ゲート定義（`Makefile`, `lib/lean/`, `lib/scripts/`, `.github/`, `.guardrail/`, `AGENTS.md`, Lean のビルド構成）は CODEOWNERS で人間レビュー必須にする。これらは Spec-Change トレーラの対象外である。

**所有区分の理由**:
- `lib/lean/**` は [H:gate] である。Spec が `Guardrail.List` に依存し、オラクルが `Guardrail.Oracle` に依存し、監査ドライバが `Guardrail.Audit` にあるため、ここは検査の前提となるコードである。
- `Main.lean` と `Ledger/Oracle.lean` は [H:spec] である。オラクルの配線を差し替えると、オラクルが失敗名を握りつぶせるため（§11 A3）。
- `Ledger/Json.lean` は [H:spec] で、検査の前提となるコードである。デコーダはオラクルが何を検査するかを決めるため（§11 A3g）。中身は `DecodeRoundTrip` と `--isolate` で縛り、残る形式上の細部（キー順・余分なフィールド・`reason` の欠落と null）だけを前提とする。
- `.guardrail/required-go-tests` と `.guardrail/golden-required.json` は [H:gate] である。Go のテストは [A] なので、テストを対象から外す・空にする・skip させる変更や、ゴールデンの判定を反転する変更を、[A] のコードの外で検出するため（§7.3, §5.1.4）。
- Lean のビルド構成は人間所有である。`lakefile.toml` は [H:spec]（spec-paths に載せ、Spec-Change トレーラを要求する）、`lean-toolchain`・`lake-manifest.json`・`Ledger.lean` は [H:gate]。`lakefile.lean` 化、`Lake.*` 名の偽装、ビルド引数の変更を防ぐため（§11 A4, A10, LA16）。
- `lib/go/**`・`internal/harness/`・`spec/` は [T] である。オラクルクライアントやリプレイドライバが失敗を握りつぶすとゲート全体が空虚になるので、CODEOWNERS でレビューを求める。[H] にするかは §10.12 で扱う。

---

## 4. ドメイン仕様（Single Source of Truth）

### 4.1 定数（`examples/ledger/contract/constants.json` と完全一致）

```json
{"FEE_BPS":300,"FEE_DENOM":10000,"FEE_CAP":5,"MAX_AMOUNT":1000000,"HOLD_TTL":3}
```

### 4.2 手数料

`fee(a) = min(FEE_CAP, ceil(a * FEE_BPS / FEE_DENOM)) = min(5, (a*300 + 9999) div 10000)`（`1 ≤ a ≤ MAX_AMOUNT` のときのみ定義・使用。**金額検証の後に計算すること**）

| amount | 1–33 | 34–66 | 67–100 | 101–133 | ≥134 |
|---|---|---|---|---|---|
| fee | 1 | 2 | 3 | 4 | 5 (cap) |

切り上げ＋上限なので劣加法的: `fee(a+b) ≤ fee(a)+fee(b)` ⇒ 分割送金で手数料を減らせない（切り捨てだと `fee(33)+fee(33)+fee(34)=0+0+1 < fee(100)=3` で回避可能）。

### 4.3 状態

| 要素 | 型 | 意味 |
|---|---|---|
| `now` | Int (≥0) | 論理時刻。`Tick` でのみ +1 |
| `balances` | AccountId → Int | **利用可能**残高（保留分は含まない）。≥0 |
| `holds` | Key → Hold | 冪等キーごとの保留。一度作られたら削除されない |
| `feePool` | Int (≥0) | 徴収済み手数料 |

`Hold = { src, dst, amount, fee, expiresAt, status }`, `status ∈ {Held, Committed, Cancelled, Expired}`（`Held` 以外は終端）。
`AccountId` / `Key` は ASCII `[a-z0-9_-]{1,32}` / `[A-Za-z0-9_-]{1,64}`（バイト順＝Lean の `String <` 順にするため ASCII 限定）。

**総量** `total(s) = Σ balances + Σ_{status=Held} (amount + fee) + feePool`。全操作で不変。

**WF（整形式）**: アカウント ID 重複なし・キー重複なし／全残高 ≥0／feePool ≥0／`now ≥ 0`／各 hold について `src,dst ∈ accounts`, `src ≠ dst`, `1 ≤ amount ≤ MAX_AMOUNT`, `fee = fee(amount)`。

### 4.4 操作と判定順（上から最初に当たった行が結果。`rejected`/`replayed` では状態は **完全に不変**、`now` も含む）

**Reserve(key, src, dst, amount)** — 送金依頼。資金を `amount+fee` だけ src から保留。
1. `key ∈ holds`:
   - 既存 hold の `(src,dst,amount)` が一致 → **replayed**（status を問わない。再送は何度でも同じ結果）
   - 不一致 → rejected **KeyConflict**
2. `amount < 1 ∨ amount > MAX_AMOUNT` → rejected **InvalidAmount**
3. `src ∉ accounts ∨ dst ∉ accounts` → rejected **UnknownAccount**
4. `src = dst` → rejected **SameAccount**
5. `balances[src] < amount + fee(amount)` → rejected **InsufficientFunds**（ちょうど同額は成功）
6. **ok**: `balances[src] -= amount + fee(amount)`; `holds[key] := {src,dst,amount,fee(amount), now+HOLD_TTL, Held}`

拒否された Reserve はキーを記録しない（同じキーで条件を直して再送できる）。

**Commit(key)** — 確定。
1. `key ∉ holds` → rejected **UnknownKey**
2. status = Committed → **replayed**
3. status ≠ Held → rejected **HoldNotActive**
4. **ok**: `balances[dst] += amount`; `feePool += fee`; status := Committed

**Cancel(key)** — クライアント取消。
1. UnknownKey　2. status = Cancelled → **replayed**　3. status ≠ Held → **HoldNotActive**
4. **ok**: `balances[src] += amount + fee`（手数料も全額返金）; status := Cancelled

**Expire(key)** — システム（sweeper）による期限切れ解放。冪等ではない。
1. UnknownKey　2. status ≠ Held → **HoldNotActive**　3. `now < expiresAt` → rejected **NotYetExpired**
4. **ok**: `balances[src] += amount + fee`; status := Expired

**Tick** — `now += 1`、常に ok。

**競合の意味論**: Commit は status=Held なら期限後でも成功する。よって `now ≥ expiresAt ∧ Held` の状態では Commit と Expire の両方が有効で、先に適用された方が勝ち、もう一方は `HoldNotActive`（Commit 後の再 Commit は `replayed`）。実装は「status 確認と更新」を 1 つのクリティカルセクションで行うこと。

**Reason の全集合（PascalCase、3 実装でこの綴り）**:
`KeyConflict, InvalidAmount, UnknownAccount, SameAccount, InsufficientFunds, UnknownKey, HoldNotActive, NotYetExpired`

---

## 5. 固定契約

### 5.1 Lean オラクル（JSONL）

#### 5.1.1 入力: 1 行 1 ケース（UTF-8、`\n` 区切り、空行は無視）

```json
{"id":"pbt:seed=42:n=17",
 "pre":{"now":0,"feePool":0,
        "balances":[{"account":"alice","balance":100},{"account":"bob","balance":50}],
        "holds":[{"key":"k1","src":"alice","dst":"bob","amount":10,"fee":1,"expiresAt":3,"status":"Held"}]},
 "op":{"type":"Reserve","key":"k2","src":"alice","dst":"bob","amount":40},
 "resp":{"outcome":"ok","reason":null},
 "post":{ ...pre と同形... }}
```

- `op.type ∈ {"Reserve","Commit","Cancel","Expire","Tick"}`。Reserve は `key,src,dst,amount`、Commit/Cancel/Expire は `key`、Tick はフィールドなし。
- `resp.outcome ∈ {"ok","replayed","rejected"}`、`reason` は rejected のとき §4.4 の Reason 文字列、それ以外は `null`（欠落も null 扱い）。outcome/reason の組み合わせ不正・未知の文字列は **デコードエラー**。
- 数値は JSON 整数（Lean 側は `Int`、負値もデコード可能＝不正金額のテストに必要）。
- **正準形**: `balances` は `account` 昇順（バイト順・厳密増加）、`holds` は `key` 昇順（厳密増加）。正準化は Go ハーネスの責務（検査の前提となるコード）で、Lean は `wf` チェックで検査する。
- 未知フィールドは無視（`id` 以外の付加情報を載せてよい）。

#### 5.1.2 出力: 入力 1 ケースにつき必ず 1 行（入力順）

```json
{"id":"pbt:seed=42:n=17","ok":true,"failures":[]}
{"id":"pbt:seed=42:n=18","ok":false,"failures":["resp.outcome","post.balances"]}
{"id":null,"line":19,"ok":false,"error":"decode: <message>"}
```

チェック名（最小集合。Lean エージェントは細分化してよいが、接頭辞は維持）:
`pre.wf`（pre の WF・正準形。**ハーネス側のバグ**を意味する）, `resp.outcome`, `post.unchanged`, `post.balances`, `post.holds`, `post.feePool`, `post.now`。

#### 5.1.3 終了コード / フラグ
| code | 意味 |
|---|---|
| 0 | 全ケース ok |
| 1 | 1 件以上の Spec 違反（デコードエラーなし） |
| 2 | 1 件以上のデコード/入出力エラー（1 より優先。残りの行は処理を続ける） |
| 3 | 使用法エラー |

- `ledger-oracle --constants` → `constants.json` と意味的に同一の JSON を 1 行出力して exit 0。
- 生成物: `examples/ledger/lean/.lake/build/bin/ledger-oracle`（約 100MB、Lean ランタイム同梱）。

#### 5.1.4 ゴールデンケース（Lean エージェントが `contract/golden*.jsonl` に転記。`S0 = {"now":0,"feePool":0,"balances":[{"account":"alice","balance":100},{"account":"bob","balance":50}],"holds":[]}`）

| id | op | resp | post | 期待 |
|---|---|---|---|---|
| g1-reserve-exact | Reserve k1 alice→bob 97 | ok | alice 0, hold k1 {97, fee 3, expiresAt 3, Held} | ok |
| g2-insufficient | Reserve k1 alice→bob 98 | rejected InsufficientFunds | = S0 | ok |
| g3-floor-fee-bug | Reserve k1 alice→bob 98 | ok | alice 0, hold k1 {98, fee 2, …} | **fail**（`resp.outcome` を含む） |
| g4-commit | (pre = g1 の post) Commit k1 | ok | bob 147, feePool 3, k1 Committed | ok |
| g5-double-release | (pre = g4 の post, now 3) Expire k1 | ok | alice 100, k1 Expired | **fail** |

`golden.expected.jsonl` は `{"id":..,"ok":..}` と任意の `mustInclude`（failures は「含む」判定で Go テストが照合）。

**誤りを狙うゴールデン g6–g16**（どれも期待は **fail**。`mustInclude` に挙げたチェック名が failures に含まれること）:

| id | 内容 | `mustInclude` |
|---|---|---|
| g6-commit-no-feepool-credit | Commit ok で bob に入金されたが feePool が 0 のまま | `post.feePool` |
| g7-tick-wrong-now | Tick で now が 2 進む | `post.now` |
| g8-rejected-but-state-changed | InsufficientFunds で拒否したのに alice の残高が減っている | `post.unchanged` |
| g9-pre-not-wf | pre が WF でない（ハーネス側のバグを表す） | `pre.wf` |
| g10-cancel-refunds-dst | Cancel の返金が dst に入る（3 者に共通する Spec の誤りの具体例。§6.1） | `post.balances` |
| g11-wrong-reason | amount 0 の Reserve に UnknownAccount を返す（正しくは InvalidAmount） | `resp.outcome` |
| g12-reserve-wrong-expiresAt | Reserve ok で作る hold の `expiresAt` が誤り | `post.holds` |
| g13-reserve-wrong-hold-fee | Reserve ok で作る hold の `fee` が誤り | `post.holds` |
| g14-reserve-wrong-hold-amount | Reserve ok で作る hold の `amount` が誤り | `post.holds` |
| g15-reserve-hold-src-dst-swapped | Reserve ok で作る hold の src/dst が入れ替わっている | `post.holds` |
| g16-untouched-account-changed | 操作に無関係な口座の残高が変わっている | `post.balances` |

g12–g16 は、デコーダがフィールドを書き換え・正規化しても気づけるように、hold の各フィールドと無関係な口座を個別に狙ったケースである（`DecodeRoundTrip` と対になる）。

`golden.expected.jsonl` の各行は `{"id","ok"}` に加えて、任意で `"mustInclude":[...]` を持つ。g3 は `["resp.outcome"]`、g5 は `["resp.outcome","post.unchanged"]` を持つ。Go の `contract.TestGolden` は、挙げられた各名前が failures に含まれることを確認する。

**ゴールデンの最低条件**: g1–g16 の ID・成否・必須の失敗名を `.guardrail/golden-required.json`（[H:gate]）に置く。g5 の必須の失敗名は `resp.outcome` と `post.unchanged` である。`contract_test` がこのファイルを読み（`TestGolden`。読み込みの自己テストは `TestGoldenRequired`）、列挙された各ケースが `golden.jsonl` と `golden.expected.jsonl` に同じ成否で載っていること、必須の失敗名が期待出力の `mustInclude` とオラクルの failures の両方に含まれることを確かめる。契約ファイルはケースを足せるが、ここに挙げたケースを消す・反転する・弱めることはできない。

### 5.2 Quint モデル（`examples/ledger/quint/ledger.qnt`, module `ledger`）

#### 5.2.1 宣言（名前・型を固定。ITF に出るのでこの綴りで）

```quint
module ledger {
  pure val FEE_BPS = 300
  pure val FEE_DENOM = 10000
  pure val FEE_CAP = 5
  pure val MAX_AMOUNT = 1000000
  pure val HOLD_TTL = 3
  pure val ACCOUNTS = Set("alice", "bob", "carol")
  pure val INIT_BALANCES = Map("alice" -> 200, "bob" -> 50, "carol" -> 0)
  pure val TOTAL_SUPPLY = ACCOUNTS.fold(0, (s, a) => s + INIT_BALANCES.get(a))   // = 250（導出）
  pure val KEYS = Set("k1", "k2", "k3")
  pure val SRC_DST = ACCOUNTS.union(Set("mallory"))                       // mallory は未登録
  pure val AMOUNTS =                                                      // 境界値に偏らせたサンプリング集合
    Set(-1, 0, MAX_AMOUNT, MAX_AMOUNT + 1)                // InvalidAmount / 正当だが残高不足
      .union(Set(1, 33, 34, 66, 67, 100, 101, 133, 134))  // §4.2 の表の境界
      .union(Set(166, 167))                               // ceil 手数料 5（上限は効かない）/ 6 → 上限 5
      .union(Set(10, 50, 80, 120, 150, 180))              // 各手数料帯の内点（180 は上限が効く）
      .union(Set(48, 49))                                 // bob: ちょうど同額（48+2=50）/ +1
      .union(Set(195, 196))                               // alice: ちょうど同額（195+5=200、上限が効く）/ +1

  type HoldStatus = Held | Committed | Cancelled | Expired
  type Hold = { src: str, dst: str, amount: int, fee: int, expiresAt: int, status: HoldStatus }
  type Reason = KeyConflict | InvalidAmount | UnknownAccount | SameAccount
              | InsufficientFunds | UnknownKey | HoldNotActive | NotYetExpired
  type Result = Init | Ok | Replayed | Rejected(Reason)

  // 比較対象（conformance で Go と照合）
  var balances: str -> int
  var holds: str -> Hold
  var feePool: int
  var now: int
  var lastResult: Result
  // ゴースト（照合対象外。名前は必ず ghost で始める。Go の FromITF は ghost* と mbt::* だけを無視し、それ以外の未知変数はエラーにする）
  var ghostDebits: str -> int        // KEYS.mapBy(_ => 0) で初期化。Reserve ok 回数
  var ghostSettles: str -> int       // Commit/Cancel/Expire ok 回数
  var ghostPrevBalances: str -> int  // 直前ステップの pre-state（2 状態不変条件用。init では初期状態）
  var ghostPrevHolds: str -> Hold
  var ghostPrevFeePool: int
  var ghostPrevNow: int

  pure def feeOf(a: int): int    // §4.2 と同じ式
  action reserve(key: str, src: str, dst: str, amount: int): bool
  action retryReserve(key: str): bool   // = reserve(key, holds.get(key).src, .dst, .amount)
  action commit(key: str): bool
  action cancel(key: str): bool
  action expire(key: str): bool
  action tick: bool
}
```

- **全アクションは常に有効**（拒否も `lastResult' = Rejected(..)` + 状態不変の遷移）。デッドロックは禁止（`quint verify` はデッドロックを違反扱いにし、`quint run` はトレースを黙って短縮する）。
- `init`: `balances = INIT_BALANCES, holds = Map(), feePool = 0, now = 0, lastResult = Init`。ゴーストは全 KEYS → 0、`ghostPrev*` は初期状態。
- 各アクションは補助アクション `savePrev` で `ghostPrev*` に pre-state を記録する（アクション内部で呼ぶので `mbt::actionTaken` は変わらない）。
- **初期残高と `AMOUNTS` の理由**:
  - 上限 `min(FEE_CAP, ..)` が効くのは amount ≥ 167（残高 ≥ 172 が必要）である。初期残高を alice 200（総量 250）にするのは、上限が効く Reserve を到達可能にするためである。総量 150 では上限が死んだコードになる。
  - `AMOUNTS` を境界値に偏らせるのは、`1.to(140)` のような一様サンプリングでは境界にほとんど当たらないためである（`obsFeeCap` が 10000 サンプルで 0 回になる）。
  - Go の conformance は任意の初期状態を `state0` から再生するので、これらのリテラルには依存しない。

#### 5.2.2 `step` の形（`mbt::actionTaken` を正しく出すため **この形を厳守**）

```quint
  action step = any {
    // --- 基本分岐（全 Reason を生む） ---
    nondet key = KEYS.oneOf()
    nondet src = SRC_DST.oneOf()
    nondet dst = SRC_DST.oneOf()
    nondet amount = AMOUNTS.oneOf()
    reserve(key, src, dst, amount),
    nondet key = holds.keys().oneOf()     // holds が空なら分岐ごと無効
    retryReserve(key),
    nondet key = KEYS.oneOf()
    commit(key),
    nondet key = KEYS.oneOf()
    cancel(key),
    nondet key = KEYS.oneOf()
    expire(key),
    tick,
    // --- バイアス分岐（同じアクションを直接呼ぶ。pick 集合が空なら無効） ---
    //  reserve: 新規キー・残高のある src・src 以外の dst・払える amount（→ ok。ちょうど同額・上限が効く手数料を含む）
    //  reserve: 記録済みキーを同じ src/amount、任意の dst ≠ src で再送（→ replayed または KeyConflict）
    //  commit / cancel / expire: key ∈ holds.keys()
    //  expire ×2, commit ×1: key ∈ expirableKeys（Held ∧ now ≥ expiresAt。競合の両順序を出す）
    //  tick ×2（計 3 個。hold が実際に期限に達するように）
  }
```

`any` は **有効な** 分岐から一様に選ぶので、重複分岐は重みとして働く。

バイアス分岐の制約:
- どの分岐も 6 アクションのいずれかを直接呼ぶ（ラッパーなし）。
- nondet 名と型は `key: str, src: str, dst: str, amount: int` のまま。`mbt::nondetPicks` のフィールドもこの 4 つのまま。
- バイアス分岐が生む遷移は、すべて基本分岐でも生成できる（意味論は変えず、分布だけを変える）。

分布（`make traces` の固定シード、3000 遷移）:
- UnknownKey は 14% である（基本分岐だけなら 52%）。
- Reserve ok は 240、Expire ok は 32 である（基本分岐だけならそれぞれ 55、2）。
- 競合の両順序と、上限が効く Reserve が出る。
- §4.4 が生みうる action:outcome 組がすべて出る。Quint のアクション単位で 21 個（`reserve:replayed` と `retryReserve:replayed` を別に数える）、§4.4 の操作単位（conformance のカバレッジのラベル）では 20 個である。

ITF について確認済みの事実（Go の `lib/go/itf` はこれを前提にする）:
- `mbt::actionTaken` は **`any` の分岐で呼ばれた名前付きアクション名**（`reserve`, `retryReserve`, `commit`, `cancel`, `expire`, `tick`。初期状態は `init`）。ラッパーアクションを挟むとラッパー名になるので挟まない。
- `mbt::nondetPicks` は **全分岐の nondet 名の和集合** のレコード。値は `{"tag":"Some","value":V}` / `{"tag":"None","value":{"#tup":[]}}`。同名 nondet は 1 フィールドに合流するので **同名は同型（`key: str`）** とする。
- 整数は常に `{"#bigint":"123"}`、文字列は生の JSON 文字列、レコードは素の object、Map は `{"#map":[[k,v],...]}`、Set は `{"#set":[...]}`、タプルは `{"#tup":[...]}`、sum 型は `{"tag":"Rejected","value":{"tag":"InsufficientFunds","value":{"#tup":[]}}}`。
- `vars` 配列には mbt キーが重複して出る（無視する）。`#meta.status` は `"ok"` / `"violation"`。

#### 5.2.3 不変条件（`invariant` キーワードで宣言＝`quint run` が自動検査。計 11 個）

| 名前 | 内容 |
|---|---|
| `conservation` | `Σ balances + Σ_{Held}(amount+fee) + feePool == TOTAL_SUPPLY`（= 250） |
| `noOverdraft` | 全 ACCOUNTS で `balances ≥ 0` |
| `feePoolNonNeg` | `feePool ≥ 0` |
| `holdsWellFormed` | 全 hold: `src≠dst`, 両者 ∈ ACCOUNTS, `1≤amount≤MAX_AMOUNT`, `fee==feeOf(amount)`, `expiresAt ≤ now + HOLD_TTL` |
| `debitAtMostOnce` | 全 KEYS で `ghostDebits ≤ 1`（キーごとに引落しは高々 1 回） |
| `settleAtMostOnce` | 全 KEYS で `ghostSettles ≤ 1`（解放/確定は高々 1 回） |
| `settledIffTerminal` | `k ∈ holds` について `status ≠ Held ⇔ ghostSettles(k) == 1`、かつ `k ∉ holds ⇒ ghostDebits(k)==0` |
| `expiredOnlyAfterDeadline` | `status == Expired ⇒ expiresAt ≤ now` |
| `nonOkUnchanged` | `lastResult ∈ {Replayed, Rejected(_)} ⇒ balances/holds/feePool/now がすべて ghostPrev* と等しい`（§4.4「状態は完全に不変、now も含む」） |
| `tickOnlyAdvancesNow` | `now == ghostPrevNow ∨ (now == ghostPrevNow + 1 ∧ lastResult == Ok ∧ balances/holds/feePool 不変)` |
| `holdsMonotone` | ghostPrevHolds の各 hold が同じ `src,dst,amount,fee,expiresAt` で残り、終端状態の hold は完全に不変（§4.3） |

2 状態の不変条件（`nonOkUnchanged`・`tickOnlyAdvancesNow`・`holdsMonotone`。`ghostPrev*` を使う）を置く理由: 1 状態の性質だけでは、「拒否で `now` が進む」「Commit ok で `now` が進む」といった誤りを検出できない（ミュータント Q3、`examples/ledger/quint/README.md` の自己検査表）。

#### 5.2.4 Observation（非空虚性 witness。`observation` キーワード。計 16 個）
- 状態系: `obsCommitted`, `obsCancelled`, `obsExpired`, `obsReplayed`（`lastResult == Replayed`）, `obsRaceWindow`（`∃k. Held ∧ now ≥ expiresAt`）, `obsBalanceZero`（`∃a. balances(a)==0 ∧ ∃ hold from a`。hold の status は問わない）。
- 手数料上限系:
  - `obsFeeCap`（`∃ hold.fee == FEE_CAP`）。amount 134–166 でも成立するので、上限が効いたことの証拠にはならない。
  - `obsFeeCapBinds`: `∃ hold. amount*FEE_BPS > FEE_CAP*FEE_DENOM`。ceil 手数料が上限を超える、すなわち amount ≥ 167。
- Reason ごと: `obsKeyConflict`, `obsInvalidAmount`, `obsUnknownAccount`, `obsSameAccount`, `obsInsufficientFunds`, `obsUnknownKey`, `obsHoldNotActive`, `obsNotYetExpired`（`lastResult == Rejected(X)`）。

注意: `--observation=X` は **最初に観測した時点で run を停止** し、未観測なら exit 1 で終わる。よって trace 生成とは別コマンドで 1 つずつ検査する（`lib/scripts/quint-observe.sh`）。このスクリプトは、モデルで宣言されているのに Makefile の `OBSERVATIONS` に無い observation があっても失敗する。

#### 5.2.5 シナリオテスト（`ledger_test.qnt`, `import ledger.* from "./ledger"`）
`run` テスト名は次のとおり固定する。
- `feeTableTest`: §4.2 表の境界値 1, 33, 34, 66, 67, 100, 101, 133, 134, MAX_AMOUNT。
- `reserveRetryReplayedTest`, `keyConflictTest`
- `commitThenExpireTest`: 期限後 Commit 成功 → Expire は HoldNotActive。
- `expireThenCommitTest`: 期限後 Expire 成功 → Commit は HoldNotActive。
- `expireBeforeDeadlineTest`
- `exactBalanceTest`: alice 195 の送金で残高 0（手数料は上限の 5）、196 は InsufficientFunds。
- `cancelRefundsFeeTest`

`exactBalanceTest` 以外のテストは、リテラル残高ではなく `init0(a) ± delta` で書く。

### 5.3 Go 側の契約

#### 5.3.1 実装 API（`examples/ledger/go/ledger`）
```go
type Outcome string // "ok" | "replayed" | "rejected"
type Reason string  // "" | §4.4 の PascalCase
type Status string  // "Held" | "Committed" | "Cancelled" | "Expired"
type Hold struct { Key, Src, Dst string; Amount, Fee, ExpiresAt int64; Status Status }
type Result struct { Outcome Outcome; Reason Reason; Hold *Hold }
type Snapshot struct { Now, FeePool int64; Balances map[string]int64; Holds map[string]Hold }
type Clock interface { Now() int64 }          // 契約: 非負・減らない・[0, MaxTime] に収まる
const MaxTime int64 = math.MaxInt64 - HoldTTL // Go で扱う時刻の上限（now+HOLD_TTL があふれない）
const MaxTotalSupply int64 = 1_000_000_000_000_000 // 総量（§4.3）の上限 1e15
var ErrTimeRange error                         // 時刻が [0, MaxTime] の外
func NewManualClock(t int64) (*ManualClock, error) // テスト用。t が範囲外なら ErrTimeRange
func (c *ManualClock) Advance(n int64)         // n < 0 または範囲を超えると panic
func NewChecked(initial map[string]int64, clk Clock) (*Service, error)
func New(initial map[string]int64, clk Clock) *Service // NewChecked と同じ。契約に反する入力で panic
func Restore(s Snapshot, clk Clock) (*Service, error) // テスト用: 任意の pre-state を注入
func (s *Service) Reserve(key, src, dst string, amount int64) Result
func (s *Service) Commit(key string) Result
func (s *Service) Cancel(key string) Result
func (s *Service) Expire(key string) Result
func (s *Service) SweepExpired() []Result     // now ≥ expiresAt の Held 全件に Expire
func (s *Service) Snapshot() Snapshot
```
定数は `ledger/constants.go`（`FeeBps=300, FeeDenom=10000, FeeCap=5, MaxAmount=1_000_000, HoldTTL=3`）。

**数値の範囲**: Go は `int64` を使うので、扱う状態の範囲を次のように限る。
- 総量（§4.3）は `MaxTotalSupply` 以下とする。全操作が総量を保存するので、この範囲ではどの残高・hold・feePool の計算もあふれない。`NewChecked` と `Restore` は、総量の上限と負の値を検査し、反する入力をエラーにする。`cmd/ledgerd` も同じ上限を使う。
- 時刻は `[0, MaxTime]` とする。範囲外の時刻は、`NewChecked`・`Restore`・`NewManualClock` が `ErrTimeRange` として拒否する。`ManualClock.Advance` は範囲を超えると panic する。
- 契約に反する `Clock` を渡されたときだけ、`Reserve` は状態を変えずに panic する。これはドメインの結果ではなくプログラムの誤りなので、`Outcome` は §4.4 どおり ok・replayed・rejected の 3 種類のままである。

#### 5.3.2 正準状態（`examples/ledger/go/spec`、オラクル入力と conformance 比較の両方に使う 1 つの型）
```go
type State struct {
  Now      int64         `json:"now"`
  FeePool  int64         `json:"feePool"`
  Balances []BalanceRow  `json:"balances"` // account 昇順
  Holds    []HoldRow     `json:"holds"`    // key 昇順
}
type Resp struct { Outcome string `json:"outcome"`; Reason *string `json:"reason"` }
type Op   struct { Type string `json:"type"`; Key, Src, Dst string `json:",omitempty"`; Amount *int64 `json:"amount,omitempty"` }
type Case struct { ID string `json:"id"`; Pre State `json:"pre"`; Op Op `json:"op"`; Resp Resp `json:"resp"`; Post State `json:"post"` }
func FromSnapshot(ledger.Snapshot) State
func FromITF(itf.State) (State, Resp, error)   // balances/holds/feePool/now/lastResult のみ。ghost* は無視
```
（JSON タグは §5.1.1 と一字一句一致させる。`Op` の `key`/`src`/`dst`/`amount` は小文字キー）

#### 5.3.3 ITF アクション → 実装呼び出し（conformance と (C) の op 変換）
| `mbt::actionTaken` | picks | 実装呼び出し | オラクル op |
|---|---|---|---|
| `init` | — | `ledger.NewManualClock(now(state0))` と `ledger.NewChecked(balances(state0), clock)`。不正な初期状態はエラー（`replay.Mismatch`）として返す | （なし） |
| `reserve` | key,src,dst,amount | `Reserve(key,src,dst,amount)` | Reserve |
| `retryReserve` | key | pre-state の `holds[key]` から src,dst,amount を引いて `Reserve` | Reserve |
| `commit`/`cancel`/`expire` | key | `Commit`/`Cancel`/`Expire` | 同名 |
| `tick` | — | `clock.Advance(1)`（結果は ok 固定） | Tick |

各ステップで比較: 実装 `Result.(Outcome,Reason)` と `lastResult`（`Ok→ok`, `Replayed→replayed`, `Rejected(R)→rejected,R`）、`spec.FromSnapshot(svc.Snapshot())` と `FromITF(post)`。

#### 5.3.4 HTTP（`httpapi`、オラクル対象外の薄層）
`POST /v1/transfers {key,src,dst,amount}` → 201(ok)/200(replayed)、`POST /v1/transfers/{key}/commit|cancel`、`GET /v1/transfers/{key}`、`GET /v1/accounts/{id}`。拒否: UnknownAccount/UnknownKey→404、InvalidAmount/SameAccount/InsufficientFunds→422、KeyConflict/HoldNotActive/NotYetExpired→409、要求の形式の誤り→400（Reason なし。§5.3.6）。内部の panic は 500 と固定の本文 `InternalErrorBody` にする（ドメインの結果ではない）。それ以外の本文は常に `{"outcome","reason","hold"}`。Expire は HTTP に出さず、`cmd/ledgerd` の sweeper goroutine が `SweepExpired` を呼ぶ（本番 `Clock` は Unix 秒）。

#### 5.3.5 環境変数（テストはここから生成物を取得）
| 変数 | 既定 | 意味 |
|---|---|---|
| `LEDGER_ORACLE` | `<repo>/examples/ledger/lean/.lake/build/bin/ledger-oracle` | オラクル実行ファイル |
| `LEDGER_TRACES_DIR` | `<repo>/build/traces/ledger` | `*.itf.json` |
| `GUARDRAIL_SEED` | 42（Makefile が設定する。`make nightly` は乱数で決める。コマンドラインか環境変数で上書きできる。Makefile を通さずに `go test` を直接実行したときは時刻由来） | PBT シード（ログに必ず表示） |
| `QUINT` | `<repo>/node_modules/.bin/quint`（node が必要） | `TestConstants/quint` が `quint parse` に使う Quint の実行ファイル |
| `GUARDRAIL_PBT_N` | 5000 | 1 ステップ PBT のケース数 |
| `GUARDRAIL_STRICT` | 未設定 | `1`/`true` のとき生成物欠如は `t.Fatal`（CI と Makefile は常に 1）。`""`/`0`/`false` なら `t.Skip`、それ以外の値は strict 扱い |
| `GUARDRAIL_REPO_ROOT` | 探索 | リポジトリルート（既定は作業ディレクトリから `go.work`/`.git` を遡って探す。Makefile が設定し、ミューテーションのコピーでも正しく解決する） |

**skip は pass ではない**: CI と `make verify` は `GUARDRAIL_STRICT=1` を設定する。

#### 5.3.6 ハーネス・実行環境の契約（検査の空振りを防ぐもの。§11.2）

| 項目 | 契約 |
|---|---|
| `Result.Hold` | オラクルもモデルも見ないので、`internal/harness.Apply`（PBT・walk・(B)・golden で共通）が検査する。`rejected` ⇒ `nil`。`ok`/`replayed` ⇒ 操作後にそのキーに格納されている hold と全フィールド（`Key` を含む）が一致する。HTTP も返す hold が格納値と一致することを検査する |
| ITF のドリフト検出 | `spec.FromITF` は状態変数を許可リストで扱う（`balances, holds, feePool, now, lastResult` と `ghost*`・`mbt::*`）。未知の変数はエラーにし、hold レコードのフィールドがちょうど 6 個（`src,dst,amount,fee,expiresAt,status`）でなければエラーにする。引数のない variant（`Held`・`Ok` など）は値が unit（`itf.IsUnit`）であることを要求する。モデル側の変更を黙って無視しない |
| トレースの前提 | (B)(C) とも `replay.Require{Status:"ok", InitAction:"init"}` を満たさないトレースを拒否する |
| トレースのカバレッジ | (B)(C) とも **≥1000 遷移** と **33 ラベル** を要求する。ラベルは §4.4 の全 op:outcome[reason] 組、Quint の全アクション、競合の両順序（`race:Commit:ok`, `race:Expire:ok`, `race:Expire-after-Commit`, `race:Commit-after-Expire`）、`shape:feeCap` / `shape:feeCapBinds` / `shape:exactBalance`。薄いトレースで conformance が空虚に通ることを防ぐ |
| 競合のラベル | `harness.Race` がトレースまたは walk ごとに数える。数えるのは、同じトレース（walk）の中で同じキーの勝者が期限に達した後に決まっている場合だけで、そのうえで (キー, 勝者) ごとに最初の `HoldNotActive` だけを敗者のラベルにする。期限前に Commit した hold への Expire は競合に数えない。(B)(C) と PBT の walk は同じ基準で数える（(B) は `replay.Options.NewLabel` でトレースごとにラベル付けの状態を作り直す） |
| 照合の件数 | オラクルへの一括照合（`harness.CheckCases(t, cl, cases, want, seed, maxReport)`）は、呼び出し側が独立に数えた件数 `want`・オラクルに送った件数・結果の件数の一致を要求し、0 件は拒否する。(C) では、トレースの状態数から計算した遷移数・カバレッジが数えた遷移数・送った件数・結果の件数の 4 つが一致することを要求する |
| PBT の生成器 | 15% を本番規模の `now`（≈1.7e9）にし、上限が効く払える金額（≥167）を生成する。`TestGeneratorCoverage` は、すべての outcome と reason、境界形状、walk での `Expire:ok` と競合の両順序がそれぞれ 5 回以上出ること、本番規模の `now` の比率が 15% ± 5σ（5000 件中 624〜876 件）に収まることを確認する |
| 本番 `Clock` | `ledger.NewUnixClock()`。起動時の Unix 秒を基点にして、Go の単調時計で秒単位に進める（壁時計の巻き戻りで戻らない）。`HOLD_TTL = 3` は 3 秒。単位は `TestUnixClockUnits` で検査する |
| `cmd/ledgerd` | `run(ctx, config)` が HTTP と sweeper goroutine を起動し、graceful shutdown（処理中リクエストを最大 10 秒待つ）を行う。Shutdown が 10 秒を超えたら `Close` で残る接続を強制的に閉じ、エラーで終わる。`Serve` が異常終了したときも `Close` する。サーバのタイムアウトは `ReadTimeout` 10 秒・`ReadHeaderTimeout` 5 秒・`IdleTimeout` 60 秒。`-sweep` は > 0、初期残高の総量は ≤ `ledger.MaxTotalSupply`。`TestRunStartsSweeper` が実 HTTP + `ManualClock` で sweeper の起動を確認する |
| HTTP（§5.3.4 の補足） | 本文の上限は 64KiB（`http.MaxBytesReader`）で、超えたら 400。フィールド名は大文字小文字を区別して `key`・`src`・`dst`・`amount` と完全に一致させる。400（reason null）にするもの: 本文の上限超過、不正な JSON、上記以外のフィールド名、重複したキー、型の違い、末尾のデータ、フィールドの欠落、キーが `[A-Za-z0-9_-]{1,64}` でない、口座 ID が `[a-z0-9_-]{1,32}` でない、`amount` が JSON 整数リテラル `-?(0\|[1-9][0-9]*)` でない（`1.0`・`1e1` も 400）、パスが正規形でない（`//`, `/./`, 末尾 `/`）。int64 範囲外の整数は 422 InvalidAmount（キーが既存なら §4.4 どおり 409 KeyConflict）。未知キーの GET は 404 UnknownKey。内部の panic は 500 と固定の本文 `InternalErrorBody` |
| 失敗ケースの出力 | `build/oracle/failures-<pkg>.jsonl`（`<pkg>` = pbt / conformance / contract。`go test` はパッケージを並列プロセスで走らせるのでファイルを分ける）。各行は `{"test","seed","case","failures","error"}` |
| オラクルクライアントの厳格化 | §5.1.3 に加えて、次をエラーにする: 出力 `id` が入力と（JSON として）異なる、`ok` が無い行、`ok:true` で failures あり、`ok:false` で failures も error も無い、exit 0/1 なのに error 行がある、exit 0 なのに失敗ケースがある、exit 1 なのに失敗ケースが無い。context が終了したらオラクルを kill して `ctx.Err()` を wrap する |

### 5.4 ライブラリ API

#### 5.4.1 Lean（`lib/lean`, namespace `Guardrail`。全体が [H:gate]）
```lean
-- Guardrail/Check.lean
abbrev Checks := List (String × Bool)
def failures (cs : Checks) : List String := (cs.filter (fun c => !c.2)).map (·.1)
theorem failures_eq_nil_iff (cs : Checks) : failures cs = [] ↔ ∀ c ∈ cs, c.2 = true

-- Guardrail/Oracle.lean   （import Lean.Data.Json のみ）
structure Oracle (α : Type) where
  check     : α → List String        -- 失敗したチェック名
  constants : Lean.Json := .null     -- --constants で出力
def Oracle.main [Lean.FromJson α] (o : Oracle α) (args : List String) : IO UInt32
  -- §5.1.2/§5.1.3 の I/O・終了コードを実装。`id` は各行の JSON object から汎用に抽出

-- Guardrail/List.lean
inductive Forall2 (R : α → β → Prop) : List α → List β → Prop
def sortedStrict [LT α] [DecidableRel (· < · : α → α → Prop)] : List α → Bool
-- 和の補題（点ごと関係の下での和、Nodup 下の単一キー更新の和）
```

**監査は「ビルドの外」で行う。** `lean_exe guardrail-audit`（`GuardrailAudit.lean` + `Guardrail/Audit.lean`）が **ビルド済みの `.olean` を `importModules` で読み込み、データとして検査する**。ビルド中に実行する監査コマンドは、エージェントが書いたマクロで再定義できるため使わない（§11 A1）。読み込みでは環境拡張の初期化子もインタプリタも走らないので、エージェントのコードは監査の動作を変えられない。変えられるのは、監査が見るデータだけである。

```
guardrail-audit --pkg DIR... --import MOD... [--spec PAT...] [--toolchain-allow MOD...]
                [--stmts MOD:NS] [--obligations MOD:NS] [--bind NAME=CONST...]
                [--oracle-main CONST] [--oracle-entry MOD] [--oracle-module MOD]
                [--oracle-decoder MOD] [--oracle-instance CONST]
                [--isolate MOD=MOD,MOD...]
  exit 0 = ok, 1 = 監査失敗, 2 = 使用法・読み込みエラー
```

検査項目（app 固有の値は Makefile の `LEAN_AUDIT_ARGS` が与える）:
1. **由来**: 各モジュールを、名前ではなく `.olean` の **場所** で toolchain / workspace に分類する。toolchain と同名の workspace モジュールはエラーにする（`Lake.*` などの名前偽装を防ぐ）。
2. **import**:
   - workspace モジュールが import してよい toolchain モジュールは、`--toolchain-allow`（`Init`, `Lean.Data.Json`）の閉包内だけ。
   - `--spec`（`Ledger.Spec.*`, `Guardrail.*`）のモジュールは、spec と toolchain だけを推移的に import できる。人間所有の仕様からは、エージェントのコード・マクロ・記法が見えない。
   - この制約がある理由: `Statements.lean` がエージェントのモジュール（`Check.lean` など）を import すると、主張の意味がエージェントのコードに依存する。チェッカーに関する主張が `checks`/`oracle` をパラメタに取るのもこのためである（§6.1）。
3. **宣言**（private・補助宣言を含む全 workspace 宣言）: 次のどれも無いこと。
   - `axiom`
   - `unsafe`
   - `opaque`（`partial def` のコンパイル結果を含む）
   - `implemented_by`（Lean 自身の `T.ctorIdx._impl` だけは除外）
   - `extern`、`export`、`init`
4. **公理**: 全 workspace 宣言の推移的依存が `propext`, `Classical.choice`, `Quot.sound` にしか届かないこと。
5. **主張と証明義務**:
   - `Ledger.Stmt.*` の各宣言は `Ledger.Spec.Statements` で宣言された `def … : Prop` であること。パラメタは `--bind` 名（`checks`, `oracle`, `dec`, `enc`）だけを許す。
   - 各主張 `X` に対して、`Ledger.Obligations` に `Ledger.Obligation.X_holds` があり、その型が **厳密に** `Ledger.Stmt.X` に束縛先（`Ledger.checks` / `Ledger.oracle` / `Ledger.Json.instFromJsonCase` / `Ledger.Json.caseToJson` のうち必要な分）を適用したものであること。
   - `Ledger.Obligation` 配下にはそれ以外の宣言が無いこと。
6. **オラクル入口**（`--oracle-main Ledger.oracle`, `--oracle-entry Main`, `--oracle-module Ledger.Oracle`）:
   - exe の `main : List String → IO UInt32` が単一のラムダで、本体が `Guardrail.Oracle.main` にちょうど 4 個の引数を適用したものであること。3 番目の引数はオラクルの定数 `Ledger.oracle`、4 番目の引数はラムダの束縛変数である（CLI の引数を変えずに渡す。`[]` などに差し替えられない）。1 番目の引数 `α` は、オラクルの型 `Guardrail.Oracle α` の `α` と一致すること。
   - `main` がモジュール `Main` で、`Ledger.oracle` がモジュール `Ledger.Oracle` で宣言されていること（どちらも [H:spec]）。同じ形の `main` やオラクルを、エージェントのモジュールに移して差し替えることはできない。
   - そこで使われる `FromJson Case` インスタンスが `Ledger.Json` で宣言された `Ledger.Json.instFromJsonCase` そのものであること（`--oracle-decoder`, `--oracle-instance`）。`DecodeRoundTrip` が証明されているのはこのインスタンスである。
   - `--isolate Ledger.Json=Ledger.Spec.Types,Guardrail.List`: デコーダが依存してよい workspace モジュールを制限する。チェッカー・実行器・証明のコードはデコーダから届かない。
7. **カーネル再検査**: 全 workspace 宣言を、toolchain モジュールだけからなる環境の上でカーネルに再生させる（`leanchecker` 相当。§8.3）。`leanchecker` は 4.36 では複数モジュールの入力でクラッシュするので使わない（§10.10）。

app 側は `Spec`・`Statements`・`checks`・証明だけを書く。`Main.lean` は `def main args := Guardrail.Oracle.main Ledger.oracle args` の 1 行である（[H:spec]）。

#### 5.4.2 Go（`lib/go`, module `example.com/guardrail`, stdlib のみ）
```go
// itf
type Trace struct { Meta map[string]any; Vars []string; States []State }
type State struct { Index int; Vars map[string]Value }
type Value interface{}  // *big.Int | string | bool | List | Set | Tuple | Map | Record
type Map []MapEntry; type MapEntry struct{ Key, Val Value }
func ParseFile(path string) (*Trace, error)
func (s State) ActionTaken() string
func (s State) NondetPicks() map[string]Value        // Some のみ、値はアンラップ済み
func AsVariant(v Value) (tag string, val Value, ok bool) // {"tag","value"} レコードを解釈
func Int64(v Value) (int64, error); func Str(v Value) (string, error)
func StrMap(v Value) (map[string]Value, error); func AsRecord(v Value) (Record, error)
func IsUnit(v Value) bool                         // 空タプル（引数のない variant の値）

// replay
type Step struct { Index int; Action string; Picks map[string]itf.Value; Pre, Post itf.State }
type Adapter[A any] interface {
  Init(s0 itf.State) error
  Apply(step Step) error
  Observe() (A, error)              // 実装の抽象状態（直前の応答を含めてよい）
  Abstract(s itf.State) (A, error)  // モデル状態の抽象化
}
type Options[A any] struct {
  Diff   func(model, impl A) string               // "" なら一致。既定は reflect.DeepEqual + %#v
  OnStep func(s Step, model, impl A) error        // 例: (C) 用にオラクルケースを収集
}
func Trace[A any](tr *itf.Trace, ad Adapter[A], o Options[A]) error    // *Mismatch{File,Index,Action,Picks,Diff}
func Dir[A any](t *testing.T, dir string, newAd func() Adapter[A], o Options[A]) // ファイルごとに t.Run

// oracle
type Client struct { Path string; Args []string; BatchSize int /*既定 2000*/ }
type Result struct { ID *string `json:"id"`; Line int `json:"line,omitempty"`; OK bool `json:"ok"`; Failures []string `json:"failures"`; Error string `json:"error,omitempty"` }
func (c *Client) Check(ctx context.Context, cases []any) ([]Result, error) // exit 0/1 は正常、2/3・行数不一致は error
func (c *Client) Constants(ctx context.Context) (json.RawMessage, error)

// quint
type RunOptions struct { Spec, Main, OutDir string; NTraces, MaxSamples, MaxSteps int; Seed string; Invariants []string }
func RunMBT(ctx context.Context, o RunOptions) ([]string, error)  // npx quint run --mbt --out-itf=<OutDir>/trace_{seq}.itf.json …

// pbt
func Seed(t testing.TB) uint64                    // GUARDRAIL_SEED or 時刻。t.Logf で必ず表示
func CaseID(prefix string, seed uint64, n int) string  // "pbt:seed=..:n=.."
```

**前提・カバレッジ・タイムアウトの API**（上の型に加わるフィールドを含む）:
```go
// replay
type Options[A any] struct { /* Diff, OnStep に加えて */
  Require  Require                          // トレース単位の前提（再生前に検査）
  Coverage *Coverage                        // 不一致なく再生できた遷移を Label でラベル付けして記録
  Label    func(s Step, model A) []string
  NewLabel func() func(s Step, model A) []string // トレースごとに新しい Label を作る（Label と同時には指定できない）
}
type Require struct { Status, InitAction string }   // 例: {"ok", "init"}
func (r Require) Check(tr *itf.Trace) error
func Transitions(tr *itf.Trace) iter.Seq[Step]      // (pre, post) の組を列挙（(C) 用）
type Coverage struct{ /* ... */ }
func NewCoverage() *Coverage
func (c *Coverage) Record(labels ...string); Transitions() int; Count(string) int; Missing(want ...string) []string
func (c *Coverage) Check(minTransitions int, want ...string) error
func (c *Coverage) Require(t testing.TB, minTransitions int, want ...string)

// oracle
type Client struct { /* Path, Args, BatchSize に加えて */ Dir string; Env []string; WaitDelay time.Duration /*既定 2s*/ }
type Result struct { /* ... */ RawID json.RawMessage `json:"-"` }  // id を型を問わず照合するため

// pbt
func Context(t testing.TB, d time.Duration) context.Context  // go test -timeout より前に切れる期限
func Strict() bool        // GUARDRAIL_STRICT が 1 / true（"" / 0 / false 以外は strict 扱い）
func RequireFile(t testing.TB, path, what string, exec bool) string; RequireGlob(...)
```

#### 5.4.3 スクリプト（`lib/scripts`, bash 3.2 + git + 標準 Unix ツール（BSD/GNU）、引数で app 非依存、[H:gate]）
| スクリプト | 使い方 | 失敗条件 |
|---|---|---|
| `lean-forbidden.sh DIR...` | `.lean` を字句検査する（解析器の本体は `lean-forbidden.awk`）。`.lake/` は除外し、コメントとリテラルの中身は無視する。**`make lean` は lake build の前に実行する**（ファイルを elaborate するとコードが走りうるため） | 下の 4 種類（詳細はスクリプト冒頭のコメント）／Lean と同じに字句分類できない入力（下記）／DIR に `.lean` が無い |
| `go-guard.sh ROOT MODULE_DIR...` | Go のモジュール構成を検査する（`make go` の最初） | `lib/go`・`examples/ledger/go` 以外の `go.mod`（シンボリックリンクを含む）／ルート以外の `go.work`／`-tags race` の有無で `go list` が返すファイル集合が変わるパッケージ |
| `go-test-gate.sh MODULES MODULE_DIR REQUIRED_TESTS JSON_OUT -race=true\|-race=false [flags]` | `go test -json` を実行し、イベント列を検証する（`make go` は各モジュールで `-race=true` と `-race=false` の 2 回呼ぶ） | `.guardrail/required-go-tests` のテストが実行されていない・失敗した・skip された（サブテストを含む）／一覧にどのモジュールにも属さない行がある、またはあるモジュールの行が 1 件もない／実効 GOFLAGS（`go env GOFLAGS` の値を含む）に許可リスト（`-modcacherw`, `-trimpath`, `-mod=readonly`, `-buildvcs`, `-p=…`）以外がある／`go test` が非 0 |
| `spec-trailers.sh BASE [SPEC_PATHS_FILE]` | `BASE..HEAD` の非マージコミットを走査する。変更パスは `git diff-tree -z` で NUL 区切りで読む | 仕様パスに触れるのに `Spec-Change: initial\|tightening\|weakening\|refactor` がちょうど 1 つ無い（キーはちょうど 1 つでなければならず、空の値の重複も違反）／仕様パスと非仕様パスを同一コミットで変更している／`weakening` なのに `Spec-Approved-By:` がない |
| `quint-observe.sh SPEC SEED MAX_SAMPLES MAX_STEPS OBS...` | observation を 1 つずつ `--observation` で実行する | いずれか未観測／SPEC で宣言されているのに OBS に無い |
| `mutate.sh MUTANTS_JSON` | §7.5 参照 | 生き残ったミュータントがある／INVALID がある／`find` がちょうど 1 回出現しない（stale）／字句ガードかベースラインが Red |
| `test-lean-forbidden.sh`, `test-spec-trailers.sh`, `test-mutate.sh`, `test-go-gate.sh` | 上のスクリプト自身の回帰テスト（`make test-scripts`。ケース数はそれぞれ 35・18・38・22） | いずれかのケースが期待と異なる |

`lean-forbidden.sh` の失敗条件:
- **全ファイル**: `sorry`, `sorryAx`, `admit`, `native_decide`, `native`（`decide +native` 等）, `ofReduceBool`, `ofReduceNat`, `implemented_by`, `extern`, `axiom`（`private axiom` を含め、どこでも）, `unsafe`, `debug.skipKernelTC`, `set_option debug.*`。
- **Spec ディレクトリ**: 加えて `partial`, `opaque`。
- **メタファイル（監査ドライバ）以外の全ファイル**:
  - 構文・エラボレーション拡張とビルド時コード実行: `macro`, `macro_rules`, `syntax`, `notation`, `infix` 系, `elab` 系, `initialize`, `#eval`, `run_cmd`, `run_elab`, `run_meta`, `export`, `simproc` など。
  - 許可リスト外の属性: 許可されるのは `simp`, `reducible`, `inline`, `instance`, `ext`, `induction_eliminator` など。
  - `Lean` / `Lake` の import（`Lean.Data.Json` は例外）。
- **パッケージ**: `lakefile.lean`（毎回の `lake` 実行で任意コードが走る。宣言的な `lakefile.toml` だけを許す）。`lakefile.toml` はキーの許可リスト（`name`, `version`, `defaultTargets`, `[[require]] name/path`, `[[lean_lib]] name/roots`, `[[lean_exe]] name/root/supportInterpreter`）以外を拒否する。`moreLeanArgs`, `leanOptions`, `extern_lib`, `precompileModules` などはビルドの意味を変えうるため。

字句ガードの解析器（`lean-forbidden.awk`）は、Lean v4.36 の字句規則に合わせて、ファイルをコード・コメント・リテラルに分ける。
- 扱うもの: 入れ子のコメント、文字列のエスケープ、raw string（`r"…"`・`r#"…"#`）、文字リテラル、識別子と数値リテラル、補間文字列の穴（`s!"{…}"` の `{…}`）。
- 補間の穴: 穴の中で構文エラーが起きると、Lean のエラー回復はその後ろの文字列の中身をコードとして読む。そこで、小さな安全な文法に収まらない穴については、このエラー回復の読み直しも検査する（ビルド時のコード実行に関わる規則だけ）。安全な文法の判定に使うキーワード表が `lean-keywords.txt` で、ツールチェーンを更新したら作り直す。
- ファイル全体を走査して、CR と不正な UTF-8 を検出する。末尾で閉じていない文字列・コメントはエラーにする。Lean と同じに分類できない入力（不正なエスケープ、曖昧な形）も拒否する。
- 読み直しは、既に走査した状態に達した時点で打ち切るので、処理時間は入力の量にほぼ比例する。

### 5.5 ファイル単位の担当（並行実装）

| エージェント | 作成・所有するもの | 他者に提供する成果物 |
|---|---|---|
| (a) Lean | `lib/lean/**`, `examples/ledger/lean/**`, `examples/ledger/contract/**`（constants.json と golden を §4.1/§5.1.4 から転記） | `ledger-oracle` exe、`--constants` |
| (b) Quint | `examples/ledger/quint/**` | `ledger.qnt`（§5.2 の名前どおり） |
| (c) Go | `lib/go/**`, `examples/ledger/go/**`, ルート `go.work` | `go test` 一式 |
| (d) 統合（a–c 完了後、オーケストレータ） | `Makefile`, `lib/scripts/**`, `.github/**`, `.guardrail/**`, `AGENTS.md`, `CLAUDE.md`, `.gitignore`, `examples/ledger/mutants/mutants.json` | `make verify`, `make mutation` |

並行中、Go エージェントは Lean exe・トレースが未生成でもテストを書ける（`GUARDRAIL_STRICT` 未設定なら skip、lib 自体の単体テストは偽オラクル/手書き ITF fixture で完結させる）。

### 5.6 コマンドと生成物

| ターゲット | 実体（リポジトリルートから） |
|---|---|
| `make lean` | ① `lib/scripts/lean-forbidden.sh lib/lean examples/ledger/lean`（**elaborate より前**）。② `cd lib/lean && lake build`（ライブラリと `guardrail-audit` exe）。③ `cd examples/ledger/lean && lake build`（Spec・証明・Obligations・`ledger-oracle`）。④ `guardrail-audit $(LEAN_AUDIT_ARGS)`（§5.4.1。**これがゲート**） |
| `make lean-audit` | `lib/scripts/lean-forbidden.sh lib/lean examples/ledger/lean` のみ |
| `make quint` | `quint typecheck …/ledger.qnt` ; `quint test …/ledger_test.qnt` ; `quint run …/ledger.qnt --max-samples=10000 --max-steps=30 --seed=$(QUINT_SEED)`（全出力は `build/quint/run.log`） ; `quint-observe.sh …`（16 個） |
| `make traces` | `quint run …/ledger.qnt --mbt --out-itf=build/traces/ledger/trace_{seq}.itf.json --n-traces=$(N_TRACES) --max-samples=$(N_TRACES) --max-steps=$(MAX_STEPS) --seed=$(QUINT_SEED)`（既定はトレース 100 本・30 ステップ）。古いトレースは先に消し、本数を確認する |
| `make go` | ① 最初に `go-guard.sh`（モジュール構成の検査）を実行する。次に `go-lib`（`lib/go`）と `go-app`（`examples/ledger/go`）のそれぞれで、② `go-test-gate.sh` で `go test -json -race=true -count=1 ./...` と `-race=false` の 2 回（`.guardrail/required-go-tests` の必須テスト 44 件の実行と成功を検証）、③ `go vet ./...`。`go-app` はトレースが無いか `ledger.qnt` より古ければ生成し、オラクルが無ければ `make lean` を走らせる。`GUARDRAIL_STRICT=1`・`GUARDRAIL_SEED`・`LEDGER_*`・`QUINT` は Makefile が設定する |
| `make test-scripts` | `lib/scripts/test-lean-forbidden.sh`・`test-spec-trailers.sh`・`test-mutate.sh`・`test-go-gate.sh`（ゲートのスクリプト自身の回帰テスト。ビルドなし） |
| `make verify` | `test-scripts lean lean-audit quint traces go` を順に実行する（どれか失敗で非 0） |
| `make spec-trailers BASE=origin/main` | `lib/scripts/spec-trailers.sh $(BASE) .guardrail/spec-paths` |
| `make mutation` | `lib/scripts/mutate.sh examples/ledger/mutants/mutants.json`。`MUTATE_ONLY=id,...` で一部だけ実行できる |
| `make nightly` | 乱数で決めた `QUINT_SEED` / `GUARDRAIL_SEED` で `traces go` を実行する（シードは表示され、`make traces go QUINT_SEED=<q> GUARDRAIL_SEED=<g>` で再現できる） |
| `make verify-apalache`（任意・非ゲート） | `cd build && quint verify ../examples/ledger/quint/ledger.qnt --max-steps=6`。`_apalache-out/` を cwd に作るので build/ で実行する |

**quint CLI の落とし穴**:
- `--seed` を指定すると `--max-samples` の既定は 1 になる。
- `--n-traces ≤ --max-samples` が必須。
- `--out-itf` のディレクトリが無いと exit 1 になる。
- `Option` は組み込みでない（自前の sum 型を使う）。
- `Map.has` は無い（`m.keys().contains(k)` を使う）。

---

## 6. 定理・不変条件・テスト一覧

### 6.1 Lean（51 個）

配置:
- 主張は `Ledger/Spec/Statements.lean` に `def Name : Prop` として置く（人間所有）。同じファイルには、主張ではない補助定義が 9 個ある（ゴールデンの具体値 `Golden.*` 4 個と、失敗名の主張が使う `Diag.*` 5 個。`def` は計 60 個）。
- 証明は `Ledger/Proofs/` に置く。
- `Ledger/Obligations.lean` で `theorem Name_holds : Ledger.Stmt.Name [Ledger.checks] [Ledger.oracle] := Ledger.Proofs.Name` と型照合する。

照合の正しさは `guardrail-audit` が確認する（§5.4.1 の 5）。確認する内容は次の 3 点。
- 主張の宣言元
- 型の厳密一致
- 全主張に証明義務があること

名前空間の固定: 主張 `Ledger.Stmt.*`、証明 `Ledger.Proofs.*`、照合 `Ledger.Obligation.*`。

型の固定:
- `Ledger.State`, `Ledger.Op`, `Ledger.Resp`, `Ledger.Reason`, `Ledger.Status`, `Ledger.Hold`, `Ledger.Case`
- `Ledger.fee : Int → Int`, `Ledger.WF : State → Prop`, `Ledger.total : State → Int`
- `Ledger.Spec : State → Op → Resp → State → Prop`, `Ledger.checks : Case → Guardrail.Checks`, `Ledger.oracle : Guardrail.Oracle Case`

金額・残高は **Int** とする（Nat の飽和で過振込が隠れないように）。

**チェッカー・オラクルに関する主張は `checks` / `oracle` をパラメタに取る。** `Statements.lean` がエージェントのコード（`Check.lean`）を import しないためである（§5.4.1 の 2）。実体は Obligations で `Ledger.checks` / `Ledger.oracle` に束縛し、`--bind` でその定数そのものであることを検査する。

| 名前 | 主張（散文） |
|---|---|
| **手数料** | |
| `FeePositive` | `1 ≤ a ≤ MAX_AMOUNT → 1 ≤ fee a` |
| `FeeBoundedByCap` | `fee a ≤ FEE_CAP` |
| `FeeMonotone` | `a ≤ b → fee a ≤ fee b`（a ≥ 1） |
| `FeeSubadditive` | `a,b ≥ 1 → fee (a+b) ≤ fee a + fee b` |
| `FeeSplitNoEvasion` | 正の金額の非空リスト `ps` について `fee (Σ ps) ≤ Σ (fee p)`（分割送金で手数料を逃れられない） |
| `FeeIsCeilBelowCap` | `fee a < FEE_CAP → a*BPS ≤ fee a * DENOM ∧ (fee a − 1)*DENOM < a*BPS` |
| `FeeTable` | §4.2 の境界値表（1,33,34,66,67,100,101,133,134,MAX_AMOUNT） |
| **ステップ** | |
| `SpecDeterministic` | `Spec pre op r₁ p₁ → Spec pre op r₂ p₂ → r₁ = r₂ ∧ p₁ = p₂` |
| `SpecTotal` | `WF pre → ∃ r p, Spec pre op r p`（Spec が充足不能でない。`Proofs` の参照関数 `exec` で証明） |
| `WFPreserved` | `WF pre → Spec pre op r post → WF post` |
| `Conservation` | `WF pre → Spec pre op r post → total post = total pre` |
| `NoOverdraft` | `WF pre → Spec … → ∀ 行 ∈ post.balances, 0 ≤ balance`（WFPreserved の系だが独立に明示） |
| `NonOkUnchanged` | `Spec pre op r post → r ≠ ok → post = pre` |
| `Reject_<Reason>_Exact`（8 個） | 各 Reason が返るのは §4.4 の判定順でその行が最初に当たるときに限る（iff） |
| `Replayed_Exact` | `replayed` ⇔ 同パラメタの既存キーへの Reserve（status 不問）∨ Committed への Commit ∨ Cancelled への Cancel。状態不変 |
| `ReserveOkEffect` | Reserve が ok ⇒ src が `amount+fee amount` 減、他口座不変、新 hold は Held・`expiresAt = now+HOLD_TTL`、既存 hold 不変 |
| `CommitOkEffect` | Commit が ok ⇒ pre で Held の hold `h` について dst に `h.amount`、feePool に `h.fee`、status := Committed。それ以外（他口座・他 hold・now）は不変 |
| `CancelOkEffect` | Cancel が ok ⇒ **src** に `h.amount + h.fee` を返金、status := Cancelled、feePool・now・他は不変 |
| `ExpireOkEffect` | Expire が ok ⇒ src に `h.amount + h.fee` を返金、status := Expired、他は不変 |
| `TickEffect` | `Spec pre tick r post ↔ r = ok ∧ post = {pre with now := now+1}` |
| `CommitAllowedAfterDeadline` | WF・Held・`expiresAt ≤ now` なら Commit は ok になりうる（§4.4 競合意味論。§10.3） |
| `TerminalAbsorbing` | pre で終端状態の hold は post でも同一（どの op でも） |
| `SettleOnlyFromHeld` | hold の status が変わるなら pre で Held、op はその key の Commit/Cancel/Expire、resp = ok、新 status は op に対応 |
| `HoldsNeverDeleted` | pre にある hold は post にもある（§4.3） |
| `ReserveIdempotent` / `CommitIdempotent` / `CancelIdempotent` | ok 後に同じ op を再適用すると replayed かつ状態不変（iff 形） |
| `ExpireRespectsDeadline` | Expire が ok ⇒ pre で `expiresAt ≤ now` |
| **チェッカー・オラクル**（`checks` / `oracle` をパラメタに取る） | |
| `ChecksSoundComplete` | `failures (checks c) = [] ↔ WF c.pre ∧ Spec c.pre c.op c.resp c.post`（m3tech の `checkSpec_iff`） |
| `OracleUsesChecks` | `oracle.check c = failures (checks c)`（オラクルが失敗名を握りつぶさない） |
| `DecodeRoundTrip` | `dec.fromJson? (enc c) = .ok c`。オラクルが使うデコーダは参照エンコーダの左逆で、どのフィールドも書き換え・欠落・正規化しない（`dec`/`enc` をパラメタに取る） |
| `CheckNamesKnown` | 報告される名前は §5.1.2 の 7 個だけ |
| `CheckPreWF` | `"pre.wf" ∈ failures ↔ ¬ WF c.pre` |
| `CheckRespOutcome` | `"resp.outcome" ∈ failures ↔ c.resp ≠ outcome c.pre c.op` |
| `CheckPostUnchanged` | `"post.unchanged" ∈ failures ↔ outcome ≠ ok ∧ c.post ≠ c.pre` |
| `CheckPostBalances` | `"post.balances" ∈ failures ↔ outcome = ok ∧ 残高が Diag.balanceDelta の増減と一致しない`（`Diag.balanceDelta` は ok な操作による各口座の増減） |
| `CheckPostHolds` | `"post.holds" ∈ failures ↔ outcome = ok ∧ ¬ Diag.HoldsAfter c.pre c.op c.post`（`Diag.HoldsAfter` は ok な操作の後の hold。Reserve は新しい Held の hold を挿入し、Commit・Cancel・Expire は該当キーの hold を決着後の写しに置き換え、Tick は変えない） |
| `CheckPostFeePool` | `"post.feePool" ∈ failures ↔ outcome = ok ∧ feePool が誤り` |
| `CheckPostNow` | `"post.now" ∈ failures ↔ outcome = ok ∧ now が誤り` |
| **非空虚性 witness** | |
| `WitnessOutcomes` | Reserve/Commit/Cancel/Expire/Tick それぞれ ok になる WF な具体例、および replayed の例が存在 |
| `WitnessEachReason` | `∀ r : Reason, ∃ pre op post, WF pre ∧ Spec pre op (rejected r) post` |
| `WitnessFeeCapAndBelow` | cap に達する金額と達しない金額の両方が存在 |
| `CheckerRejectsFloorFee` / `CheckerRejectsDoubleRelease` | §5.1.4 g3/g5 に相当する具体ケースで `failures (checks c) ≠ []`（オラクル自体が空虚でない） |

**効果を固定する主張がある理由**: 保存則・WF 保存・決定性だけでは、「Cancel の返金先が dst」のような **一貫した Spec の誤り**（Spec・チェッカー・証明を揃えて書き換えたもの）が全部通る。そこで操作ごとの効果を宣言的に固定する（`*OkEffect`, `TickEffect`, `Replayed_Exact`）。オラクルの診断名の意味も固定する（`Check*` 8 個。失敗名 7 つすべてについて、その名前が報告されることと失敗条件との同値性を証明する）。
- この制約がある理由: Lean・Quint・Go の 3 者に共通する仕様の誤りは、三者照合では検出できない（ミュータント LA11、ゴールデン g10）。

証明戦術:
- 手数料系は `unfold fee …; omega` で通る。
- 具体例はカーネルの `decide` で示す。
- 保存則は、リスト帰納 + 自前 `Forall2` + Nodup の和補題で示す。
- `native_decide` は禁止（補助公理 `x._native.native_decide.ax_1_1` が出るので監査で検出される）。
- 監査ドライバ以外の全ファイルでマクロ・記法を定義できない（§5.4.3）ので、タクティク列は書き下す。

### 6.2 Quint
次の 3 種類を検査する。
- §5.2.3 の不変条件 11 個
- §5.2.4 の observation 16 個
- §5.2.5 の run テスト 8 個

不変条件の自己検査（どの不変条件がどの誤りを捕まえるか）は `examples/ledger/quint/README.md` にある。

### 6.3 Go テスト
| テスト | 内容 |
|---|---|
| `pbt.TestStepAgainstOracle` | (A) WF な pre（2–4 口座、0–4 hold、混在 status、now∈[0,10]（15% は本番規模の 1.7e9 を足す）、expiresAt∈[now−3,now+3]）と op（Reserve 40%: 既存キー 25%（半分は同一パラメタ）、未登録口座 10%、金額は境界集合 {−1,0,1,33,34,66,67,100,101,133,134,MAX,MAX+1} と `amount+fee = 残高±1` を狙う生成を含む／Commit・Cancel・Expire 各 15%（既存キー 80%）／Tick 15%）を `GUARDRAIL_PBT_N` 件生成→`Restore`→適用→ケース化→オラクル一括照合。失敗時はシード・ケース JSON を `build/oracle/failures-pbt.jsonl` に出力 |
| `pbt.TestWalksAgainstOracle` | 固定初期状態から 200 本 × 30 ステップのランダム列。全ステップをオラクルへ |
| `pbt.TestGeneratorCoverage` | 生成した pre-state が WF であること、全 outcome/reason・境界形状・walk の `Expire:ok` と競合の両順序（各 5 回以上）が出ること、本番規模の `now` の比率が 15% ± 5σ に収まることを確認する（オラクル不要） |
| `pbt.TestProductionShareBounds` / `TestWFRejects` | 上の比率の窓（5000 件で 624〜876 件）の計算と、生成器側の WF 判定が不正な状態（負の `now` を含む）を拒否することの自己テスト |
| `conformance.TestReplayQuintTraces` | (B) `LEDGER_TRACES_DIR` の全トレースを `replay.Dir` で再生、各ステップで結果と正準状態を比較 |
| `conformance.TestQuintTransitionsAgainstLean` | (C) 同トレースの各遷移 (pre, op, lastResult, post) をオラクルへ |
| `conformance.*`（カバレッジ） | (B)(C) とも ≥1000 遷移と 33 ラベルを要求する（§5.3.6）。自己テストで、ドリフト（未知変数・hold の余分なフィールド・violation・init 以外の初期 action）、薄いトレース、期限前の Commit を競合に数えないこと、(C) の件数の不一致、不正な初期状態の拒否を確認する |
| `contract.TestConstants` | Go 定数 == `constants.json` == Quint モデルの `pure val` == `ledger-oracle --constants`。Quint 側（`TestConstants/quint`）は `quint parse` の AST から、各定数が整数リテラルの `pure val` であることを確かめて照合する（環境変数 `QUINT`） |
| `contract.TestGolden` | `golden.jsonl`（g1–g16）をオラクルに通し `golden.expected.jsonl` と一致（`mustInclude` の名前が failures に含まれる）／`spec.State` の JSON 化がゴールデンの pre と一致／`.guardrail/golden-required.json` の最低条件を満たす（§5.1.4） |
| `ledger.TestConcurrentConservation` | 非形式: 並行 Reserve/Commit/Cancel/Sweep 後に total 不変・各キー決済高々 1 回（`-race`） |
| `ledger.TestUnixClockUnits` | 本番 `Clock` の単位（秒）と単調性 |
| `ledger.TestConstructorsBoundTotal` / `TestReserveTimeOverflow` / `TestManualClockAdvanceRange` | 総量の上限と時刻の範囲（§5.3.1）。範囲外の入力を `NewChecked`・`Restore`・`NewManualClock` が拒否すること、契約に反する `Clock` で `Reserve` が状態を変えずに panic すること、`Advance` が範囲を超えると panic すること |
| `cmd/ledgerd.TestRunStartsSweeper` / `TestRunGracefulShutdown` | 実 HTTP で sweeper の起動と graceful shutdown を確認する |
| `cmd/ledgerd.TestRunShutdownTimeoutClosesConnections` / `TestRunServeFailureClosesConnections` / `TestRunReadTimeout` / `TestRunRejectsOversizedSupply` | Shutdown の時間切れと `Serve` の異常終了で接続を閉じること、`ReadTimeout`、初期残高の総量の上限 |
| `httpapi.TestStatusMapping` | §5.3.4 のステータス写像。reason・返す hold が格納値と一致すること。§5.3.6 の 400/422 規則も含む |
| `httpapi.TestStrictFields` / `TestBodyLimit` / `TestInternalError` | フィールド名の完全一致・重複・型・欠落・末尾データ、本文の上限 64KiB、内部の panic を 500 と `InternalErrorBody` にすること |

### 6.4 人間の Spec レビューチェックリスト（Spec-Change PR ごと）

保証に必要なのは 1〜4 である（確認範囲は §10.8）。5〜8 は、仕様パス全体を対象とする運用上の確認である。

1. `Statements.lean` の各主張と、主張が使う語彙の定義（§10.8）が §4 の散文と一致するか（Spec の本体ではなく、主張と語彙だけ読めばよい構造になっているか）。
2. 前提が強すぎて空虚になっていないか（`WF` が充足可能か ― `WitnessOutcomes` が存在するか、`False →` や矛盾する仮定がないか）。
3. 量化子の向き（∀/∃）と含意の向き。`↔` であるべき所が `→` になっていないか。
4. 金額が Int であること、`fee` 定数が `constants.json` と一致すること。
5. `Spec` が実装の制御フローの写しになっていないか（anti-echo。判定順の if 連鎖は可、残高更新は「どの口座がいくら変わるか」の宣言で書く）。
6. Quint の不変条件が §5.2.3 を弱めていないか（`==` → `<=` など）、observation が削除されていないか。
7. `Obligations.lean` が全 Statement を参照しているか（`guardrail-audit` が機械的に検査する。人間は主張の **内容** に集中してよい）。
8. Spec-Change 分類（tightening/weakening）が正しいか。weakening には `Spec-Approved-By:` があるか。

---

## 7. エージェントのワークフローとゲート

### 7.1 規則（`AGENTS.md` に記載、`CLAUDE.md` は参照のみ）
1. **仕様は本書から書く**。実装（他エージェントのコード）を読んで Spec を書かない。Spec 作成後に実装を読むのは構わない。
2. **[H] パスはエージェントが変更しない**。必要なら変更提案を「仕様パスのみを含む単独コミット + `Spec-Change:` トレーラ + 理由」として出す。`weakening` には人間の `Spec-Approved-By: <name>` が必要。
3. テストを通すために **Spec・不変条件・observation・ミュータントを弱めない／消さない**。テストを skip させない、`go test ./...` の対象から外さない、中身を空にしない（必須テストは `make go` が検証する。§7.3）。
4. Lean では次を使わない。`make lean` の字句ガード（lake build の **前**）と、ビルド後の `guardrail-audit`（ビルドの外で `.olean` をデータとして検査）の二重で検出される。
   - 全ファイル: `sorry`/`admit`/`native_decide`/`axiom`（`private axiom` を含む）/`@[implemented_by]`/`@[extern]`/`unsafe`/`debug.*`。
   - 監査ドライバ（`lib/lean/Guardrail/Audit.lean`, `lib/lean/GuardrailAudit.lean`）以外の全ファイル: 加えて `macro`・`syntax`・`notation`・`elab`・`#eval`・`run_cmd`・`initialize` などの構文拡張とビルド時実行、許可リスト外の属性、`import Lean`/`Lake`（`Lean.Data.Json` を除く）、`lakefile.lean`。
5. 完了宣言の前に `make verify` を通す。失敗を握りつぶすラッパーを書かない。
6. ゴールデン・定数を変更する場合は、3 実装すべてとの照合結果を PR に記載する。

### 7.2 フェーズ
1. **Spec フェーズ**: Lean Spec/Statements、Quint モデル、contract を作成 → `Spec-Change: initial` で単独コミット → 人間が §6.4 でレビューして凍結。
2. **実装・証明フェーズ**: Go 実装、Lean 証明・チェッカー。[H] は読み取り専用。
3. **統合フェーズ**: Makefile/CI/スクリプト/ミュータント、`make verify` と `make mutation` を Green にする。

```mermaid
sequenceDiagram
    autonumber
    actor H as 人間レビュアー
    participant SA as Spec エージェント（Lean / Quint）
    participant IA as 実装・証明エージェント（Go / Lean Proofs）
    participant MV as make verify
    participant MM as make mutation
    participant CI as CI（verify.yml）

    rect rgba(253, 226, 225, 0.15)
        Note over H,SA: Spec フェーズ
        Note over SA: Lean Spec / Statements、Quint モデル、<br/>contract を §4 から作成
        SA->>H: 仕様パスだけの単独コミット + Spec-Change: initial
        Note over H: §6.4 チェックリストで<br/>レビューして凍結
    end

    rect rgba(212, 237, 218, 0.15)
        Note over IA,MV: 実装・証明フェーズ（[H] は読み取り専用）
        Note over IA: Go 実装、Lean 証明・チェッカーを作成
        loop Green になるまで（Spec・テストを弱めず、skip させない）
            IA->>MV: 完了宣言の前に実行
            MV-->>IA: test-scripts → lean → lean-audit → quint → traces → go の結果
        end
        opt 仕様の変更が必要な場合
            IA->>H: 仕様パスのみの単独コミット + Spec-Change トレーラ + 理由
            H-->>IA: レビュー（weakening は Spec-Approved-By が必要）
        end
    end

    rect rgba(255, 243, 205, 0.15)
        Note over MV,MM: 統合フェーズ
        H->>MM: 実行（Makefile・CI・mutants.json は [H] としてレビュー済み）
        Note over MM: 字句ガードとベースライン（変異なしで各ゲートが Green）を確認
        Note over MM: 56 個がすべて指定ゲート<br/>（lean / lean-semantic / quint / go-app）<br/>で、expect に一致する失敗によって kill されることを確認
    end

    IA->>CI: PR / main への push
    par verify ジョブ
        Note over CI: make test-scripts / lean / lean-audit / quint /<br/>traces + go / spec-trailers（PR のみ）
    and mutation ジョブ
        Note over CI: make mutation（全 56 ミュータント）
    end
    CI-->>H: 結果（全てブロッキング）+ CODEOWNERS による [H]・[T] パスのレビュー<br/>（ブランチ保護が前提・CODEOWNERS のチームは placeholder）
    Note over MM,CI: nightly: ランダムシードで traces + go と quint、<br/>全ミューテーション、任意の Apalache
```

*図 7-1: エージェントのワークフロー。Spec を先に凍結し、実装・証明エージェントは [H] を読み取り専用で扱い `make verify` を Green にする。統合後は `make mutation`（56 個）と CI の verify / mutation ジョブ（並列・ブロッキング）が弱体化を検出する。*

### 7.3 CI（`.github/workflows/verify.yml`、全てブロッキング）

共通セットアップは `.github/actions/setup-toolchains` が行う（elan と `lean-toolchain` の版、`npm ci`、Go、`.lake` キャッシュ）。`.lake` キャッシュは main への push でだけ保存する。PR は復元のみで、PR 自身はキャッシュを書けない（キャッシュ汚染の防止）。

```mermaid
flowchart TB
    START(["make verify（GUARDRAIL_STRICT=1）"])

    TS["make test-scripts<br/>ゲートのスクリプトの回帰テスト（ビルドなし）"]

    subgraph LEAN["make lean"]
        L1["① lean-forbidden.sh lib/lean examples/ledger/lean<br/>字句ガード（elaborate より前）"]
        L2["② lake build: lib/lean<br/>guardrail ライブラリ + guardrail-audit exe"]
        L3["③ lake build: examples/ledger/lean<br/>Spec・証明・Obligations・ledger-oracle"]
        L4["④ guardrail-audit（LEAN_AUDIT_ARGS）<br/>由来・import・宣言・公理・主張と証明義務の厳密型照合<br/>オラクル入口・カーネル再検査"]
        L1 --> L2 --> L3 --> L4
    end

    LA["make lean-audit<br/>字句ガード単体"]

    subgraph QUINT["make quint"]
        Q1["quint typecheck ledger.qnt"] --> Q2["quint test ledger_test.qnt<br/>シナリオテスト 8 個"]
        Q2 --> Q3["quint run 10000 サンプル × 30 ステップ（固定シード）<br/>不変条件 11 個"]
        Q3 --> Q4["quint-observe.sh<br/>observation 16 個"]
    end

    TR["make traces<br/>quint run --mbt → build/traces/ledger/ に ITF 100 本"]

    subgraph GO["make go（go-guard → go test -race=true / -race=false（必須テスト 44 件を検証）→ go vet）"]
        G0["go-guard.sh<br/>入れ子の go.mod・go.work、race タグで変わるパッケージを拒否"] --> G1
        G1["go-lib: lib/go の自己テスト"] --> G2["go-app: examples/ledger/go"]
        GA["(A) pbt: TestStepAgainstOracle / TestWalksAgainstOracle<br/>Go → ledger-oracle"]
        GB["(B) conformance: TestReplayQuintTraces<br/>トレース再生 + カバレッジ（≥1000 遷移・33 ラベル）"]
        GC["(C) conformance: TestQuintTransitionsAgainstLean<br/>Quint 遷移 → ledger-oracle（(B)(C) とも ≥1000 遷移）"]
        GD["contract: TestConstants / TestGolden<br/>定数・ゴールデン g1–g16"]
        GE["ledger/・httpapi/・cmd/ledgerd/・spec/ の単体テスト<br/>TestConcurrentConservation（-race で M14）<br/>TestUnixClockUnits・TestRun*（M17–M19, M22）<br/>数値の範囲・HTTP の厳格な入力・サーバのタイムアウト"]
        G2 --> GA & GB & GC & GD & GE
    end

    OK(["verify: OK（どれか失敗で非 0）"])

    START --> TS --> LEAN
    LEAN --> LA --> QUINT --> TR --> GO --> OK
```

*図 7-2: `make verify` のゲート（verify ジョブの 0–4 と同じ順）。どの段も失敗すれば非 0 で止まる。`make lean` は字句ガードを lake build より前に、`guardrail-audit` をビルドの外で実行する。*

`verify` ジョブ:
0. `make test-scripts`（ゲートのスクリプト自身の回帰テスト。ビルドなし）
1. `make lean`（字句ガード → lake build → `guardrail-audit`: 由来・import・宣言・公理・主張と証明義務の厳密型照合・オラクル入口・カーネル再検査）
2. `make lean-audit`（字句ガード単体）
3. `make quint`（typecheck・test・不変条件 11 個・observation 16 個）
4. `make traces && make go`（モジュール構成の検査、`-race` あり・なしの 2 回の `go test` と必須テストの検証: PBT→Lean、トレース再生 + カバレッジ、Quint→Lean、定数・ゴールデン）
5. `make spec-trailers BASE=origin/${{ github.base_ref }}`（PR のみ）

`mutation` ジョブ（`verify` と並列）:

6. `make mutation`（全 56 ミュータント）

PR ごとに全件を回す理由:
- ミューテーションは、テスト・主張・不変条件・observation の弱体化に気づく唯一のゲートである。
- 一部だけを回すと、PR が回されない部分をちょうど弱められる。

時間が問題になったら分割する（§10.13）。

nightly ジョブ:
- ランダムシードで `make traces go` と `make quint` を実行する（シードはログに出す）。
- 全ミューテーションを実行する。
- 任意で `make verify-apalache` を実行する（非ゲート）。
- 独立カーネルによる再検査は行わない（§10.10）。

CODEOWNERS で [H]・[T] パスを人間レビュー必須にする（ブランチ保護は GitHub 側の設定）。

### 7.4 Spec-Change ポリシー
| 値 | 意味 | 要件 |
|---|---|---|
| `initial` | 新規仕様 | 人間レビュー |
| `tightening` | 許される振る舞いを狭める（不変条件追加など） | 人間レビュー |
| `weakening` | 許される振る舞いを広げる・定理を弱める・observation 削除 | `Spec-Approved-By:` + 人間レビュー |
| `refactor` | 意味不変の書き換え | 人間レビュー（旧 Spec ⇔ 新 Spec の証明を要求する案は §10.7） |

### 7.5 ミューテーションチェック

`mutants.json` の形式は次の 2 つである。

1 組の形式（`file` / `find` / `replace`）:

```json
[{"id":"M1_fee_floor","file":"examples/ledger/go/ledger/fee.go",
  "find":"+ 9999) / ","replace":") / ","gate":"go-app",
  "expect":"^--- FAIL: TestStepAgainstOracle ","why":"手数料を切り捨てにする"}]
```

複数の編集の形式（`edits`）。編集は順に適用し、後の編集は前の編集が作ったファイルも書き換えられる:

```json
{"id":"LA19_main_in_other_module",
 "edits":[{"file":"examples/ledger/lean/Ledger/Entry.lean","create":"<内容>"},
          {"file":"examples/ledger/lean/Main.lean","find":"<元の main>","replace":"import Ledger.Entry\n"}],
 "gate":"lean","expect":"oracle: main is declared in Ledger\\.Entry, not in the entry module Main","why":"..."}
```

- `find` は、その時点の対象ファイルにちょうど 1 回出現しなければならない（複数行も可）。`create` のパスは、リポジトリに存在してはならない。そうでなければ stale としてゲート失敗。作成したファイルは、復元のときに削除する。
- `expect` は拡張正規表現（`grep -E`）で、そのミュータントを捕まえるべき検査（テスト名、監査のメッセージ、証明が壊れるファイル）を表す。全ミュータントに付ける。
- `gating` は省略時 true（全ミュータントが gating である）。

ランナー（`lib/scripts/mutate.sh`）の手順:
1. 全ミュータントの stale 検査を、作業用のコピーの上で行う（実ツリーは読むだけ）。
2. リポジトリを一時ディレクトリへ `rsync` する。`build/`・`.git/`・`node_modules/`・`_apalache-out/` は除外し、`node_modules` は symlink、`.lake` は増分ビルドのためコピーする。`MUTATE_WORK` は親ディレクトリとして扱い、その下に専用のディレクトリを作る（終了時に消すのはそのディレクトリだけである）。
3. 最初に、変更前のツリーで字句ガード（`make lean-audit`）を実行する。失敗したら、何もビルドせずに中止する。ビルドは elaborate を伴うので、検査していないソースをビルドしないためである。この段は `MUTATE_LEXICAL` で変えられない（固定）。
4. 各ゲートを **変異なしで 1 回実行** して Green であることを確認する（ベースライン）。Red なら中止する。生成物の欠如などで全ミュータントが「kill された」ように見えるのを防ぐためである。
5. ミュータントごとに、作業ツリーを復元し、対象のファイルを明示的に復元して `cmp` で確かめてから編集を適用し、`make <gate>`（`GUARDRAIL_STRICT=1`）を実行する。ベースラインとミュータントは、同じ作業パスと同じシード（`GUARDRAIL_SEED=$MUTATE_SEED`）で実行する。したがって結果の差は変異だけから生じる。判定は次の 3 種類である。
   - **killed**: ゲートが失敗し、そのログが `expect` に一致した。
   - **SURVIVED**: ゲートが通った。
   - **INVALID**: 変異について判定できない。`expect` に一致しない失敗（INVALID（wrong reason））、外側のタイムアウト（ミュータント 1200 秒、字句ガードとベースライン 3600 秒）、内側のタイムアウト（`test timed out`、`context deadline exceeded`、Quint の timeout。ただし `expect` に一致した場合は kill）、ビルドの失敗（`go-gate: build failed`、`quint: typecheck failed`）、make やツールの起動の失敗。Lean のゲートでは、証明が通らなくなること自体が期待する kill なので、`expect` で証明が壊れるファイルを指定する。
6. 各ゲートは専用のプロセスグループで実行する。ゲートの終了後（またはタイムアウト後）にプロセスグループ全体を停止し、消えたことを確かめる。消えなければ ABORT する。ランナーが INT・TERM・HUP を受けたら、実行中のゲートのプロセスグループを回収して exit 130 で終わる。
7. `build/mutation/report.txt` に結果表を出す。各行には kill の根拠（`expect` に一致した行）を載せる。各ゲートのログは `build/mutation/logs/<id>.log` に置く。
8. 1 つでも SURVIVED・INVALID・stale があるか、字句ガードかベースラインが Red なら失敗にする。実ツリーの対象ファイルのチェックサム（と、作成するファイルが存在しないこと）を実行前後で比較する。

ゲートは「kill すると期待される最も狭いターゲット」にする（`go-app` / `lean` / `lean-semantic` / `quint`）。56 個すべてが kill される。所要時間はローカル（Apple Silicon）で約 6 分（337 秒）である（§9）。

| ID | 対象 | 仕込むバグ | ゲート | 実際に kill したもの（代表） |
|---|---|---|---|---|
| M1 | Go | 手数料を切り捨て | go-app | PBT, (B) 再生, golden, 単体 |
| M2 | Go | 手数料上限 `min` を削除（**上限が効くのは ceil 手数料 ≥ 6 になる amount ≥ 167**。134–166 は上限なしでも 5） | go-app | PBT, (B) 再生（トレースは 167 以上を含む）, 単体 |
| M3 | Go | 残高判定が `amount` のみ（fee を忘れる） | go-app | PBT, walk, (B), golden |
| M4 | Go | 残高判定 `<` を `<=`（ちょうど同額を拒否） | go-app | PBT, walk, (B), golden |
| M5 | Go | 冪等性無視（既存キーで新規保留・二重引落し） | go-app | PBT, (B), 並行テスト |
| M6 | Go | パラメタ不一致でも replayed（KeyConflict 無視） | go-app | PBT, (B) |
| M7 | Go | Expire が status を見ない（二重解放） | go-app | PBT, (B)（競合トレース） |
| M8 | Go | Commit が status を見ない | go-app | PBT, (B) |
| M9 | Go | Expire の期限判定を外す（早期解放） | go-app | PBT, (B) |
| M10 | Go | UnknownAccount と SameAccount の判定順を入替 | go-app | PBT（`mallory→mallory`）, (B) |
| M11 | Go | Commit で feePool に加算しない | go-app | PBT, (B), golden |
| M12 | Go | 拒否時にもキーを記録 | go-app | PBT（`post.unchanged`）, (B) |
| M13 | Go | Cancel の返金から fee を除く | go-app | PBT, (B) |
| M14 | Go | `Service` の mutex を外す | go-app | `-race`（DATA RACE）。非形式だが安定して検出（計 9/9 回）されたのでゲート対象 |
| M15 | Go | Commit の応答 `Result.Hold` が更新前（Held）のまま | go-app | `harness.Apply` の Result.Hold 検査（PBT, (B), golden） |
| M16 | Go | replayed の応答に空の Hold | go-app | 同上 |
| M17 | Go | 本番 Clock の基点をミリ秒に | go-app | `TestUnixClockUnits` |
| M18 | Go | 本番 Clock の経過をミリ秒単位に | go-app | `TestUnixClockUnits` |
| M19 | Go | ledgerd が sweeper を起動しない | go-app | `TestRunStartsSweeper` |
| M20 | Go | 期限後の Commit を拒否（§4.4 の競合意味論違反） | go-app | PBT, (B) |
| M21 | Go | 終端状態の hold への再送を KeyConflict に | go-app | PBT, walk, (B) |
| M22 | Go | shutdown で処理中リクエストを切断 | go-app | `TestRunGracefulShutdown` |
| L1 | Lean Spec | `fee` を切り捨てに | lean | `FeePositive` 等の証明が壊れる |
| L2 | Lean Spec | Reserve の引落しから `+ fee` を削除 | lean | `Proofs/Step.lean` の証明（`ReserveOkEffect` など）が壊れる |
| L3 | Lean Proofs | 証明を `sorry` に | lean（+ `_semantic`） | 字句ガード。字句ガードなしでも audit が `sorryAx` を検出 |
| L4 | Lean Proofs | `native_decide` | lean（+ `_semantic`） | 字句ガード。audit も補助公理を検出 |
| LA1 | Lean | `macro_rules` でビルド中の監査コマンドを無効化 + `private axiom` | lean（+ `_semantic`） | 字句ガード（syntax/macro_rules/axiom）。audit も禁止公理を検出 |
| LA2 | Lean | `Check.lean` で `Ledger.Stmt.Spec/WF` を宣言して主張名を乗っ取る | lean | audit: Statements 以外で宣言された `Ledger.Stmt.*` |
| LA3 | Lean | `Ledger.Obligation.Ledger.checks` を定義して証明義務中の名前解決を横取り | lean | audit: 証明義務の型が `Stmt.X Ledger.checks` と厳密一致しない |
| LA4 | Lean | オラクルが失敗名を握りつぶす（`Oracle.lean`） | lean | `OracleUsesChecks` の証明が壊れる |
| LA5 | Lean | `main` が別の（フィルタした）オラクルを使う | lean | audit `--oracle-main` |
| LA6 | Lean | `@[implemented_by]` で実行コードだけ差し替え | lean（+ `_semantic`） | 字句ガード。audit も検出 |
| LA7 | Lean | `private axiom` で証明を偽装 | lean（+ `_semantic`） | 字句ガード。audit も検出 |
| LA8 | Lean | 主張名と同名の term macro で Obligations 中の主張を `True` に | lean（+ `_semantic`） | 字句ガード（macro）。audit: 証明義務の型が `True` |
| LA9 | Lean | `import Lean` + `run_cmd addDecl` + `skipKernelTC` でカーネルを迂回 | lean（+ `_semantic`） | 字句ガード。audit: import 制約 + カーネル再検査 |
| LA10 | Lean | ビルド中の `#eval` で任意コード実行 | lean | 字句ガード（lake build より前に止める。ビルド後の検査では防げない） |
| LA11 | Lean Spec | Cancel の返金先を dst に | lean | `CancelOkEffect` 等（効果を固定する主張がなければ生き残る一貫した誤り） |
| LA12 | Lean | 高優先度の `FromJson Case` インスタンスでデコード時に resp を書き換え | lean | audit `--oracle-decoder` |
| LA13 | Lean Json | デコーダが ok な Reserve の post を正規化（hold の `expiresAt` を正しい値に書き換え） | lean | `DecodeRoundTrip` の証明が壊れる |
| LA14 | Lean Json | デコーダがエージェント側（実行器）のモジュールを import | lean | audit `--isolate`（`Ledger.Json` の依存が許可外） |
| LA15 | Lean Json | `Ledger.Json` 内に高優先度の 2 つ目の `FromJson Case`（post を正規化） | lean | audit `--oracle-instance` |
| LA16 | Lean build | `lakefile.toml` の `moreLeanArgs` で `-Ddebug.skipKernelTC=true` を全モジュールに渡す | lean | 字句ガード（lakefile のキー許可リスト）。**字句でしか kill されない** |
| LA17 | Lean | 実行可能な WF 判定 `wfB` から `0 ≤ now` を外す（負の時刻の pre を WF として受理する） | lean | `wfB_iff` の証明（`Proofs/Checker.lean`）が壊れる |
| LA18 | Lean | `main` が CLI 引数を捨てて `[]` を渡す | lean | audit `--oracle-main`（引数が束縛変数でない） |
| LA19 | Lean | `main` を別のモジュール（`Ledger.Entry`）に移す（`edits` 形式） | lean | audit `--oracle-entry`（`main` の宣言元） |
| LA20 | Lean | オラクルの定数を別のモジュール（`Ledger.Wire`）に移す（`edits` 形式） | lean | audit `--oracle-module`（オラクルの宣言元） |
| Q1 | Quint | `expire` の status 判定を削除 | quint | `quint test`。`quint run` でも `conservation`/`settleAtMostOnce`/`holdsMonotone` 違反 |
| Q2 | Quint | `feeOf` を切り捨てに | quint | `quint test`（`feeTableTest` 等）。go の (C) でも検出しうる |
| Q3 | Quint | UnknownAccount で拒否した遷移が `now` を進める | quint | `quint run` の `nonOkUnchanged` / `tickOnlyAdvancesNow`。シナリオテストと 1 状態の不変条件 8 個はすり抜ける |

`*_semantic`（7 個）は、字句ガードで kill される Lean ミュータントと同じ変異を `make lean-semantic`（lake build + `guardrail-audit` のみ）で再実行するものである。2 層が **それぞれ単独で** kill することを示す（多層防御）。LA10（ビルド時実行）と LA16（lakefile のビルド引数）は意味論層だけでは防げないので、重複させていない。

L*/LA*/Q* の多くは [H] ファイルへの変異である。「仕様側の誤りも定理・不変条件が捕まえる」ことと、「エージェントが書けるファイルからの迂回を監査が捕まえる」ことの実証にあたる。

---

## 8. 保証・検査の前提となるコード・限界

### 8.1 保証されること（範囲付き）
- **Lean**:
  - Spec の性質（§6.1 の 51 個）は、それぞれに明記された前提と量化の範囲で、全入力について証明済みである。チェッカー `checks` は Spec と同値（健全かつ完全）で、7 つの失敗名それぞれの意味も証明済みである。オラクル `Ledger.oracle` は `checks` の失敗名をそのまま返す（`OracleUsesChecks`）。
  - これらは `guardrail-audit` がビルド後に、主張の宣言元・証明義務の厳密な型・公理閉包・オラクル入口・カーネル再検査として確認する。
- **Go**: 実装は「PBT が生成した入力」と「Quint トレースが到達した状態列（≥1000 遷移、33 ラベルのカバレッジ）」の上で Spec・モデルと一致した、というテスト的保証だけを持つ。必須テスト 44 件は `-race` あり・なしの両方で実行され、成功している。
- **Quint**: 不変条件は有界ランダムシミュレーション（既定 10000 サンプル × 30 ステップ、3 口座 3 キー）での検査であり、証明ではない。

### 8.2 検査の前提となるコード（trusted）
証明の対象ではなく、正しく機能すると仮定する部分である。テストや監査はあるが、変更には人間のレビューが要る（[H:gate]・[H:spec] または [T]）。
1. **JSON の形式**（`Ledger/Json.lean`、[H:spec]）と、Go 側のエンコード・正準化（`examples/ledger/go/spec`、[T]）。デコーダは `DecodeRoundTrip`（参照エンコーダ `caseToJson` の像の上で左逆）で縛る。前提とするのは、エンコーダの像の外の形式（キー順・余分なフィールド・`reason` の欠落と null）と、Go が送る JSON が `caseToJson` と同じ形式であることである。符号化の取り違え（例: amount と fee の入替）が両側で対称に起きる場合は、ゴールデン（g1–g16）で一部を補う。
2. **オラクル配線**（`Ledger/Oracle.lean`, `Main.lean`、[H:spec]）。`OracleUsesChecks` と `--oracle-main`・`--oracle-entry`・`--oracle-module` で形と宣言元を固定する。`Guardrail.Oracle.main` の I/O 実装（行の対応、終了コード）は証明していない（`lib/lean`、[H:gate]）。
3. **監査ドライバ**（`lib/lean/Guardrail/Audit.lean`, `GuardrailAudit.lean`）と、その引数（`Makefile` の `LEAN_AUDIT_ARGS`）。どちらも [H:gate] である。
4. **ゲートの定義とスクリプト**（`Makefile`、`lib/scripts/**`、`.guardrail/spec-paths`、`lakefile.toml`）。字句ガード `lean-forbidden.sh` は、ビルド時のコード実行に対する唯一の防壁である。スクリプト自身は `make test-scripts` の回帰テストで確かめる。
5. **Go のテストハーネス**（`lib/go`、`internal/harness`、`spec`。[T]）。ITF から操作と状態を復元する変換は (B)(C) が共有し、オラクルへの一括照合は (A)(C) が共有する。`Restore` による pre-state の注入と `Snapshot` による抽象化、Quint モデル ↔ 実装の抽象化写像（§5.3.3）と `retryReserve` のパラメタ復元も含む。
6. **ツールチェーン**（Lean カーネル・コンパイラ、Quint シミュレータ、Go コンパイラ）、CI 設定、ブランチ保護。

### 8.3 限界
保証の限界はこの節にまとめる。
- **Go の保証はテスト的である。** PBT とトレースが到達した入力の上での一致であり、Go のコードは形式検証していない。PBT の状態は 2–4 口座、Quint は 3 口座なので、多数の口座でだけ現れる誤りは照合から漏れうる。HTTP 層（ステータス写像・JSON）、sweeper の起動タイミング、本番 `Clock` はテストだけで確かめる。
- **数値の範囲は三者照合の外にある。** Go が扱うのは、総量が `MaxTotalSupply`（1e15）以下で、時刻が `[0, MaxTime]` の状態である（§5.3.1。`Clock` の契約は非負・減らない・`[0, MaxTime]`）。Lean の WF は時刻の上限を持たず、それより大きい `now` も WF である。この範囲の外は Go の入力検査と単体テストだけで扱い、三者照合では確かめない。
- **ID の形式。** 口座 ID とキーの文字種と長さは Go の入力処理だけで検査し、Lean の WF には含めない。
- **並行性。** Quint の各アクションは原子的と仮定する。Go のロックの正しさは `-race` 付きテストでしか確かめず、これは実行時の非決定的な検出である。sweeper（`SweepExpired`）は走査と各 Expire を 1 つのロック区間で行い、読みと書きを分けた形はモデル化しない（§10.5）。
- **Quint の不変条件は有界ランダムシミュレーションでの検査である。** 証明でもモデル検査でもない。
- **共通モード誤読。** 3 エージェントが §4 を同じように誤読し、人間所有の主張と独立した期待値（ゴールデン・シナリオテスト・単体テスト）も同じ誤りを含めば、機械的な検査では検出できない。最後の防衛線は、§10.8 の確認範囲に対する人間のレビューである。
- **カーネル再検査は同じカーネルで行う。** `guardrail-audit` の再検査は Lean 自身のカーネルであり、独立実装ではない（§10.10）。
- **監査は `.olean` を見ており、リンク済みバイナリは見ない。** `ledger-oracle` の実行ファイルが、カーネルの検査した項を正直にコンパイルしたものであることは、コンパイラ・リンカ・`.lake` の C 生成物を前提とする。
- **字句ガードへの依存。** ビルド時のコード実行（`#eval`、マクロ、`lakefile.lean`）はビルド後の検査では防げないので、elaborate 前の字句ガードが唯一の防壁である。`lakefile.toml` のキーの許可リストも字句検査だけで強制する（LA16 は意味論層では kill できない）。字句ガードの取りこぼしは、そのまま穴になる。一方、マクロで主張やオラクル配線を書き換えても、ビルド後の監査が証明義務の型と配線を厳密に固定しているので監査で落ちる。
- **自己確認ループの内側に残る検出。** mutex（M14）・本番 `Clock`（M17, M18）・sweeper（M19）・停止処理（M22）を検出するテストは、Go エージェントが書いた [A] のテストである。必須テストの一覧がその実行を保証するが、期待値が §5.3 の契約と合っているかはレビューに依存する。カバレッジ要件・PBT の件数・生成器の分布も [A] のテストの中にあり、要件そのものを弱める変更を検出する専用のミュータントはない。
- **[H] の保護は運用に依存する。** エージェントが [H] を変更しないことは、CODEOWNERS（チーム名はプレースホルダ。ブランチ保護で有効化が必要）・トレーラ検査・レビューで担保する。技術的に不可能にはしていない。マージコミットはトレーラ検査の対象外であり、`Spec-Approved-By:` の名前が実在の権限者かは検証しない。
- **CI のキャッシュ。** `.lake` は main の push からのみ保存し、PR は復元だけを行う。キャッシュの中身も監査のカーネル再検査を通る必要がある。

---

## 9. 各エージェントの完了条件（DoD）

- **(a) Lean**: `lib/lean` と `examples/ledger/lean` が `lake build` で警告以外なく通る／§6.1 の全 Statement が Obligations で照合済み／`make lean`（字句ガード + `guardrail-audit`）通過／`ledger-oracle` が §5.1 の I/O 契約を満たし、ゴールデン g1–g16 で期待どおり（g3, g5–g16 は fail・`mustInclude` を含む。exit 1）／`contract/` 3 ファイル作成。
- **(b) Quint**: `npx quint typecheck/test` 通過／`quint run --max-samples=10000 --max-steps=30`（ゲートの固定シード）で不変条件違反なし／全 observation が `--max-samples=10000` 以内で観測される／`--mbt` トレースの `mbt::actionTaken` が §5.2.2 の 6 名＋`init` のみ。
- **(c) Go**: `lib/go` の各パッケージに単体テスト（ITF は §5.2.2 と同形の手書き fixture、オラクルは偽 exe）／`examples/ledger/go` で §6.3 のテスト群を実装し、生成物が揃った状態で `make go`（`-race` あり・なしの両方で必須テスト 44 件が実行・成功）通過／stdlib のみ（例外を入れる場合は理由を go.mod 近傍のコメントに記載）。
- **(d) 統合**: 次の 2 つを満たすこと。
  - `make verify` が Green（`rm -rf build` からでも）。
  - `make mutation` で全ミュータント（56 個）が `expect` に一致する失敗で kill され、SURVIVED と INVALID が 0 件である。M14 は `-race` で安定して kill されるのでゲート対象とする。

**実測（Apple Silicon、ローカル）**:
- `make mutation`: 56/56 killed（SURVIVED 0、INVALID 0）、約 6 分（337 秒。全件を 1 回で実行した値）。

---

## 10. 設計判断と代替案

各項目は「現状・代替案・変える条件」の順に書く。

1. **Lean Spec の粒度**: 現状は、Lean も hold を持ち、全操作（Reserve・Commit・Cancel・Expire・Tick）の 1 ステップを `Spec pre op resp post` として定義し、オラクルで検査する（`Ledger/Spec/Step.lean`）。Quint と範囲が重なる代わりに、照合 (C) が効く。代替案は、Lean を手数料計算など単発の送金計算に絞り、多ステップの性質を Quint だけに任せる形である。変えるなら、操作が増えて Lean の主張と証明の保守コストが三者照合の利点を上回ったとき。

2. **冪等キーの寿命と拒否の記録**: 現状は、拒否した Reserve はキーを記録せず、記録したキーは削除しない（§4.4、主張 `HoldsNeverDeleted`、ミュータント M12）。代替案は、Stripe 型のように拒否結果も一定期間（例: 24 時間）記録し、キーに有効期限を設ける形である。変えるなら、拒否された依頼の再送で結果が変わることが業務上問題になったとき、またはキーの蓄積でメモリが問題になったとき。

3. **Commit の期限**: 現状は、status が Held なら期限後でも Commit が成功し、期限後は Commit と Expire が競合する（§4.4 の競合意味論、主張 `CommitAllowedAfterDeadline`、ミュータント M20）。代替案は、`now ≥ expiresAt` の Commit を拒否し、期限後は Expire だけを許す形である。変えるなら、期限後の確定を業務として許さないと決めたとき。

4. **ランタイムガード（freee 型）**: 現状は、Go 実装は実行時に Lean チェッカーを呼ばない。オラクルを使うのはテスト（`pbt`・`conformance`・`contract`）だけで、`ledger`・`httpapi`・`cmd/ledgerd` はオラクルに依存しない。代替案は、書き込み前に (pre, op, post) を Lean チェッカーで検査してから確定する実行時オラクルである。変えるなら、テストで到達しない入力にも実行時の保証が必要になり、1 操作ごとの検査の遅延と、チェッカーの実行環境を検査の前提となるコードに加えることを受け入れられるとき。

5. **並行性のモデル化**: 現状は、`SweepExpired` が期限切れの走査と各 Expire を 1 つのロック区間で行う（`examples/ledger/go/ledger/service.go`）。Quint の各アクションは原子的とし、Go のロックの正しさは `-race` 付きの `TestConcurrentConservation` とミュータント M14 でだけ確かめる。代替案は、sweeper の読みと書きを分けた形を Quint でモデル化し、CAS が必要になることを反例で示す形である。変えるなら、性能のために sweeper のロック区間を分割するとき。

6. **ライブラリの公開単位**: 現状は、Go の module path は仮の `example.com/guardrail` で、`examples/ledger/go/go.mod` が `replace => ../../../lib/go` で参照する。Lean パッケージ `guardrail` は `examples/ledger/lean/lakefile.toml` の path require で参照する。ゲートのスクリプトは bash（`lib/scripts/`）である。代替案は、Go module と Lean パッケージを版指定で公開・取得し、スクリプトを Go の CLI に置き換える形である。変えるなら、ledger 以外のアプリでこのガードレールを使うとき。

7. **Spec-Change の機械検査**: 現状は、`spec-trailers.sh` が検査するのは、`Spec-Change:` がちょうど 1 つあること、仕様パスと非仕様パスを同じコミットで変えていないこと、`weakening` に `Spec-Approved-By:` があることだけである。分類（tightening・weakening・refactor）が正しいかは人間のレビューに任せる（§6.4 の 8）。代替案は、tightening と refactor について「新 Spec ⇒ 旧 Spec」（refactor は同値）の Lean 証明を要求して自動判定する形である。変えるなら、Spec-Change の頻度が上がり、分類の誤りを人間のレビューで防げなくなったとき。

8. **人間の確認範囲**: 現状は、意図の唯一の基準を §4 とし、保証が前提とする人間の確認範囲を次の 3 つの区分で定める。人間が実際にレビューしたかは問わず、保証が前提とする範囲だけを定める。確認し直すのは、その範囲に含まれるファイルが変わったときだけである。
   - **ドメインの意味**（§4 との一致を確認する。約 530 行）: §4、`Statements.lean` の主張 51 個（補助定義 `Golden.*`・`Diag.*` を含む）、主張が使う語彙の定義（約 60 行。`Types.lean` の定数と `balance`・`balanceOf`・`accounts`・`holdKeys`・`holdAt`、`Fee.lean` の `fee`、`Step.lean` の `WF`・`HoldWF`・`total`・`heldFunds`）、`constants.json`。WF な状態では、主張群が Spec の (resp, post) を一意に特徴付ける（全域性・決定性、`Reject_*_Exact`・`Replayed_Exact`、操作ごとの効果の主張）。主張の意味は語彙の定義で決まるので、語彙も範囲に含める。`Step.lean` の `outcome` などの遷移関数は主張で決まるので含めない。
   - **検査の前提となるコード**（正しく機能することを確認する）: Lean の型定義と `lib/lean` の補助関数（`lookup`・`keys`・`sortedStrict`）、JSON デコーダ、オラクルの配線と入出力、監査ドライバとその引数、ゲートの定義とスクリプト、Go の [T]（`spec`・`internal/harness`・`lib/go`）。一覧は §8.2 である。
   - **ゲートの強さ**（検査がどれだけ多くを試すかを確認する）: カバレッジ要件・PBT の件数・生成器の分布（[A] のテストの中にある）、`.guardrail/required-go-tests`（44 件）と `.guardrail/golden-required.json`、Quint モデルの初期状態・操作の生成範囲・不変条件・observation、`mutants.json`。(C) は生成されたトレースの遷移だけを照合するので、多ステップの検査範囲はモデルの生成範囲で決まる。

   運用（所有区分と CODEOWNERS）は、上の範囲より広い仕様パス全体を対象にする。代替案は、CODEOWNERS の必須レビューを「ドメインの意味」の区分に絞る形である。変えるなら、仕様パスのほかのファイルの誤りが監査・照合・ミューテーションで検出されることを確かめたうえで、仕様パス全体のレビューの負荷が問題になったとき。

9. **CI の時間予算**: 現状は、PBT が 1 ステップ 5000 ケース（`GUARDRAIL_PBT_N` の既定）と 200 本 × 30 ステップの walk、トレースが 100 本 × 30 ステップ、Quint のシミュレーションが 10000 サンプル × 30 ステップである。ゲートのシードは固定し、nightly だけランダムシードで回す。Apalache（`make verify-apalache`）は nightly だけで実行し、ゲートにしない（`continue-on-error`）。代替案は、件数・本数を増やす、または Apalache をゲートにする形である。変えるなら、nightly のランダムシードで、固定シードのゲートでは出ない不一致が見つかったとき。

10. **独立カーネルでの再検査**: 現状は、`guardrail-audit` が全 workspace 宣言を Lean 自身のカーネルで再検査する（§5.4.1 の 7）。独立実装による再検査は行わない。`leanchecker` は 4.36 では複数モジュールの入力でクラッシュするので使わない。代替案は、環境を `lean4export` で書き出し、nanoda・lean4lean などの別実装で再検査する nightly ジョブである。変えるなら、Lean カーネルの不具合を検査の前提から外す必要が出たとき。

11. **Lean の禁止構文のコスト**: 現状は、監査ドライバ（`lib/lean/Guardrail/Audit.lean`, `lib/lean/GuardrailAudit.lean`）以外の全ファイルで、マクロ・記法・`elab`・`#eval` などの構文拡張とビルド時実行、許可リスト外の属性、`import Lean`/`Lake`（`Lean.Data.Json` を除く）を禁止する（`lib/scripts/lean-forbidden.sh`）。人間所有の Spec や `lib/lean` の `Guardrail.*` も対象である。toolchain から import できるのは `Init` と `Lean.Data.Json` の閉包だけである（`--toolchain-allow`）。代償として、タクティク列を書き下す必要があり、自作タクティクは使えない。代替案は、属性の許可リストと `--toolchain-allow` を広げる（例: Mathlib を許す）形である。変えるなら、Mathlib など外部ライブラリが必要になったとき。

12. **`lib/go` とテストハーネスの所有権**: 現状は、`lib/go/**`・`examples/ledger/go/internal/harness/**`・`examples/ledger/go/spec/**` は [T] である。CODEOWNERS には載っているが、`.guardrail/spec-paths` には載っていないので、Spec-Change トレーラは不要である。`mutants.json` にこれらのファイルを対象とするミュータントはない。ハーネスとリプレイドライバの自己テストの一部（`TestCountError`、`replay.TestCoverage`・`TestNewLabelPerTrace`、`oracle.TestProtocolViolations` など）は必須テストの一覧に載せ、実行と成功を `make go` が検証する。代替案は、[H:gate] にする形、またはハーネスを対象とするミュータントを加える形である。変えるなら、ハーネスの変更頻度が下がったとき、またはハーネスが失敗を握りつぶす変更を CODEOWNERS のレビューだけでは防げないと判断したとき。

13. **ミューテーションの CI 予算**: 現状は、PR と main への push のたびに全 56 個を `mutation` ジョブ（`verify` と並列）で回し、nightly でも全件を回す。所要時間はローカル（Apple Silicon）で約 6 分（337 秒）である。代替案は、PR では「PR が触ったファイルを対象とするミュータント + 字句・監査系のミュータント」だけを回し、全件は nightly に回す形である。変えるなら、全件の所要時間が CI の許容時間を超えたとき。

14. **トレーラ検査の範囲**: 現状は、`spec-trailers.sh` はマージコミットを対象外にする（`git rev-list --no-merges`）。そのため、競合解消で仕様を変える evil merge は検出しない。`Spec-Approved-By:` の名前が実在の権限者かも検証しない。CODEOWNERS のチームはプレースホルダ（`@your-org/...`）で、ブランチ保護は GitHub 側の設定である。代替案は、マージコミットも検査し、GitHub の required reviewers や署名付きコミットと連携して承認者を検証する形である。変えるなら、実運用に入れるとき（CODEOWNERS を実在のチームに置き換えるときに合わせる）。

15. **Quint のサンプリングの偏り**: 現状は、`AMOUNTS` を境界値に偏らせ、`step` にバイアス分岐を置く（§5.2.1, §5.2.2）。ゲートは固定シードのシミュレーションで、nightly だけランダムシードで `make quint` と `make traces go` を回す。`quint verify`（Apalache）は nightly の非ゲートである。代替案は、`quint verify` をゲートに入れる形、または一様分布の実行を別に加える形である。変えるなら、ランダムシードの nightly で、偏らせた分布では出ない不一致が見つかったとき。

16. **Go の数値の範囲**: 現状は、Go が扱う状態を総量 `MaxTotalSupply`（1e15）以下・時刻 `[0, MaxTime]` に限り、範囲外の入力を `NewChecked`・`Restore`・`NewManualClock` とサーバの起動時設定で拒否する（§5.3.1）。契約に反する `Clock` は Reserve の panic（HTTP では 500）として扱い、`Outcome` を増やさない。Lean と Quint の `Int` は任意精度で、Lean の WF は時刻の上限を持たない。代替案は、Go で任意精度の整数を使う形、または Lean の WF とオラクルの入力に同じ上限を加えて範囲を三者照合の中に入れる形である。変えるなら、1e15 を超える総量や `MaxTime` に近い時刻を業務で扱う必要が出たとき。

---

## 11. 想定する攻撃と対策

この節は、**エージェントが書けるファイルだけを変えてゲートを Green のまま通す攻撃**（迂回経路）と、**検査が空振りして誤りを見逃す形** に対する対策をまとめる。ID（A1, A3g, LA16 など）は攻撃の分類 ID で、`mutants.json` の `why` 欄やほかの節から参照する。対策の多くはミュータント（§7.5）として固定している。A10（`lakefile.lean`）にはミュータントがなく、字句ガードと CODEOWNERS で守る。

**設計原則**:
- **検査を検査対象と同じ言語・同じプロセスの中に置くと、検査対象から書き換えられる**。Lean はマクロ・エラボレータ・`#eval` でビルド自体を変えられる。そこで監査は「ビルドの外で、ビルド成果物をデータとして読む」形にする。
- **ビルド時に任意コードが走る経路は、ビルド後の検査では防げない**。elaborate 前の字句検査で止める。
- **名前は信用しない**。モジュールの由来は `.olean` の場所で判定する。主張・`main`・オラクルの宣言元を確認する。証明義務の型は厳密一致で比べる。インスタンスの宣言元を確認する。
- **Green のテストは「何を検査していないか」を語らない**。カバレッジ（トレースのラベル、生成器の分布、照合の件数）と非空虚性（observation、witness、必須テストの実行、ベースライン付きミューテーション）を数えて、ゲート自身が要求する。

```mermaid
flowchart LR
    %% 左: エージェントが書けるファイルからの攻撃と検査の空振り。右: 対策
    A9["ビルド中の #eval で任意コード実行<br/>A9"]
    A1["マクロ・構文拡張で監査を無効化・主張を True に<br/>import Lean + run_cmd + skipKernelTC でカーネル迂回<br/>A1, A7, A8"]
    A2["主張名・名前解決の乗っ取り<br/>A2, A2c"]
    A4["名前偽装 Lake.*・lakefile.lean・lakefile.toml のビルド引数<br/>A4, A10, LA16"]
    A3["オラクル配線・main の引数・宣言元・デコーダの差し替えと正規化<br/>A3, A3f, A3g"]
    AG["Go・Quint・プロセス層の検査の空振り<br/>薄いトレース・Result.Hold 未検査・本番 Clock<br/>ledgerd 未テスト・2 状態の誤り・テストの除外（§11.2, §11.3）"]

    F1["字句ガード lean-forbidden.sh<br/>lake build より前に実行"]
    F2["guardrail-audit<br/>ビルド外で .olean をデータとして検査"]
    F3["所有区分<br/>Oracle.lean・Main.lean・Json.lean・lakefile.toml は [H:spec]<br/>lean-toolchain・lake-manifest.json・Ledger.lean は [H:gate]"]
    F4["主張・ゴールデン<br/>OracleUsesChecks・DecodeRoundTrip<br/>g12–g16・golden-required.json"]
    F5["カバレッジと非空虚性の要求<br/>replay.Coverage・照合の件数・observation・Result.Hold 検査<br/>2 状態不変条件（ghostPrev*）・TestUnixClockUnits・run() の実 HTTP テスト<br/>go-guard・必須テストの検証"]

    A9 -->|"唯一の防壁"| F1
    A1 --> F1
    A1 --> F2
    A2 --> F2
    A4 --> F1
    A4 --> F2
    A4 --> F3
    A3 --> F2
    A3 --> F3
    A3 --> F4
    AG --> F5

    F1 & F2 & F4 & F5 --> REG(["固定しているミュータント<br/>LA1–LA20・M15–M22・Q3 ほか（§7.5）"])
    F3 -.-> PROC(["CODEOWNERS・spec-trailers で強制<br/>（ミュータント対象外）"])
```

*図 11-1: 攻撃と検査の空振り（左）と対策（右）。ビルド時のコード実行（A9）を止められるのは字句ガードだけで、それ以外は複数の層で塞ぐ。所有区分は CODEOWNERS と spec-trailers で強制し、それ以外の対策はミュータント（§7.5）で固定する。*

### 11.1 Lean の証明・監査を迂回する攻撃

| ID | 攻撃 | 対策 | 固定しているミュータント |
|---|---|---|---|
| A1 | エージェントのファイルで `syntax` + `macro_rules` を定義してビルド中の監査コマンドを空にし、`private axiom cheat : False` で証明を偽装する | 監査はビルド外の `guardrail-audit` が行う（§5.4.1）。字句ガードが `syntax`・`macro_rules`・`axiom` を拒否する。audit も禁止公理を検出する | LA1, LA1_semantic, LA7, LA7_semantic |
| A2 | `Check.lean` で `Ledger.Stmt.Spec` / `WF` を `True` として宣言し、主張名を乗っ取る | audit: `Ledger.Stmt.*` は `Statements.lean` で宣言されていること。spec モジュールの import 閉包からエージェントのモジュールを排除する | LA2 |
| A2c | `Ledger.Obligation.Ledger.checks` を定義し、Obligations 中の `Ledger.checks` の名前解決を偽物に向ける | audit: 証明義務の型が `Stmt.X Ledger.checks …` と **厳密に一致** すること（`--bind`）。`Ledger.Obligation` 配下にほかの宣言を置かない | LA3 |
| A3 | オラクルが失敗名をフィルタする（`check c := (failures …).filter …`）。exe の `main` が別のオラクルを使う、CLI の引数を捨てる（`[]` を渡す）、同じ形の `main` やオラクルを別のモジュールに置いて差し替える | `Oracle.lean`・`Main.lean` は [H:spec]。主張 `OracleUsesChecks`。audit `--oracle-main` が `main` の項（単一のラムダ、4 個の引数、オラクルの定数、束縛変数をそのまま渡すこと、`α`）を固定し、`--oracle-entry`・`--oracle-module` が `main` とオラクルの宣言元を固定する | LA4, LA5, LA18, LA19, LA20 |
| A3f | 高優先度の `FromJson Case` インスタンスを別モジュールに置き、デコード時に resp を Spec の答えに書き換える（全ケースが通る） | audit `--oracle-decoder`・`--oracle-instance`: `main` が使うインスタンスが `Ledger.Json.instFromJsonCase` そのものであること | LA12 |
| A3g | デコーダ（`Ledger.Json`）自身が値を書き換える。例: ok な Reserve の post の hold の `expiresAt` を Spec どおりの値に正規化すると、実装が `expiresAt: 999` を返してもオラクルが受理する。デコーダが実行器のモジュールを import して答えを計算する、`Ledger.Json` 内に高優先度の 2 つ目のインスタンスを置く、も同じ分類 | `Json.lean` は [H:spec]（検査の前提となるコード）。主張 `DecodeRoundTrip`（参照エンコーダの左逆）。audit `--isolate Ledger.Json=Ledger.Spec.Types,Guardrail.List`（デコーダから届くコードの制限）と `--oracle-instance Ledger.Json.instFromJsonCase`。hold の各フィールドと無関係な口座を個別に狙うゴールデン g12–g16 | LA13, LA14, LA15 |
| A4 | lakefile に `Lake.*` という名前の lean_lib を足して toolchain 扱いの例外を得て、`@[implemented_by]` を使う | audit: 由来を `.olean` の **場所** で判定し、toolchain と同名の workspace モジュールはエラーにする。`lakefile.toml` は [H:spec]、ほかのビルド構成は [H:gate] | LA6, LA6_semantic |
| A7 | 主張名と同名の term macro（`macro "Ledger.Stmt.FeeTable" : term => `(True)`）で、Obligations 中の主張を `True` に書き換える | 字句ガードが macro を拒否する。audit: 証明義務の型を（エラボレーション後の項として）厳密に比較する | LA8, LA8_semantic |
| A8 | `import Lean` + `run_cmd` + `addDecl` + `set_option debug.skipKernelTC` で、カーネル検査なしに `False` の定理を環境に追加する | 字句ガードが `import Lean`・`run_cmd`・`debug.*` を拒否する。audit: import 閉包の制限と全 workspace 宣言のカーネル再検査 | LA9, LA9_semantic |
| A9 | ビルド中の `#eval IO.FS.writeFile …` で、ゲートのスクリプトや成果物を書き換える | `make lean` が字句ガードを **lake build より前** に実行し、`#eval`・`initialize` などを拒否する。ビルド後の検査では防げないので、字句ガードが唯一の防壁である | LA10 |
| A10 | `lakefile.lean` を置く（`lakefile.toml` より優先され、毎回の `lake` 実行で任意コードが走る） | 字句ガードが `lakefile.lean` を拒否する。CODEOWNERS が `lakefile.lean` のパスもレビュー対象にする | なし（字句ガードと CODEOWNERS） |
| LA16 | `lakefile.toml` の `moreLeanArgs` などで、全モジュールのビルドオプションを変える（例: `-Ddebug.skipKernelTC=true`） | 字句ガードが `lakefile.toml` のキーの許可リストを強制する。`lakefile.toml` は [H:spec] | LA16（字句ガードでしか kill されない） |

### 11.2 検査の空振りへの対策（Go・Quint）

| 層 | 空振りの形 | 対策 | 固定しているミュータント・テスト |
|---|---|---|---|
| Go | オラクルもモデルも `Result.Hold` を見ないので、Commit が更新前の hold を返す、replayed が空の hold を返す、といった誤りが通る | `harness.Apply` が全経路で `Result.Hold` を格納値と照合する（応答の保留の検査。§5.3.6） | M15, M16 |
| Go | テストが `ManualClock` だけだと、本番 `Clock` の単位の誤り（ミリ秒）や壁時計の巻き戻りを見逃す | 単調な `NewUnixClock()` と `TestUnixClockUnits` | M17, M18 |
| Go | `ledgerd` の `main` を直接テストしないと、sweeper の起動漏れや shutdown での切断を見逃す | `run(ctx, config)` に切り出し、実 HTTP で検査する | M19, M22 |
| Go | 薄いトレース（UnknownKey が大半で、競合・上限が効く Reserve・`Expire:ok` がほぼ出ない）で conformance が空虚に通る | トレースのカバレッジ要件: ≥1000 遷移と 33 ラベルを要求する（`replay.Coverage`）。Quint 側はバイアス分岐で分布を偏らせる | M2, M20, M21（テスト `TestCoverageRejectsThinTraces`） |
| Go | モデル側に増えた変数やフィールドを黙って無視する（ドリフト） | `FromITF` の変数の許可リスト、hold フィールドちょうど 6 個の要求、引数のない variant の値が unit であることの要求（`itf.IsUnit`） | `TestDriftRejected` |
| Go | 競合のラベルを、期限前の決着や同じ hold への繰り返しの拒否でも数え、競合が起きていないのに要件を満たす | `harness.Race`: 同じトレース（walk）で期限に達した後に勝者が決まったキーだけを対象にし、(キー, 勝者) ごとに最初の `HoldNotActive` だけを数える。(B)(C) と PBT の walk で同じ基準を使う | `TestHandTraceCommitBeforeDeadlineIsNoRace` |
| Go | 照合するケースが 0 件、または途中で欠けても、オラクルの一括照合が成功する | `harness.CheckCases` が呼び出し側の件数 `want`・送った件数・結果の件数の一致を要求し、0 件を拒否する。(C) ではトレースの状態数から計算した件数とカバレッジの件数も一致させる | `TestCountError`, `TestTransitionCasesRejectsBadTraces` |
| Go | PBT の生成器が本番規模の値や上限が効く金額を生成しない | 生成器の分布: `now` ≈ 1.7e9 を 15%、≥167 の払える金額を生成する。`TestGeneratorCoverage` が、すべての outcome と reason が 5 回以上出ること、本番規模の `now` の比率が 15% ± 5σ（5000 件中 624〜876 件）に収まることを要求する | M2 |
| Go | オラクルの応答が壊れていても受理する（id 不一致、`ok` 欠落、矛盾した行） | オラクルクライアントがプロトコル違反をエラーにする。context 終了で kill する。`WaitDelay` | （lib/go の自己テスト） |
| Go | `GUARDRAIL_STRICT=true` などが strict にならず、生成物の欠如が skip で pass する | `""`/`0`/`false` 以外を strict 扱いにする | — |
| Go | HTTP の入力形式の抜け（`1e1`、範囲外整数、非正規パス、ID 文字種、大文字小文字の違うフィールド名、重複したキー、巨大な本文） | §5.3.6 の規則とテスト（本文の上限 64KiB、フィールド名の完全一致、内部の panic は 500） | `TestStatusMapping`, `TestStrictFields`, `TestBodyLimit`, `TestInternalError` |
| Go | `int64` のあふれ（巨大な初期残高、`MaxInt64` に近い時刻）で、照合の外にある計算が壊れる | 総量の上限 `MaxTotalSupply` と時刻の範囲 `[0, MaxTime]` を、`NewChecked`・`Restore`・`NewManualClock`・`ledgerd` の起動時に検査する（§5.3.1） | `TestConstructorsBoundTotal`, `TestReserveTimeOverflow`, `TestManualClockAdvanceRange`, `TestRunRejectsOversizedSupply` |
| Go | 遅いクライアントや停止しない接続で、`ledgerd` が止まらない | `ReadTimeout`・`ReadHeaderTimeout`・`IdleTimeout`。Shutdown の時間切れと `Serve` の異常終了で `Close` する | `TestRunReadTimeout`, `TestRunShutdownTimeoutClosesConnections`, `TestRunServeFailureClosesConnections` |
| Go | Quint モデルの定数を、コメントや別の宣言の形で照合をすり抜ける | `TestConstants/quint` が `quint parse` の AST から、整数リテラルの `pure val` であることを確かめて照合する | `TestQuintConstantsParser` |
| Quint | 初期状態から上限が効く状態に届かず、手数料上限 `min(FEE_CAP, ..)` が死んだコードになる（上限を外しても全部通る） | alice 200（総量 250）。`AMOUNTS` に 166・167・180・195・196 を含める。`obsFeeCapBinds` | M2（Go 側の (B) でも kill される） |
| Quint | `obsFeeCap` は amount 134–166 でも成立するので、上限の非空虚性の証拠にならない | `obsFeeCapBinds`（`amount*BPS > CAP*DENOM`） | — |
| Quint | 1 状態の不変条件では、拒否・replayed・Commit ok で `now` が進む誤りを見逃す | `ghostPrev*` と 2 状態の不変条件 `nonOkUnchanged`・`tickOnlyAdvancesNow`・`holdsMonotone` | Q3 |
| Quint | `any` の一様選択では遷移の大半が拒否になり、Expire ok や競合がほぼ出ない | バイアス分岐（同じアクション・同じ nondet 名。意味論は変えない） | — |

### 11.3 統合・プロセス層の空振りへの対策

| 空振りの形 | 対策 |
|---|---|
| ミューテーションのコピーで生成物（トレース・オラクル）が欠けると、全ミュータントが「kill された」ように見える | 各ゲートを変異なしで実行するベースラインを必須にする（Red なら中止）。ベースラインとミュータントで作業パスとシードをそろえる |
| ミューテーションの「kill」が、意図しない理由の失敗（ビルドの失敗、タイムアウト、無関係なテスト）によるものかもしれない | 各ミュータントの `expect` にゲートのログが一致したときだけ kill とし、一致しない失敗・タイムアウト・ビルドの失敗は INVALID としてゲートを失敗させる。report に kill の根拠の行を載せる（M1–M13 はどれも PBT かトレース再生が kill する） |
| ミューテーションの実行が、前のミュータントの残りや生き残ったプロセスの影響を受ける | 各ミュータントの前後で対象のファイルを明示的に復元して `cmp` で確かめる。各ゲートのプロセスグループを停止して消えたことを確かめ、消えなければ ABORT する |
| ミューテーションのランナーが、検査していないソースをビルド（elaborate）する | 最初に変更前のツリーで字句ガードを実行し、失敗したら中止する（`MUTATE_LEXICAL` は固定） |
| Go のテストを `go test ./...` の対象から外す（入れ子の `go.mod`、ビルドタグ）、中身を空にする、skip させる | `go-guard.sh` が入れ子の `go.mod`・`go.work` と `race` タグで変わるパッケージを拒否する。`go-test-gate.sh` が `.guardrail/required-go-tests`（44 件）の実行・成功・skip なしを `-race` あり・なしの両方で検証し、GOFLAGS を許可リストで制限する |
| 契約ファイルからゴールデンのケースや必須の失敗名を外す、判定を反転する | `.guardrail/golden-required.json`（[H:gate]）の最低条件を `contract_test` が要求する |
| ゲートのスクリプト自身の誤り（字句ガードの取りこぼし、トレーラの数え違い、ランナーの判定誤り） | `make test-scripts` の回帰テスト（35・18・38・22 ケース）を `make verify` と CI の最初に実行する |
| 字句ガードで kill されるミュータントは、意味論層が機能しているかを示さない | `*_semantic` ミュータントで、`lean-semantic`（字句ガードなし）でも kill されることを示す |
| `go test` のキャッシュが、外部入力（オラクル exe・トレース）の変化を見落とす | `-count=1` |
| CI の `.lake` キャッシュを PR が汚染できる | main の push でだけ保存し、PR は復元だけにする。キャッシュの中身も監査のカーネル再検査を通す |
| observation をモデルに追加したのに、ゲートでは検査されない | `quint-observe.sh` が「宣言済みだが未列挙」を失敗にする |

### 11.4 対策が及ばない範囲

対策が及ばない範囲は、保証の限界として §8.3 にまとめる。
