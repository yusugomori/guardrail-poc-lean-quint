import Ledger.Spec.Statements
import Ledger.Proofs.Fee
/-! Basic rewriting lemmas about `Spec`, `outcome` and the declarative effects. -/
namespace Ledger.Proofs

open Guardrail

theorem state_ext {s t : State} (h1 : s.now = t.now) (h2 : s.feePool = t.feePool)
    (h3 : s.balances = t.balances) (h4 : s.holds = t.holds) : s = t := by
  cases s; cases t; simp_all

/-! ## Spec in two cases -/

theorem spec_ok_iff {pre : State} {op : Op} {post : State} :
    Spec pre op .ok post ↔ outcome pre op = .ok ∧ OkEffect pre op post := by
  unfold Spec; simp [eq_comm]

theorem spec_nonok_iff {pre : State} {op : Op} {r : Resp} {post : State} (hr : r ≠ .ok) :
    Spec pre op r post ↔ outcome pre op = r ∧ post = pre := by
  unfold Spec
  cases r with
  | ok => exact absurd rfl hr
  | replayed => simp [eq_comm]
  | rejected x => simp [eq_comm]

theorem spec_outcome {pre : State} {op : Op} {r : Resp} {post : State} (h : Spec pre op r post) :
    outcome pre op = r := h.1.symm

/-! ## Declarative effects as plain equations -/

theorem balancesChangedBy_iff {pre post : State} {δ : String → Int} :
    BalancesChangedBy pre post δ ↔ post.balances = pre.balances.map (fun p => (p.1, p.2 + δ p.1)) :=
  forall2_iff_map (fun p q => by rcases q with ⟨q1, q2⟩; simp)

