import Ledger.Spec.Step
import Guardrail.Check
import Guardrail.Oracle
/-!
# Ledger — theorem statements  [HUMAN-OWNED SPEC, DESIGN §6.1]

Every claim is a `def Ledger.Stmt.X : Prop`, or `def Ledger.Stmt.X (checks …) (oracle …) : Prop`
for claims about agent-written code: such code is a **parameter** here and is instantiated in
`Ledger/Obligations.lean` (`Ledger.Stmt.X Ledger.checks`). Proofs live in `Ledger/Proofs/`
(agent-owned) and are matched against these statements in `Ledger/Obligations.lean`
(`theorem Ledger.Obligation.X_holds : Ledger.Stmt.X … := Ledger.Proofs.X`).

This file imports **only** human-owned modules (`Ledger.Spec.*`, `Guardrail.*`), so no
agent-written declaration, macro or notation is in scope while it is elaborated.
`guardrail-audit` (run by `make lean`) enforces that, that every declaration under `Ledger.Stmt`
is declared here, and that each obligation has *exactly* the type `Ledger.Stmt.X` applied to the
bound constants (`checks ↦ Ledger.checks`, `oracle ↦ Ledger.oracle`).
Reviewers only need to read this file, `Spec/Types.lean`, `Spec/Fee.lean`, `Spec/Step.lean`.
-/
namespace Ledger

/-! ## Concrete golden cases used by the checker non-vacuity statements (DESIGN §5.1.4) -/
namespace Golden

/-- `S0`: alice 100, bob 50, no holds. -/
def S0 : State := { now := 0, feePool := 0, balances := [("alice", 100), ("bob", 50)], holds := [] }

/-- g3-floor-fee-bug: Reserve 98 accepted with a floor fee of 2 (should be InsufficientFunds). -/
def g3 : Case :=
  { pre := S0
    op := .reserve "k1" "alice" "bob" 98
    resp := .ok
    post := { now := 0, feePool := 0, balances := [("alice", 0), ("bob", 50)],
              holds := [("k1", { src := "alice", dst := "bob", amount := 98, fee := 2,
                                 expiresAt := 3, status := .Held })] } }

/-- State after g4-commit: k1 (97, fee 3) committed. -/
def g4post : State :=
  { now := 0, feePool := 3, balances := [("alice", 0), ("bob", 147)],
    holds := [("k1", { src := "alice", dst := "bob", amount := 97, fee := 3,
                       expiresAt := 3, status := .Committed })] }

/-- g5-double-release: Expire of an already committed hold claimed `ok` and refunded alice. -/
def g5 : Case :=
  { pre := { g4post with now := 3 }
    op := .expire "k1"
    resp := .ok
    post := { now := 3, feePool := 3, balances := [("alice", 100), ("bob", 147)],
              holds := [("k1", { src := "alice", dst := "bob", amount := 97, fee := 3,
                                 expiresAt := 3, status := .Expired })] } }

end Golden

/-! ## Helpers for the checker-diagnostics statements (not statements themselves) -/
namespace Diag

/-- The check names of DESIGN §5.1.2. -/
def names : List String :=
  ["pre.wf", "resp.outcome", "post.unchanged", "post.balances", "post.holds", "post.feePool",
   "post.now"]

/-- The fee pool after an `ok` operation (only Commit changes it). -/
def feePoolAfter (pre : State) : Op → Int
  | .commit key =>
    match pre.holdAt key with
    | some h => pre.feePool + h.fee
    | none => pre.feePool
  | _ => pre.feePool

/-- The clock after an `ok` operation (only Tick advances it). -/
def nowAfter (pre : State) : Op → Int
  | .tick => pre.now + 1
  | _ => pre.now

/-- How an `ok` operation changes each account's balance (the `δ` of `OkEffect`; Tick: none). -/
def balanceDelta (pre : State) : Op → String → Int
  | .reserve _ src _ amount => fun x => if x = src then -(amount + fee amount) else 0
  | .commit key =>
    match pre.holdAt key with
    | some h => fun x => if x = h.dst then h.amount else 0
    | none => fun _ => 0
  | .cancel key =>
    match pre.holdAt key with
    | some h => fun x => if x = h.src then h.amount + h.fee else 0
    | none => fun _ => 0
  | .expire key =>
    match pre.holdAt key with
    | some h => fun x => if x = h.src then h.amount + h.fee else 0
    | none => fun _ => 0
  | .tick => fun _ => 0

