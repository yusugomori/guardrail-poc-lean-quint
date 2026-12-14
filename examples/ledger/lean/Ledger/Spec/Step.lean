import Ledger.Spec.Fee
/-!
# Ledger — one-step specification  [HUMAN-OWNED SPEC, DESIGN §4.3 / §4.4]

* `WF s`       — well-formedness (incl. canonical form of the maps).
* `total s`    — the conserved quantity.
* `outcome`    — the response, as the first matching row of the §4.4 decision table
                 (an if-chain over the *pre*-state only).
* `OkEffect`   — what a successful operation changes, stated declaratively
                 ("which account changes by how much", "which hold is inserted/replaced").
* `Spec pre op r post` — `r` is the decided response; if it is `ok`, `post` is related to `pre`
                 by `OkEffect`, otherwise `post = pre` (nothing changes, not even `now`).
-/
namespace Ledger

open Guardrail (Forall2 sortedStrict)

/-! ## Well-formedness (§4.3) -/

/-- A hold is well-formed w.r.t. the accounts of `s`. -/
def HoldWF (s : State) (h : Hold) : Prop :=
  h.src ∈ s.accounts ∧ h.dst ∈ s.accounts ∧ h.src ≠ h.dst ∧
  1 ≤ h.amount ∧ h.amount ≤ MAX_AMOUNT ∧ h.fee = fee h.amount

/-- Well-formed, canonical state: account ids and hold keys strictly ascending (hence no
duplicates), all balances `≥ 0`, `feePool ≥ 0`, every hold well-formed, `now ≥ 0`. -/
def WF (s : State) : Prop :=
  sortedStrict s.accounts = true ∧
  sortedStrict s.holdKeys = true ∧
  (∀ p ∈ s.balances, 0 ≤ p.2) ∧
  0 ≤ s.feePool ∧
  (∀ p ∈ s.holds, HoldWF s p.2) ∧
  0 ≤ s.now

/-! ## Conserved total (§4.3) -/

/-- Funds a hold still keeps out of circulation: `amount + fee` while `Held`, else nothing. -/
def heldFunds (h : Hold) : Int := if h.status = .Held then h.amount + h.fee else 0

/-- `Σ balances + Σ_{status = Held} (amount + fee) + feePool`. -/
def total (s : State) : Int :=
  (s.balances.map (·.2)).sum + (s.holds.map (fun p => heldFunds p.2)).sum + s.feePool

/-! ## Decision table (§4.4): first matching row wins -/

def outcome (pre : State) : Op → Resp
  | .reserve key src dst amount =>
    match pre.holdAt key with
    | some h =>
      if h.src = src ∧ h.dst = dst ∧ h.amount = amount then .replayed   -- any status
      else .rejected .KeyConflict
    | none =>
      if amount < 1 ∨ MAX_AMOUNT < amount then .rejected .InvalidAmount
      else if src ∉ pre.accounts ∨ dst ∉ pre.accounts then .rejected .UnknownAccount
      else if src = dst then .rejected .SameAccount
      else if pre.balance src < amount + fee amount then .rejected .InsufficientFunds
      else .ok
  | .commit key =>
    match pre.holdAt key with
    | none => .rejected .UnknownKey
    | some h =>
      if h.status = .Committed then .replayed
      else if h.status ≠ .Held then .rejected .HoldNotActive
      else .ok
  | .cancel key =>
    match pre.holdAt key with
    | none => .rejected .UnknownKey
    | some h =>
      if h.status = .Cancelled then .replayed
      else if h.status ≠ .Held then .rejected .HoldNotActive
      else .ok
  | .expire key =>
    match pre.holdAt key with
    | none => .rejected .UnknownKey
    | some h =>
      if h.status ≠ .Held then .rejected .HoldNotActive
      else if pre.now < h.expiresAt then .rejected .NotYetExpired
      else .ok
  | .tick => .ok

/-! ## Declarative effects of a successful operation -/

/-- `post` has the same accounts as `pre`, in the same order, and the balance of every account
`x` changed by exactly `δ x`. -/
def BalancesChangedBy (pre post : State) (δ : String → Int) : Prop :=
  Forall2 (fun (p q : String × Int) => q.1 = p.1 ∧ q.2 = p.2 + δ p.1) pre.balances post.balances

/-- `post` has the same hold keys as `pre`, in the same order; the hold under `key` is now `h'`,
every other hold is unchanged. -/
def HoldReplaced (pre post : State) (key : String) (h' : Hold) : Prop :=
  Forall2 (fun (p q : String × Hold) => q.1 = p.1 ∧ q.2 = if p.1 = key then h' else p.2)
    pre.holds post.holds

/-- `post.holds` is `pre.holds` with `(key, h)` inserted at its sorted position: every key before
it is `< key`, every key after it is `> key`, nothing else changes. -/
def HoldInserted (pre post : State) (key : String) (h : Hold) : Prop :=
  ∃ before after, pre.holds = before ++ after ∧ post.holds = before ++ (key, h) :: after ∧
    (∀ x ∈ before, x.1 < key) ∧ (∀ x ∈ after, key < x.1)

/-- What an `ok` operation does. -/
def OkEffect (pre : State) : Op → State → Prop
  | .reserve key src dst amount, post =>
      -- src pays amount + fee into a new Held hold; nobody else changes
      BalancesChangedBy pre post (fun x => if x = src then -(amount + fee amount) else 0) ∧
      HoldInserted pre post key
        { src, dst, amount, fee := fee amount, expiresAt := pre.now + HOLD_TTL, status := .Held } ∧
      post.feePool = pre.feePool ∧
      post.now = pre.now
  | .commit key, post =>
      match pre.holdAt key with
      | none => False
      | some h =>
        -- dst receives amount, the pool receives fee, the hold becomes Committed
        BalancesChangedBy pre post (fun x => if x = h.dst then h.amount else 0) ∧
        HoldReplaced pre post key { h with status := .Committed } ∧
        post.feePool = pre.feePool + h.fee ∧
        post.now = pre.now
  | .cancel key, post =>
      match pre.holdAt key with
      | none => False
      | some h =>
        -- src is refunded amount + fee (fee included), the hold becomes Cancelled
        BalancesChangedBy pre post (fun x => if x = h.src then h.amount + h.fee else 0) ∧
        HoldReplaced pre post key { h with status := .Cancelled } ∧
        post.feePool = pre.feePool ∧
        post.now = pre.now
  | .expire key, post =>
      match pre.holdAt key with
      | none => False
      | some h =>
        -- src is refunded amount + fee, the hold becomes Expired
        BalancesChangedBy pre post (fun x => if x = h.src then h.amount + h.fee else 0) ∧
        HoldReplaced pre post key { h with status := .Expired } ∧
        post.feePool = pre.feePool ∧
        post.now = pre.now
  | .tick, post =>
      post.balances = pre.balances ∧ post.holds = pre.holds ∧
      post.feePool = pre.feePool ∧ post.now = pre.now + 1

/-! ## The step relation -/

/-- `(pre, op) ↦ (r, post)` is allowed iff `r` is the decided response and either `r = ok` and
`post` is the declared effect, or `r ≠ ok` and the state is completely unchanged. -/
def Spec (pre : State) (op : Op) (r : Resp) (post : State) : Prop :=
  r = outcome pre op ∧
  match r with
  | .ok => OkEffect pre op post
  | _ => post = pre

end Ledger
