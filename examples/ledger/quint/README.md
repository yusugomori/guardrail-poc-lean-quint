# Quint モデル: ポイント台帳（2 相送金）

- `ledger.qnt`（module `ledger`）は、`docs/DESIGN.md` §4・§5.2 から独立に書いたプロトコルのモデルである。状態、6 つのアクション、`step`、不変条件 11 個、observation 16 個からなる。
- `ledger_test.qnt`（module `ledger_test`）は、§5.2.5 の `run` シナリオテスト 8 個を持つ。

リポジトリのルートで実行する。

```sh
npx quint typecheck examples/ledger/quint/ledger.qnt
npx quint test examples/ledger/quint/ledger_test.qnt
npx quint run examples/ledger/quint/ledger.qnt --max-samples=10000 --max-steps=30 --seed=42
npx quint run examples/ledger/quint/ledger.qnt --max-samples=10000 --max-steps=30 --seed=42 --observation=obsFeeCapBinds
npx quint run examples/ledger/quint/ledger.qnt --mbt --out-itf=build/traces/ledger/trace_{seq}.itf.json \
  --n-traces=100 --max-samples=100 --max-steps=30 --seed=42
```

ゲートとしては `make quint`（typecheck、シナリオテスト、不変条件、observation）と `make traces`（トレース 100 本）を使う。

## モデルの構成

宣言、`step` の形、不変条件、observation、シナリオテストは DESIGN §5.2 で固定されており、モデルはそれに従う。主な点と理由は次のとおりである（詳細は §5.2.1–§5.2.5）。

1. **初期残高は `alice 200, bob 50, carol 0`（総量 250）である。** 手数料の上限 `min(FEE_CAP, ..)` が効くのは amount ≥ 167 で、残高 172 以上が必要である。alice 200 なら初期状態から 167..195 を Reserve でき、195 + 5 = 200 は上限が効くことで初めて残高ちょうどになる（上限がなければ手数料は 6）。`TOTAL_SUPPLY` は `ACCOUNTS.fold(0, (s, a) => s + INIT_BALANCES.get(a))` で導出し、`conservation` が使う。
2. **`AMOUNTS` は境界値に偏らせたサンプリング集合である。** 不正な金額と払えない金額、§4.2 の手数料表の境界、上限が効き始める境界 166/167、各手数料帯の内点、alice と bob の残高ちょうどとその +1 を含む。30 ステップ以内で境界に当てるためである。サンプリングしない内点（たとえば 2–32）は、Lean の証明と Go の PBT が扱う。分布を変えるだけで、意味論は変えない。
3. **`step` は §5.2.2 の基本分岐の後にバイアス分岐を持つ。** `any` は*有効な*分岐から一様に選ぶ（`actionAny` は分岐を並べ替えて最初に有効なものを取る）ので、重複した分岐は重みとして働く。各バイアス分岐は 6 アクションのいずれかを直接呼ぶ（ラッパーなし）ので、`mbt::actionTaken` は `reserve, retryReserve, commit, cancel, expire, tick` のいずれかである。`nondet` の名前は `key: str, src: str, dst: str, amount: int` のままで、`mbt::nondetPicks` もこの 4 フィールドだけを持つ。pick 集合が空の分岐は無効になり、`tick` は常に有効なのでデッドロックはない。バイアス分岐は次のとおりである。
   - 新しいキー（`KEYS.exclude(holds.keys())`）、残高のある `src`（`balances > 0`）、`dst ∈ ACCOUNTS \ {src}`、払える `amount ∈ AMOUNTS` での `reserve`。残高ちょうどと上限が効く手数料を含めて `ok` を生む。
   - 記録済みのキーを、格納された `src` と `amount`、`dst ∈ ACCOUNTS \ {src}` で再送する `reserve`。`replayed` か `KeyConflict` を生む（`retryReserve` と異なり `actionTaken = reserve`）。
   - `key ∈ holds.keys()` での `commit` / `cancel` / `expire`。
   - `key ∈ expirableKeys`（`Held ∧ now ≥ expiresAt`）での `expire` ×2 と `commit` ×1。Commit と Expire の競合の両順序を出す。
   - 2 つ目と 3 つ目の `tick`。hold が実際に期限に達するようにする。

   バイアス分岐が生む遷移は、すべて基本分岐でも生成できる。金額はすべて `AMOUNTS` から取り、キー・`src`・`dst` はすべて `KEYS` / `SRC_DST` に含まれる。`UnknownKey`、`UnknownAccount`、`SameAccount`、`InvalidAmount`、`InsufficientFunds` は基本分岐が生む。
4. **ゴースト状態変数。** `ghostDebits`、`ghostSettles` に加えて、2 状態の性質のために `ghostPrevBalances: str -> int`、`ghostPrevHolds: str -> Hold`、`ghostPrevFeePool: int`、`ghostPrevNow: int` を持つ。それぞれ直前のステップの*前*の比較対象の状態を保持する。各アクションは内部で補助アクション `savePrev` を呼んでこれらを設定するので、`actionTaken` は変わらない。`init` は初期状態を設定する。名前が `ghost` で始まるので、Go はこれらを照合しない。
5. **2 状態の不変条件**（`ghostPrev*` と現在の状態を比べる）。1 状態の性質だけでは「拒否で `now` が進む」「Commit の ok で `now` が進む」といった誤りを検出できないので置く。
   - `nonOkUnchanged`: `lastResult ∈ {Replayed, Rejected(_)}` なら、`balances`、`holds`、`feePool`、`now` がすべて `ghostPrev*` と等しい（§4.4「状態は完全に不変、now も含む」）。
   - `tickOnlyAdvancesNow`: `now == ghostPrevNow`、または `now == ghostPrevNow + 1 ∧ lastResult == Ok ∧ balances/holds/feePool が不変`。
   - `holdsMonotone`: `ghostPrevHolds` の各 hold が同じ `src, dst, amount, fee, expiresAt` で残り、終端状態の hold は完全に不変である（§4.3: hold は削除されず、`Held` 以外の status は終端である）。