/-- The holds after an `ok` operation, as in `OkEffect`: Reserve inserts the new `Held` hold,
Commit/Cancel/Expire replace the hold under `key` by its settled copy, Tick changes nothing. -/
def HoldsAfter (pre : State) (op : Op) (post : State) : Prop :=
  match op with
  | .reserve key src dst amount =>
    HoldInserted pre post key
      { src, dst, amount, fee := fee amount, expiresAt := pre.now + HOLD_TTL, status := .Held }
  | .commit key =>
    match pre.holdAt key with
    | some h => HoldReplaced pre post key { h with status := .Committed }
    | none => False
  | .cancel key =>
    match pre.holdAt key with
    | some h => HoldReplaced pre post key { h with status := .Cancelled }
    | none => False
  | .expire key =>
    match pre.holdAt key with
    | some h => HoldReplaced pre post key { h with status := .Expired }
    | none => False
  | .tick => post.holds = pre.holds

end Diag

namespace Stmt

/-! ## Fee (§4.2) -/

def FeePositive : Prop := ∀ a : Int, 1 ≤ a → a ≤ MAX_AMOUNT → 1 ≤ fee a

def FeeBoundedByCap : Prop := ∀ a : Int, fee a ≤ FEE_CAP

def FeeMonotone : Prop := ∀ a b : Int, 1 ≤ a → a ≤ b → fee a ≤ fee b

def FeeSubadditive : Prop := ∀ a b : Int, 1 ≤ a → 1 ≤ b → fee (a + b) ≤ fee a + fee b

/-- Splitting a transfer into any non-empty list of positive parts never lowers the total fee. -/
def FeeSplitNoEvasion : Prop :=
  ∀ ps : List Int, ps ≠ [] → (∀ p ∈ ps, 1 ≤ p) → fee ps.sum ≤ (ps.map fee).sum

/-- Below the cap, `fee a` is exactly the ceiling of `a * BPS / DENOM`. -/
def FeeIsCeilBelowCap : Prop :=
  ∀ a : Int, fee a < FEE_CAP →
    a * FEE_BPS ≤ fee a * FEE_DENOM ∧ (fee a - 1) * FEE_DENOM < a * FEE_BPS

/-- The boundary table of §4.2. -/
def FeeTable : Prop :=
  fee 1 = 1 ∧ fee 33 = 1 ∧ fee 34 = 2 ∧ fee 66 = 2 ∧ fee 67 = 3 ∧ fee 100 = 3 ∧
  fee 101 = 4 ∧ fee 133 = 4 ∧ fee 134 = 5 ∧ fee MAX_AMOUNT = 5

/-! ## Step (§4.4) -/

def SpecDeterministic : Prop :=
  ∀ pre op r₁ p₁ r₂ p₂, Spec pre op r₁ p₁ → Spec pre op r₂ p₂ → r₁ = r₂ ∧ p₁ = p₂

/-- The spec is never unsatisfiable on a well-formed pre-state. -/
def SpecTotal : Prop := ∀ pre op, WF pre → ∃ r post, Spec pre op r post

def WFPreserved : Prop := ∀ pre op r post, WF pre → Spec pre op r post → WF post

def Conservation : Prop := ∀ pre op r post, WF pre → Spec pre op r post → total post = total pre

def NoOverdraft : Prop :=
  ∀ pre op r post, WF pre → Spec pre op r post → ∀ p ∈ post.balances, 0 ≤ p.2

def NonOkUnchanged : Prop := ∀ pre op r post, Spec pre op r post → r ≠ .ok → post = pre

/-! ### Each rejection reason is returned exactly when its row is the first match (§4.4) -/

def Reject_KeyConflict_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .KeyConflict) post ↔
    post = pre ∧ ∃ key src dst amount, op = .reserve key src dst amount ∧
      ∃ h, pre.holdAt key = some h ∧ ¬ (h.src = src ∧ h.dst = dst ∧ h.amount = amount)

def Reject_InvalidAmount_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .InvalidAmount) post ↔
    post = pre ∧ ∃ key src dst amount, op = .reserve key src dst amount ∧
      pre.holdAt key = none ∧ (amount < 1 ∨ MAX_AMOUNT < amount)

def Reject_UnknownAccount_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .UnknownAccount) post ↔
    post = pre ∧ ∃ key src dst amount, op = .reserve key src dst amount ∧
      pre.holdAt key = none ∧ 1 ≤ amount ∧ amount ≤ MAX_AMOUNT ∧
      (src ∉ pre.accounts ∨ dst ∉ pre.accounts)

