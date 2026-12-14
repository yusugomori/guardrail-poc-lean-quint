# examples/ledger/go — Go 実装と Go 側のガードレールテスト

module `example.com/ledger` は `example.com/guardrail` に依存し、`replace` で `../../../lib/go` を参照する。ルートの `go.work` が 2 つのモジュールをまとめる。標準ライブラリだけを使う。実装は `docs/DESIGN.md`（§4, §5.3）から、Lean と Quint のソースを読まずに独立に書いた。

## パッケージ構成

| パッケージ | 内容 |
|---|---|
| `ledger` | 実装（§5.3.1）。`Service`（mutex 1 つ。各操作は検査と更新を 1 つのクリティカルセクションで行う）、`constants.go`、`fee.go`、操作ごとのファイル（`reserve.go`, `commit.go`, `cancel.go`, `expire.go`）、`Clock`（`ManualClock` / `NewUnixClock`）、`SweepExpired`、コンストラクタ `New` / `NewChecked` / `Restore`。テストは `TestConcurrentConservation`（非形式。`-race` 用）、`TestUnixClockUnits`、総量と時刻の範囲のテスト |
| `spec` | 正準 JSON の `State` / `Op` / `Resp` / `Case`（§5.1.1, §5.3.2）、`FromSnapshot`、`ToSnapshot`、`FromITF`（ドリフト検査 `CheckITFVars` と hold のフィールドの完全一致を含む）、`RespFromITF`、`Diff`。検査の前提となるコード（trusted） |
| `internal/harness` | 生成物の場所（下記の環境変数）、`Exec` / `Apply`（`spec.Op` を `Service` に適用する。`Apply` は `CheckResultHold` で `Result.Hold` も検査する）、`Context`（オラクル呼び出しの期限）、`CheckCases`（オラクルへの一括照合、報告、`build/oracle/failures-<pkg>.jsonl` への出力）。検査の前提となるコード（trusted） |
| `pbt` | (A) Go ↔ Lean。`TestStepAgainstOracle`（§6.3 の偏った生成器。15% は本番規模の `now`（約 1.7e9）を足し、手数料の上限が効く金額 ≥ 167 も生成する）、`TestWalksAgainstOracle`（alice 100 / bob 50 / carol 0 から 200 本 × 30 ステップ。`WalkOp` は Tick と Commit・Expire の競合に偏らせる）、`TestGeneratorCoverage`（オラクル不要。生成した pre-state が WF であること、全 outcome・reason、境界の形、walk での `Expire:ok` と競合の両順序がそれぞれ 5 回以上出ること）、`TestProductionShareBounds`、`TestWFRejects` |
| `conformance` | (B) `TestReplayQuintTraces`（`LEDGER_TRACES_DIR` を `replay.Dir` で再生）と (C) `TestQuintTransitionsAgainstLean`（`replay.Transitions`）。どちらも `#meta.status == "ok"`、状態 0 が `init` であること、**カバレッジ**（≥1000 遷移と `RequiredLabels()` の 33 ラベルそれぞれ 1 回以上）を要求する。ラベルは、§4.4 の op:outcome[reason] の全組、Quint の全アクション、Commit・Expire の競合の両順序、手数料の上限到達と上限が効く金額（≥ 167）、残高ちょうどの Reserve である。自己テストで、薄いトレース、ドリフト、期限前の Commit を競合に数えないこと、(C) の件数の不一致、不正な初期状態を拒否することを確かめる |
| `contract` | `TestConstants`（Go の定数 == DESIGN §4.1 == `contract/constants.json` == Quint モデルの `pure val` == `ledger-oracle --constants`）、`TestGolden`（オラクルの出力が `golden.expected.jsonl` と一致し、`mustInclude` の名前が失敗名に含まれること。`spec.State` のエンコードが各ゴールデンの `pre` を再現すること。`ok` を期待する各ゴールデンについて、実装が resp と post を再現すること）、`TestGoldenRequired`（`.guardrail/golden-required.json` の最低条件） |
| `httpapi` | HTTP 層（§5.3.4）。`TestStatusMapping`（ステータス、reason、返す hold が格納値と一致すること）、`TestStrictFields`、`TestBodyLimit`、`TestInternalError` |
| `cmd/ledgerd` | サーバ。`run(ctx, config)` が HTTP を提供し、sweeper の goroutine を動かし、停止時は処理中の要求を最大 10 秒待つ。フラグは `-addr`、`-accounts alice=100,bob=50`（総量 ≤ 1e15）、`-sweep 1s`（> 0）。`TestRunStartsSweeper` と `TestRunGracefulShutdown` は `ManualClock` を使い、実際の HTTP で動かす |

