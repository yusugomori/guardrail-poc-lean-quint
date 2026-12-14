import Ledger.Proofs.Basic
/-! `Reject_<Reason>_Exact`, `NonOkUnchanged`. -/
namespace Ledger.Proofs

/-! ## Existentials over the operation's parameters -/

theorem ex_reserve {op : Op} {P : String → String → String → Int → Prop} :
    (∃ key src dst amount, op = .reserve key src dst amount ∧ P key src dst amount) ↔
      (match op with
       | .reserve k s d a => P k s d a
       | _ => False) := by
  constructor
  · rintro ⟨_, _, _, _, rfl, hp⟩; exact hp
  · cases op with
    | reserve k s d a => intro hp; exact ⟨_, _, _, _, rfl, hp⟩
    | _ => intro h; exact h.elim

theorem ex_settle {op : Op} {P : String → Prop} :
    (∃ key, (op = .commit key ∨ op = .cancel key ∨ op = .expire key) ∧ P key) ↔
      (match op with
       | .commit k | .cancel k | .expire k => P k
       | _ => False) := by
  constructor
  · rintro ⟨_, (rfl | rfl | rfl), hp⟩ <;> exact hp
  · cases op with
    | commit k => intro hp; exact ⟨_, .inl rfl, hp⟩
    | cancel k => intro hp; exact ⟨_, .inr (.inl rfl), hp⟩
    | expire k => intro hp; exact ⟨_, .inr (.inr rfl), hp⟩
    | _ => intro h; exact h.elim

theorem ex_expire {op : Op} {P : String → Prop} :
    (∃ key, op = .expire key ∧ P key) ↔
      (match op with
       | .expire k => P k
       | _ => False) := by
  constructor
  · rintro ⟨_, rfl, hp⟩; exact hp
  · cases op with
    | expire k => intro hp; exact ⟨_, rfl, hp⟩
    | _ => intro h; exact h.elim

/-- Reduce a `Reject_*_Exact` goal to a statement about `outcome`. -/
theorem reject_iff_of {pre : State} {op : Op} {x : Reason} {C : Prop}
    (h : outcome pre op = .rejected x ↔ C) : ∀ post, Spec pre op (.rejected x) post ↔ post = pre ∧ C := by
  intro post
  rw [spec_nonok_iff (by simp), h, and_comm]

theorem NonOkUnchanged : Stmt.NonOkUnchanged := by
  intro pre op r post h hr
  exact ((spec_nonok_iff hr).mp h).2

theorem Reject_KeyConflict_Exact : Stmt.Reject_KeyConflict_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_reserve]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_InvalidAmount_Exact : Stmt.Reject_InvalidAmount_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_reserve]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_UnknownAccount_Exact : Stmt.Reject_UnknownAccount_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_reserve]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_SameAccount_Exact : Stmt.Reject_SameAccount_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_reserve]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_InsufficientFunds_Exact : Stmt.Reject_InsufficientFunds_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_reserve]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_UnknownKey_Exact : Stmt.Reject_UnknownKey_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_settle]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_HoldNotActive_Exact : Stmt.Reject_HoldNotActive_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_settle]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

theorem Reject_NotYetExpired_Exact : Stmt.Reject_NotYetExpired_Exact := by
  intro pre op
  apply reject_iff_of
  rw [ex_expire]
  -- (no `macro`: agent-owned files may not extend the syntax, see lib/scripts/lean-forbidden.sh)
  cases op <;> simp only [outcome] <;> (repeat' split) <;> simp_all
  all_goals (intros; rcases ‹_ ∨ _› with h | h <;> first | omega | simp_all)

end Ledger.Proofs