def Reject_SameAccount_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .SameAccount) post ↔
    post = pre ∧ ∃ key src dst amount, op = .reserve key src dst amount ∧
      pre.holdAt key = none ∧ 1 ≤ amount ∧ amount ≤ MAX_AMOUNT ∧
      src ∈ pre.accounts ∧ dst ∈ pre.accounts ∧ src = dst

def Reject_InsufficientFunds_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .InsufficientFunds) post ↔
    post = pre ∧ ∃ key src dst amount, op = .reserve key src dst amount ∧
      pre.holdAt key = none ∧ 1 ≤ amount ∧ amount ≤ MAX_AMOUNT ∧
      src ∈ pre.accounts ∧ dst ∈ pre.accounts ∧ src ≠ dst ∧
      pre.balance src < amount + fee amount

def Reject_UnknownKey_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .UnknownKey) post ↔
    post = pre ∧ ∃ key, (op = .commit key ∨ op = .cancel key ∨ op = .expire key) ∧
      pre.holdAt key = none

def Reject_HoldNotActive_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .HoldNotActive) post ↔
    post = pre ∧ ∃ key, (op = .commit key ∨ op = .cancel key ∨ op = .expire key) ∧
      ∃ h, pre.holdAt key = some h ∧ h.status ≠ .Held ∧
        (op = .commit key → h.status ≠ .Committed) ∧   -- re-Commit of Committed is `replayed`
        (op = .cancel key → h.status ≠ .Cancelled)      -- re-Cancel of Cancelled is `replayed`

def Reject_NotYetExpired_Exact : Prop :=
  ∀ pre op post, Spec pre op (.rejected .NotYetExpired) post ↔
    post = pre ∧ ∃ key, op = .expire key ∧
      ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧ pre.now < h.expiresAt

/-! ### Effects and hold life-cycle -/

/-- A successful Reserve debits exactly `amount + fee amount` from `src` (nobody else), creates a
`Held` hold expiring at `now + HOLD_TTL` under `key`, and leaves all other holds, the fee pool
and the clock unchanged. -/
def ReserveOkEffect : Prop :=
  ∀ pre key src dst amount post, Spec pre (.reserve key src dst amount) .ok post →
    post.accounts = pre.accounts ∧
    (∀ x, post.balanceOf x = (pre.balanceOf x).map
        (fun b => if x = src then b - (amount + fee amount) else b)) ∧
    post.holdAt key = some { src, dst, amount, fee := fee amount,
                             expiresAt := pre.now + HOLD_TTL, status := .Held } ∧
    (∀ k, k ≠ key → post.holdAt k = pre.holdAt k) ∧
    post.feePool = pre.feePool ∧ post.now = pre.now

/-- A successful Commit of the hold `h` under `key` (which was `Held`) pays `h.amount` to `h.dst`
(no other balance changes), moves `h.fee` into the fee pool, marks the hold `Committed`, and
changes nothing else (same accounts, same hold keys, other holds, clock). -/
def CommitOkEffect : Prop :=
  ∀ pre key post, Spec pre (.commit key) .ok post →
    ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧
      post.accounts = pre.accounts ∧
      (∀ x, post.balanceOf x = (pre.balanceOf x).map (fun b => if x = h.dst then b + h.amount else b)) ∧
      post.holdKeys = pre.holdKeys ∧
      post.holdAt key = some { h with status := .Committed } ∧
      (∀ k, k ≠ key → post.holdAt k = pre.holdAt k) ∧
      post.feePool = pre.feePool + h.fee ∧ post.now = pre.now

/-- A successful Cancel refunds `h.amount + h.fee` to `h.src` (fee included; no other balance
changes), marks the hold `Cancelled`, and changes nothing else (fee pool, clock included). -/
def CancelOkEffect : Prop :=
  ∀ pre key post, Spec pre (.cancel key) .ok post →
    ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧
      post.accounts = pre.accounts ∧
      (∀ x, post.balanceOf x =
        (pre.balanceOf x).map (fun b => if x = h.src then b + (h.amount + h.fee) else b)) ∧
      post.holdKeys = pre.holdKeys ∧
      post.holdAt key = some { h with status := .Cancelled } ∧
      (∀ k, k ≠ key → post.holdAt k = pre.holdAt k) ∧
      post.feePool = pre.feePool ∧ post.now = pre.now