アプリに依存しない部品（ITF のデコード、再生ドライバ、JSONL オラクルクライアント、`quint run --mbt` のラッパー、シードと環境変数の補助）は `lib/go`（`example.com/guardrail/{itf,replay,oracle,quint,pbt}`）にある。

## 実行方法

```sh
# リポジトリのルートで
make lean traces   # またはオラクルのビルドとトレース生成を手で行う:
npx quint run examples/ledger/quint/ledger.qnt --mbt \
  --out-itf=build/traces/ledger/trace_{seq}.itf.json \
  --n-traces=100 --max-samples=100 --max-steps=30 --seed=42

cd lib/go && go vet ./... && go test -race ./...
cd examples/ledger/go && go vet ./... && GUARDRAIL_STRICT=1 go test -race ./...
```

ゲートとしては `make go` を使う（必須テスト 44 件の実行・成功・skip なしを検証する）。

生成物がないとき、オラクル・トレース・契約のテストは **skip** する（skip は合格ではない）。`GUARDRAIL_STRICT=1`（または `true`）では失敗になる。

PBT の失敗の再現: 各 PBT テストはシードをログに出し、失敗時にも再度出す。`GUARDRAIL_SEED=<seed>`（と同じ `GUARDRAIL_PBT_N`）で再実行する。失敗ケースは 1 行 1 JSON オブジェクト `{"test","seed","case","failures","error"}` として `build/oracle/failures-<pkg>.jsonl`（`<pkg>` は `pbt`, `conformance`, `contract`）に書く。`go test` はパッケージを並列のプロセスで実行するので、ファイルはパッケージごとに分け、各プロセスの最初の書き込みで切り詰める。1 ケース（`.case`）はそのままオラクルに渡せる:
`jq -c .case build/oracle/failures-pbt.jsonl | examples/ledger/lean/.lake/build/bin/ledger-oracle`

## 環境変数

| 変数 | 既定値 | 意味 |
|---|---|---|
| `LEDGER_ORACLE` | `<repo>/examples/ledger/lean/.lake/build/bin/ledger-oracle` | オラクルの実行ファイル |
| `LEDGER_TRACES_DIR` | `<repo>/build/traces/ledger` | `*.itf.json` トレース |
| `GUARDRAIL_SEED` | 時刻から生成（常にログに出す）。`make` は固定値を渡す | PBT のシード（10 進または `0x…`） |
| `GUARDRAIL_PBT_N` | 5000 | `TestStepAgainstOracle` のケース数 |
| `GUARDRAIL_STRICT` | 未設定 | `1` または `true` なら生成物の欠落を `t.Fatal` にし、それ以外は `t.Skip` にする（`""`, `0`, `false` は非 strict。その他の値は strict として扱う） |
| `GUARDRAIL_REPO_ROOT` | 自動検出 | リポジトリのルート。既定は、テストの作業ディレクトリから最も近い、`go.work` か `.git` を含む祖先。DESIGN にはない拡張で、コピーしたツリーでテストを実行するときに使う |

## ミューテーションのアンカー（DESIGN §7.5）

定義は `examples/ledger/mutants/mutants.json` にある。各 `find` は対象ファイルにちょうど 1 回だけ現れ、置換後もコンパイルが通る。パスは `examples/ledger/go/` からの相対パスである。