theorem holdReplaced_iff {pre post : State} {key : String} {h' : Hold} :
    HoldReplaced pre post key h' ↔
      post.holds = pre.holds.map (fun p => (p.1, if p.1 = key then h' else p.2)) :=
  forall2_iff_map (fun p q => by rcases q with ⟨q1, q2⟩; simp)

theorem holdInserted_iff {pre post : State} {key : String} {h : Hold} :
    HoldInserted pre post key h ↔ IsInsertion pre.holds post.holds key h := Iff.rfl

/-! ## Outcome = ok, per operation -/

theorem outcome_reserve_ok {pre : State} {key src dst : String} {amount : Int} :
    outcome pre (.reserve key src dst amount) = .ok ↔
      pre.holdAt key = none ∧ 1 ≤ amount ∧ amount ≤ MAX_AMOUNT ∧ src ∈ pre.accounts ∧
      dst ∈ pre.accounts ∧ src ≠ dst ∧ amount + fee amount ≤ pre.balance src := by
  simp only [outcome]
  split
  · rename_i h hk; simp only [hk, reduceCtorEq, false_and, iff_false]; split <;> simp
  · rename_i hk
    simp only [hk, true_and]
    repeat' split
    all_goals simp_all
    all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem outcome_commit_ok {pre : State} {key : String} :
    outcome pre (.commit key) = .ok ↔ ∃ h, pre.holdAt key = some h ∧ h.status = .Held := by
  simp only [outcome]
  split
  · rename_i hk; simp [hk]
  · rename_i h hk; simp only [hk, Option.some.injEq, exists_eq_left']
    repeat' split
    all_goals simp_all

theorem outcome_cancel_ok {pre : State} {key : String} :
    outcome pre (.cancel key) = .ok ↔ ∃ h, pre.holdAt key = some h ∧ h.status = .Held := by
  simp only [outcome]
  split
  · rename_i hk; simp [hk]
  · rename_i h hk; simp only [hk, Option.some.injEq, exists_eq_left']
    repeat' split
    all_goals simp_all

theorem outcome_expire_ok {pre : State} {key : String} :
    outcome pre (.expire key) = .ok ↔
      ∃ h, pre.holdAt key = some h ∧ h.status = .Held ∧ h.expiresAt ≤ pre.now := by
  simp only [outcome]
  split
  · rename_i hk; simp [hk]
  · rename_i h hk; simp only [hk, Option.some.injEq, exists_eq_left']
    repeat' split
    all_goals simp_all <;> omega

theorem outcome_tick {pre : State} : outcome pre .tick = .ok := rfl

/-! ## OkEffect per operation -/

theorem okEffect_commit {pre post : State} {key : String} {h0 : Hold} (hk : pre.holdAt key = some h0) :
    OkEffect pre (.commit key) post ↔
      BalancesChangedBy pre post (fun x => if x = h0.dst then h0.amount else 0) ∧
      HoldReplaced pre post key { h0 with status := .Committed } ∧
      post.feePool = pre.feePool + h0.fee ∧ post.now = pre.now := by
  simp only [OkEffect, hk]

theorem okEffect_cancel {pre post : State} {key : String} {h0 : Hold} (hk : pre.holdAt key = some h0) :
    OkEffect pre (.cancel key) post ↔
      BalancesChangedBy pre post (fun x => if x = h0.src then h0.amount + h0.fee else 0) ∧
      HoldReplaced pre post key { h0 with status := .Cancelled } ∧
      post.feePool = pre.feePool ∧ post.now = pre.now := by
  simp only [OkEffect, hk]

theorem okEffect_expire {pre post : State} {key : String} {h0 : Hold} (hk : pre.holdAt key = some h0) :
    OkEffect pre (.expire key) post ↔
      BalancesChangedBy pre post (fun x => if x = h0.src then h0.amount + h0.fee else 0) ∧
      HoldReplaced pre post key { h0 with status := .Expired } ∧
      post.feePool = pre.feePool ∧ post.now = pre.now := by
  simp only [OkEffect, hk]

/-! ## How lookups change -/

theorem holdReplaced_holdAt {pre post : State} {key : String} {h' : Hold}
    (hr : HoldReplaced pre post key h') (k : String) :
    post.holdAt k = (pre.holdAt k).map (fun v => if k = key then h' else v) := by
  rw [holdReplaced_iff] at hr
  simp only [State.holdAt, hr]
  exact lookup_map_keep (fun p => if p.1 = key then h' else p.2) k pre.holds

theorem balancesChangedBy_balanceOf {pre post : State} {δ : String → Int}
    (hb : BalancesChangedBy pre post δ) (x : String) :
    post.balanceOf x = (pre.balanceOf x).map (fun b => b + δ x) := by
  rw [balancesChangedBy_iff] at hb
  simp only [State.balanceOf, hb]
  exact lookup_map_keep (fun p => p.2 + δ p.1) x pre.balances

theorem balancesChangedBy_accounts {pre post : State} {δ : String → Int}
    (hb : BalancesChangedBy pre post δ) : post.accounts = pre.accounts := by
  rw [balancesChangedBy_iff] at hb
  simp only [State.accounts, hb]
  exact keys_map_keep (fun p => p.2 + δ p.1) pre.balances

theorem holdReplaced_holdKeys {pre post : State} {key : String} {h' : Hold}
    (hr : HoldReplaced pre post key h') : post.holdKeys = pre.holdKeys := by
  rw [holdReplaced_iff] at hr
  simp only [State.holdKeys, hr]
  exact keys_map_keep _ pre.holds

/-- If the decided outcome is `replayed`, the spec allows exactly `replayed` with no change. -/
theorem spec_iff_of_replayed {pre : State} {op : Op} (h : outcome pre op = .replayed) (r : Resp)
    (post : State) : Spec pre op r post ↔ (r = .replayed ∧ post = pre) := by
  constructor
  · intro hs
    have hr : r = .replayed := (spec_outcome hs).symm.trans h
    subst hr
    exact ⟨rfl, ((spec_nonok_iff (by simp)).mp hs).2⟩
  · rintro ⟨rfl, rfl⟩
    exact (spec_nonok_iff (by simp)).mpr ⟨h, rfl⟩

end Ledger.Proofs