/-- A successful Expire refunds `h.amount + h.fee` to `h.src` (no other balance changes), marks
the hold `Expired`, and changes nothing else (fee pool, clock included). -/
def ExpireOkEffect : Prop :=
  ∀ pre key post, Spec pre (.expire key) .ok post →
    ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧
      post.accounts = pre.accounts ∧
      (∀ x, post.balanceOf x =
        (pre.balanceOf x).map (fun b => if x = h.src then b + (h.amount + h.fee) else b)) ∧
      post.holdKeys = pre.holdKeys ∧
      post.holdAt key = some { h with status := .Expired } ∧
      (∀ k, k ≠ key → post.holdAt k = pre.holdAt k) ∧
      post.feePool = pre.feePool ∧ post.now = pre.now

/-- Tick always succeeds and only advances the clock by one. -/
def TickEffect : Prop :=
  ∀ pre r post, Spec pre .tick r post ↔ r = .ok ∧ post = { pre with now := pre.now + 1 }

/-- `replayed` is returned exactly for a Reserve whose key exists with the same parameters (any
status), a re-Commit of a `Committed` hold, or a re-Cancel of a `Cancelled` hold; nothing changes. -/
def Replayed_Exact : Prop :=
  ∀ pre op post, Spec pre op .replayed post ↔
    post = pre ∧
    ((∃ key src dst amount h, op = .reserve key src dst amount ∧ pre.holdAt key = some h ∧
        h.src = src ∧ h.dst = dst ∧ h.amount = amount) ∨
     (∃ key h, op = .commit key ∧ pre.holdAt key = some h ∧ h.status = .Committed) ∨
     (∃ key h, op = .cancel key ∧ pre.holdAt key = some h ∧ h.status = .Cancelled))

/-- Commit has no deadline (DESIGN §10.3): a `Held` hold can be committed after `expiresAt`. -/
def CommitAllowedAfterDeadline : Prop :=
  ∀ pre key h, WF pre → pre.holdAt key = some h → h.status = .Held → h.expiresAt ≤ pre.now →
    ∃ post, Spec pre (.commit key) .ok post

/-- A hold in a terminal status is never changed by any operation. -/
def TerminalAbsorbing : Prop :=
  ∀ pre op r post k h, Spec pre op r post → pre.holdAt k = some h → h.status ≠ .Held →
    post.holdAt k = some h