| ID | ファイル | 変異（find → replace） | kill するテスト |
|---|---|---|---|
| M1 | `ledger/fee.go` | `+ 9999) / ` → `) / `（切り捨て） | `TestStepAgainstOracle` |
| M2 | `ledger/fee.go` | `min(ceil, FeeCap)` → `ceil`（上限なし） | `TestStepAgainstOracle` |
| M3 | `ledger/reserve.go` | `s.balances[src] < amount+fee {` → `s.balances[src] < amount {` | `TestStepAgainstOracle` |
| M4 | `ledger/reserve.go` | `s.balances[src] < amount+fee {` → `s.balances[src] <= amount+fee {` | `TestStepAgainstOracle` |
| M5 | `ledger/reserve.go` | `if h, exists := s.holds[key]; exists {` → `… exists && false {` | `TestStepAgainstOracle` |
| M6 | `ledger/reserve.go` | `if h.Src == src && h.Dst == dst && h.Amount == amount {` → `if true {` | `TestStepAgainstOracle` |
| M7 | `ledger/expire.go` | `if h.Status != Held {` → `if false {` | `TestStepAgainstOracle` |
| M8 | `ledger/commit.go` | `if h.Status != Held {` → `if false {` | `TestStepAgainstOracle` |
| M9 | `ledger/expire.go` | `if s.clk.Now() < h.ExpiresAt {` → `if false {` | `TestStepAgainstOracle` |
| M10 | `ledger/reserve.go` | `if !s.known(src) \|\| !s.known(dst) {` → `if src != dst && (!s.known(src) \|\| !s.known(dst)) {`（SameAccount を先に判定するのと同じ） | `TestStepAgainstOracle` |
| M11 | `ledger/commit.go` | `s.feePool += h.Fee` → `_ = h.Fee` | `TestStepAgainstOracle` |
| M12 | `ledger/reserve.go` | `return rejected(InsufficientFunds)` の前で hold を記録する | `TestStepAgainstOracle` |
| M13 | `ledger/cancel.go` | `s.balances[h.Src] += h.Amount + h.Fee` → `s.balances[h.Src] += h.Amount` | `TestStepAgainstOracle` |
| M14 | `ledger/service.go` | `mu := &s.mu` → `mu := &sync.Mutex{}`（呼び出しごとに新しい mutex になり、排他がなくなる） | `-race`（`WARNING: DATA RACE`） |
| M15 | `ledger/commit.go` | 確定後の hold を写しに格納し、`Result.Hold` に確定前の hold を返す | `TestStepAgainstOracle` |
| M16 | `ledger/reserve.go` | `return replayed(h)` → `return replayed(Hold{})` | `TestStepAgainstOracle` |
| M17 | `ledger/clock.go` | `base: t.Unix()` → `base: t.UnixMilli()` | `TestUnixClockUnits` |
| M18 | `ledger/clock.go` | `c.since(c.start)/time.Second` → `c.since(c.start)/time.Millisecond` | `TestUnixClockUnits` |
| M19 | `cmd/ledgerd/main.go` | `sweep(ctx, svc, cfg.Sweep, logf)` → `<-ctx.Done()` | `TestRunStartsSweeper` |
| M20 | `ledger/commit.go` | 期限後の Commit を `HoldNotActive` で拒否する | `TestStepAgainstOracle` |
| M21 | `ledger/reserve.go` | 再送を `Held` のときだけ `replayed` にする | `TestStepAgainstOracle` |
| M22 | `cmd/ledgerd/main.go` | `srv.Shutdown(shutdown)` → `srv.Close()` | `TestRunGracefulShutdown` |

## 実装上の判断

保証の限界は DESIGN §8.3 にまとめてある。ここでは、DESIGN が決めていない点について選んだ実装と、その理由を書く。