6. **`obsFeeCapBinds` と `obsFeeCap`。** `obsFeeCapBinds` は `∃ hold. amount * FEE_BPS > FEE_CAP * FEE_DENOM`（ceil の手数料が `FEE_CAP` を超える、すなわち amount ≥ 167）である。`obsFeeCap`（`∃ hold. fee == FEE_CAP`）は amount 134–166 でも成り立ち、上限が効いたことの証拠にはならないので、両方を置く。どちらも Makefile の `OBSERVATIONS` に列挙する。
7. **`exactBalanceTest`。** alice の 195（ok、残高 0、手数料は上限の 5）と 196（`InsufficientFunds`、記録されない）を送金し、Commit する。その後 bob の残高は 245 になり、241 は `InsufficientFunds`、240 は残高ちょうどで手数料は上限が効く。他のテストは、リテラルの残高ではなく `init0(a) ± delta` で書く。

## 実装上の判断

保証の限界は DESIGN §8.3 にまとめてある。

1. **§5.2.1 にない補助宣言。** `TOTAL_SUPPLY` と、定義 `hasHold`、`isAccount`、`savePrev`、`unchangedWith`、`activeKeys`、`expirableKeys`、`fundedAccounts`、`affordableAmounts`、`sumBalances`、`heldTotal`、`isNonOk`、`unchangedSincePrev`、`someHoldWithStatus` を置く。いずれも状態変数でも `step` の分岐でもないので、ITF には現れない。
2. **`retryReserve(key)` はガード `hasHold(key)` を持つ。** `step` の分岐はキーを `holds.keys()` から選ぶので、`step` の中では常に有効であり、格納された `(src, dst, amount)` を `reserve` で再送して `replayed` を生む。未知のキーで直接呼ぶとアクションは無効になる。§4.4 にその意味論がないので、`UnknownKey` は生まない。
3. **`obsBalanceZero`。** 「a からの hold が存在する」を「`src == a` の hold が status を問わず存在する」と読む。
4. **`settledIffTerminal` は `KEYS` 上を量化する。** `KEYS` はゴーストのマップの定義域であり、`step` は `KEYS` のキーでしか hold を作らない。
5. **`expire` の判定の 2 行目と 3 行目は意図して 1 行に書く。** Q1 のミューテーションに一意のアンカーを与えるためである（下記）。
6. Quint 0.35 の `quint run` は既定で Rust バックエンドを使い、通常の実行の最後に observation ごとの観測数を出力する。存在しない名前を `--observation=<name>` に渡した場合も終了コード 1 になる。
7. `quint verify` を実行しない限り、`_apalache-out/` は作られない。実行するときは `build/` か一時ディレクトリで行う（`make verify-apalache` は `build/` で実行する）。

## 不変条件の自己検査

誤りを入れたモデルに対して `quint run --max-samples=10000 --max-steps=30 --invariant=<名前>` を不変条件 1 つずつ実行し、どの不変条件がその誤りを検出するかを確かめた結果である。

| 入れた誤り | 検出する不変条件（1 つずつ検査） |
|---|---|
| `unchangedWith` が `now' = now + 1` とする（拒否・再送で時刻が進む） | `nonOkUnchanged`、`tickOnlyAdvancesNow`（1 状態の 8 個では検出されない） |
| 同上、ただし `Rejected(_)` のときだけ | `nonOkUnchanged`、`tickOnlyAdvancesNow` |
| `commit` の ok が `now' = now + 1` とする | `tickOnlyAdvancesNow` のみ |
| `tick` が `feePool' = feePool + 1` とする | `conservation`、`tickOnlyAdvancesNow` |
| `cancel` が `status != Held` を検査しない | `conservation`、`settleAtMostOnce`、`settledIffTerminal`、`holdsMonotone` |
| Q1 | `conservation`、`settleAtMostOnce`、`settledIffTerminal`、`holdsMonotone` |

## ミューテーションのアンカー（DESIGN §7.5）

定義は `examples/ledger/mutants/mutants.json` にあり、対象はすべて `examples/ledger/quint/ledger.qnt` である。各 `find` は `ledger.qnt` にちょうど 1 回だけ現れる。

| ID | find | replace | kill の根拠 |
|---|---|---|---|
| Q1 | `if (h.status != Held) unchangedWith(Rejected(HoldNotActive)) else if (now < h.expiresAt)` | `if (now < h.expiresAt)` | `quint test` の `commitThenExpireTest` の失敗（`expireThenCommitTest`、`cancelRefundsFeeTest` も失敗する）。`quint run` でも上の表の不変条件が検出する |
| Q2 | `+ FEE_DENOM - 1) / FEE_DENOM` | `) / FEE_DENOM` | `quint test` の `feeTableTest` の失敗（ほかに 5 個のテストも失敗する）。切り捨ては内部で一貫しているので、`quint run` の不変条件だけでは kill できない |
| Q3 | `unchangedWith` の `now' = now,` | `now' = if (r == Rejected(UnknownAccount)) now + 1 else now,` | `quint run` の不変条件違反（2 状態の不変条件） |