/-- A hold's status changes only from `Held`, only by an `ok` Commit/Cancel/Expire of that key,
and to the matching terminal status. -/
def SettleOnlyFromHeld : Prop :=
  ∀ pre op r post k h h', Spec pre op r post → pre.holdAt k = some h → post.holdAt k = some h' →
    h'.status ≠ h.status →
    h.status = .Held ∧ r = .ok ∧
    (op = .commit k ∧ h'.status = .Committed ∨
     op = .cancel k ∧ h'.status = .Cancelled ∨
     op = .expire k ∧ h'.status = .Expired)

/-- Holds are never deleted. -/
def HoldsNeverDeleted : Prop :=
  ∀ pre op r post k, Spec pre op r post → (pre.holdAt k).isSome → (post.holdAt k).isSome

/-- Re-sending a Reserve that succeeded yields exactly `replayed` with no state change. -/
def ReserveIdempotent : Prop :=
  ∀ pre key src dst amount mid, Spec pre (.reserve key src dst amount) .ok mid →
    ∀ r post, Spec mid (.reserve key src dst amount) r post ↔ (r = .replayed ∧ post = mid)

def CommitIdempotent : Prop :=
  ∀ pre key mid, Spec pre (.commit key) .ok mid →
    ∀ r post, Spec mid (.commit key) r post ↔ (r = .replayed ∧ post = mid)

def CancelIdempotent : Prop :=
  ∀ pre key mid, Spec pre (.cancel key) .ok mid →
    ∀ r post, Spec mid (.cancel key) r post ↔ (r = .replayed ∧ post = mid)

/-- A successful Expire only releases a `Held` hold whose deadline has passed. -/
def ExpireRespectsDeadline : Prop :=
  ∀ pre key post, Spec pre (.expire key) .ok post →
    ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧ h.expiresAt ≤ pre.now

/-! ## Checker (m3tech `checkSpec_iff`)

The checker and the oracle are agent-written; they are parameters here. Obligations instantiate
them with `Ledger.checks` / `Ledger.oracle` (checked exactly by `guardrail-audit --bind`). -/

def ChecksSoundComplete (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, Guardrail.failures (checks c) = [] ↔ WF c.pre ∧ Spec c.pre c.op c.resp c.post

/-- The oracle executable reports exactly the failed checks of the proven checker. -/
def OracleUsesChecks (checks : Case → Guardrail.Checks) (oracle : Guardrail.Oracle Case) : Prop :=
  ∀ c : Case, oracle.check c = Guardrail.failures (checks c)

/-- The oracle's JSON decoder (`dec`, the `FromJson Case` instance the executable uses) is a left
inverse of the reference encoder (`enc`): it reproduces **every** field of every case, so it cannot
rewrite, drop or "normalise" anything (e.g. a hold's `expiresAt`) before the checks see it. -/
def DecodeRoundTrip (dec : Lean.FromJson Case) (enc : Case → Lean.Json) : Prop :=
  ∀ c : Case, dec.fromJson? (enc c) = .ok c

/-! ### Diagnostics: each failure name means what DESIGN §5.1.2 says -/

/-- Only the check names of §5.1.2 are reported. -/
def CheckNamesKnown (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, ∀ n ∈ Guardrail.failures (checks c), n ∈ Diag.names

/-- `pre.wf` is reported iff the pre-state is not well-formed (a harness bug). -/
def CheckPreWF (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "pre.wf" ∈ Guardrail.failures (checks c) ↔ ¬ WF c.pre

/-- `resp.outcome` is reported iff the response (outcome and reason) is not the decided one. -/
def CheckRespOutcome (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "resp.outcome" ∈ Guardrail.failures (checks c) ↔ c.resp ≠ outcome c.pre c.op

/-- `post.unchanged` is reported iff the decided outcome is not `ok` but the state changed. -/
def CheckPostUnchanged (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "post.unchanged" ∈ Guardrail.failures (checks c) ↔
    outcome c.pre c.op ≠ .ok ∧ c.post ≠ c.pre

/-- `post.balances` is reported iff the decided outcome is `ok` and some balance is wrong. -/
def CheckPostBalances (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "post.balances" ∈ Guardrail.failures (checks c) ↔
    outcome c.pre c.op = .ok ∧ ¬ BalancesChangedBy c.pre c.post (Diag.balanceDelta c.pre c.op)

/-- `post.holds` is reported iff the decided outcome is `ok` and the holds are wrong. -/
def CheckPostHolds (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "post.holds" ∈ Guardrail.failures (checks c) ↔
    outcome c.pre c.op = .ok ∧ ¬ Diag.HoldsAfter c.pre c.op c.post

/-- `post.feePool` is reported iff the decided outcome is `ok` and the fee pool is wrong. -/
def CheckPostFeePool (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "post.feePool" ∈ Guardrail.failures (checks c) ↔
    outcome c.pre c.op = .ok ∧ c.post.feePool ≠ Diag.feePoolAfter c.pre c.op

/-- `post.now` is reported iff the decided outcome is `ok` and the clock is wrong. -/
def CheckPostNow (checks : Case → Guardrail.Checks) : Prop :=
  ∀ c : Case, "post.now" ∈ Guardrail.failures (checks c) ↔
    outcome c.pre c.op = .ok ∧ c.post.now ≠ Diag.nowAfter c.pre c.op

/-! ## Non-vacuity witnesses -/

/-- Every operation kind can succeed from some well-formed state. -/
def WitnessOutcomes : Prop :=
  (∃ pre key src dst amount post, WF pre ∧ Spec pre (.reserve key src dst amount) .ok post) ∧
  (∃ pre key post, WF pre ∧ Spec pre (.commit key) .ok post) ∧
  (∃ pre key post, WF pre ∧ Spec pre (.cancel key) .ok post) ∧
  (∃ pre key post, WF pre ∧ Spec pre (.expire key) .ok post) ∧
  (∃ pre post, WF pre ∧ Spec pre .tick .ok post) ∧
  (∃ pre op post, WF pre ∧ Spec pre op .replayed post)

def WitnessEachReason : Prop :=
  ∀ r : Reason, ∃ pre op post, WF pre ∧ Spec pre op (.rejected r) post

def WitnessFeeCapAndBelow : Prop :=
  (∃ a, 1 ≤ a ∧ a ≤ MAX_AMOUNT ∧ fee a = FEE_CAP) ∧
  (∃ a, 1 ≤ a ∧ a ≤ MAX_AMOUNT ∧ fee a < FEE_CAP)

/-- g3: the checker flags a floor-rounded fee, including `resp.outcome`. -/
def CheckerRejectsFloorFee (checks : Case → Guardrail.Checks) : Prop :=
  "resp.outcome" ∈ Guardrail.failures (checks Golden.g3)

/-- g5: the checker flags a second release (Expire after Commit). -/
def CheckerRejectsDoubleRelease (checks : Case → Guardrail.Checks) : Prop :=
  Guardrail.failures (checks Golden.g5) ≠ []

end Stmt
end Ledger
