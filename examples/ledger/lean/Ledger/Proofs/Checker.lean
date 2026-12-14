import Ledger.Proofs.Basic
import Ledger.Check
/-! `ChecksSoundComplete`: the named Boolean checker decides exactly `WF pre ∧ Spec`. -/
namespace Ledger.Proofs

open Guardrail

theorem holdWFB_iff (s : State) (h : Hold) : holdWFB s h = true ↔ HoldWF s h := by
  simp [holdWFB, HoldWF, and_assoc]

theorem wfB_iff (s : State) : wfB s = true ↔ WF s := by
  simp [wfB, WF, holdWFB_iff, and_assoc]

theorem allTrue_cons {n : String} {b : Bool} {cs : Checks} :
    (∀ c ∈ (n, b) :: cs, c.2 = true) ↔ b = true ∧ ∀ c ∈ cs, c.2 = true := by
  simp

theorem settleChecks_iff {pre post : State} {key : String} {h' : Hold} {δ : String → Int} {F : Int} :
    (∀ c ∈ settleChecks pre post key h' δ F, c.2 = true) ↔
      BalancesChangedBy pre post δ ∧ HoldReplaced pre post key h' ∧
      post.feePool = F ∧ post.now = pre.now := by
  simp [settleChecks, balancesChangedByB, holdReplacedB, balancesChangedBy_iff, holdReplaced_iff]

theorem effectChecks_iff (pre : State) (op : Op) (post : State) :
    (∀ c ∈ effectChecks pre op post, c.2 = true) ↔ OkEffect pre op post := by
  cases op with
  | reserve key src dst amount =>
    simp [effectChecks, OkEffect, balancesChangedByB, balancesChangedBy_iff, holdInsertedB,
      isInsertionB_iff, holdInserted_iff]
  | commit key =>
    cases hk : pre.holdAt key with
    | none => simp [effectChecks, OkEffect, hk]
    | some h0 => simp only [effectChecks, hk, settleChecks_iff, okEffect_commit hk]
  | cancel key =>
    cases hk : pre.holdAt key with
    | none => simp [effectChecks, OkEffect, hk]
    | some h0 => simp only [effectChecks, hk, settleChecks_iff, okEffect_cancel hk]
  | expire key =>
    cases hk : pre.holdAt key with
    | none => simp [effectChecks, OkEffect, hk]
    | some h0 => simp only [effectChecks, hk, settleChecks_iff, okEffect_expire hk]
  | tick =>
    simp [effectChecks, OkEffect]

theorem ChecksSoundComplete : Stmt.ChecksSoundComplete checks := by
  intro c
  rcases c with ⟨pre, op, r, post⟩
  rw [failures_eq_nil_iff]
  simp only [checks, List.cons_append, allTrue_cons, wfB_iff, decide_eq_true_eq]
  unfold Spec
  constructor
  · rintro ⟨hwf, rfl, hrest⟩
    refine ⟨hwf, rfl, ?_⟩
    cases ho : outcome pre op with
    | ok => rw [ho] at hrest; exact (effectChecks_iff pre op post).mp hrest
    | replayed => rw [ho] at hrest; simpa using hrest
    | rejected x => rw [ho] at hrest; simpa using hrest
  · rintro ⟨hwf, rfl, hrest⟩
    refine ⟨hwf, rfl, ?_⟩
    cases ho : outcome pre op with
    | ok => rw [ho] at hrest; exact (effectChecks_iff pre op post).mpr hrest
    | replayed => rw [ho] at hrest; simpa using hrest
    | rejected x => rw [ho] at hrest; simpa using hrest

end Ledger.Proofs