- **Init の応答。** `spec.FromITF` は Quint の `lastResult = Init` を擬似 outcome `"init"`（`spec.OutcomeInit`）に写す。これは初期状態にだけ現れ、再生のインデックス 0 で比較し、オラクルには送らない。
- **`Restore` の入力検査。** `ledger.Restore(s, clk)` は `clk.Now() == s.Now` を要求し、時計は設定しない。`now` が `[0, MaxTime]` の外にある状態、総量が `MaxTotalSupply` を超える状態、負の残高・手数料プール、キーが格納先と食い違う hold、不正な status の hold を拒否する。それ以外の WF の検査はオラクルの `pre.wf` に任せる。
- **生成する `expiresAt`。** §6.3 は `expiresAt ∈ [now−3, now+3]` を求める。生成器はこれを 0 で下限を切る（到達可能な状態では常に `expiresAt ≥ HOLD_TTL` である）。生成器は hold の手数料を `ledger.Fee` ではなく、§4.2 を独立に書いた `specFee` で計算する。手数料のミュータントが pre-state を壊すと、実装の誤りではなく `pre.wf` の失敗として現れるからである。
- **未登録口座。** 生成器は未登録口座として Quint モデルと同じ `mallory` を使い、`mallory → mallory` も生成する。M10 を観測できるようにするためである。
- **トレースの検査。** (B) と (C) は次のトレースを拒否する。`#meta.status` が `"ok"` でないもの（モデルの不変条件違反）、状態 0 が `init` でないもの（`replay.Require`）、`balances, holds, feePool, now, lastResult, ghost*, mbt::*` 以外の変数を持つもの、hold のフィールドが `src, dst, amount, fee, expiresAt, status` と完全に一致しないもの。モデルのドリフトを黙って無視しないためである。
- **`Result.Hold`。** オラクルもモデルも `Result.Hold` を見ないので、`harness.Apply`（PBT、walk、(B)、ゴールデンが使う）が検査する。`rejected` なら `nil`、`ok` / `replayed` なら操作後にそのキーで格納されている hold と全フィールド（`Key` を含む）が等しいこと。
- **オラクルクライアントの厳密さ。** §5.1.3（終了コード 2/3 と行数の不一致はエラー）に加えて、`oracle.Client.Check` は次もエラーにする。出力の `id` が入力の `id` と（JSON として、型を問わず。入力にないときは `null`）異なる行、`ok` のない行、`ok:true` で失敗名がある行、`ok:false` で失敗名も error もない行、終了コード 0/1 で `error` 行がある場合、失敗ケースがあるのに終了コード 0 の場合、失敗ケースがないのに終了コード 1 の場合。context が終わるとオラクルを kill し、エラーは `ctx.Err()` を包む。子プロセスが出力パイプを開いたままにしたときは、`WaitDelay`（既定 2 秒）の後で強制的に閉じて報告する。テストからの呼び出しには `harness.Context` で期限を付ける（最大 5 分、かつ `go test -timeout` より前）。
- **ゴールデンの包含関係。** 「g3 は `resp.outcome` を含む」は接頭辞で判定する（§5.1.2 は、接頭辞を保てば Lean 側が検査名を細分化することを許す）。g5 は、DESIGN が特定の検査名を挙げていないので、`ok=false` と空でない失敗名の列だけを要求する。
- **HTTP。**
  - `GET /v1/accounts/{id}` は必須の 3 フィールドに加えて `"account":{"id","balance"}` を返す。DESIGN は残高の返し方を決めていない。
  - 400（reason は `null`）とするもの: 不正な JSON、未知のフィールド、末尾のデータ、欠けたフィールド、`[A-Za-z0-9_-]{1,64}` に合わないキー、`[a-z0-9_-]{1,32}` に合わない口座 ID（`src`, `dst`, `{id}`。§4.3）、JSON の整数リテラル `-?(0|[1-9][0-9]*)` でない `amount`（**`1.5`、`1.0`、`1e1` はすべて 400**。整数値でも指数表記は受け付けない）、引用符付きまたは `null` の `amount`、正規化されていないパス（`/v1/transfers//commit`、`/./`、末尾の `/`。net/http に任せると 307 になる）。
  - int64 の範囲外の整数 `amount` は 422 `InvalidAmount`（キーが既存なら §4.4 どおり 409 `KeyConflict`）とする。台帳を呼ぶ前に int64 の範囲に丸めるが、これで結果は変わらない。
  - `GET /v1/transfers/{key}` で未知のキーは 404、reason は `UnknownKey` とする。
- **本番の `Clock`。** `ledger.NewUnixClock()` は、開始時の Unix 時刻に Go の単調時計で測った経過秒数を足す（壁時計が戻っても後退しない）。したがって `HOLD_TTL = 3` は 3 秒である。
- **オーバーフロー。** `New` / `NewChecked` / `Restore` と `ledgerd` は、総量が 1e15（`MaxTotalSupply`）を超える初期状態を拒否する。各操作は総量を保存するので、残高・hold・手数料プールが 1e15 を超えることはなく、int64 はオーバーフローしない。
- **トレースのディレクトリ。** `quint run --out-itf=build/traces/ledger/trace_{seq}.itf.json` は、`build/traces/ledger/` が存在しないと終了コード 1 で失敗する。手で実行するときは先に `mkdir -p` する。`guardrail/quint.RunMBT` はディレクトリを作り、`KeepExisting` を指定しない限り古い `trace_*.itf.json` を削除する。
