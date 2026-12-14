import Ledger.Proofs.Basic
/-! Determinism, effects, hold life-cycle and idempotency. -/
namespace Ledger.Proofs

open Guardrail

/-! ## Determinism -/

theorem settle_unique {pre p₁ p₂ : State} {δ : String → Int} {key : String} {h' : Hold} {F : Int}
    (b₁ : BalancesChangedBy pre p₁ δ) (r₁ : HoldReplaced pre p₁ key h') (f₁ : p₁.feePool = F)
    (n₁ : p₁.now = pre.now)
    (b₂ : BalancesChangedBy pre p₂ δ) (r₂ : HoldReplaced pre p₂ key h') (f₂ : p₂.feePool = F)
    (n₂ : p₂.now = pre.now) : p₁ = p₂ := by
  rw [balancesChangedBy_iff] at b₁ b₂
  rw [holdReplaced_iff] at r₁ r₂
  exact state_ext (n₁.trans n₂.symm) (f₁.trans f₂.symm) (b₁.trans b₂.symm) (r₁.trans r₂.symm)

theorem okEffect_unique {pre p₁ p₂ : State} {op : Op} (h₁ : OkEffect pre op p₁)
    (h₂ : OkEffect pre op p₂) : p₁ = p₂ := by
  cases op with
  | reserve key src dst amount =>
    obtain ⟨b₁, i₁, f₁, n₁⟩ := h₁
    obtain ⟨b₂, i₂, f₂, n₂⟩ := h₂
    rw [balancesChangedBy_iff] at b₁ b₂
    exact state_ext (n₁.trans n₂.symm) (f₁.trans f₂.symm) (b₁.trans b₂.symm)
      (IsInsertion.unique i₁ i₂)
  | commit key =>
    cases hk : pre.holdAt key with
    | none => simp [OkEffect, hk] at h₁
    | some h0 =>
      obtain ⟨b₁, r₁, f₁, n₁⟩ := (okEffect_commit hk).mp h₁
      obtain ⟨b₂, r₂, f₂, n₂⟩ := (okEffect_commit hk).mp h₂
      exact settle_unique b₁ r₁ f₁ n₁ b₂ r₂ f₂ n₂
  | cancel key =>
    cases hk : pre.holdAt key with
    | none => simp [OkEffect, hk] at h₁
    | some h0 =>
      obtain ⟨b₁, r₁, f₁, n₁⟩ := (okEffect_cancel hk).mp h₁
      obtain ⟨b₂, r₂, f₂, n₂⟩ := (okEffect_cancel hk).mp h₂
      exact settle_unique b₁ r₁ f₁ n₁ b₂ r₂ f₂ n₂
  | expire key =>
    cases hk : pre.holdAt key with
    | none => simp [OkEffect, hk] at h₁
    | some h0 =>
      obtain ⟨b₁, r₁, f₁, n₁⟩ := (okEffect_expire hk).mp h₁
      obtain ⟨b₂, r₂, f₂, n₂⟩ := (okEffect_expire hk).mp h₂
      exact settle_unique b₁ r₁ f₁ n₁ b₂ r₂ f₂ n₂
  | tick =>
    obtain ⟨b₁, h₁', f₁, n₁⟩ := h₁
    obtain ⟨b₂, h₂', f₂, n₂⟩ := h₂
    exact state_ext (n₁.trans n₂.symm) (f₁.trans f₂.symm) (b₁.trans b₂.symm) (h₁'.trans h₂'.symm)

theorem SpecDeterministic : Stmt.SpecDeterministic := by
  intro pre op r₁ p₁ r₂ p₂ h₁ h₂
  have hr : r₁ = r₂ := (spec_outcome h₁).symm.trans (spec_outcome h₂)
  subst hr
  refine ⟨rfl, ?_⟩
  by_cases hok : r₁ = .ok
  · subst hok
    exact okEffect_unique (spec_ok_iff.mp h₁).2 (spec_ok_iff.mp h₂).2
  · rw [((spec_nonok_iff hok).mp h₁).2, ((spec_nonok_iff hok).mp h₂).2]

/-! ## Reserve effect -/

theorem ReserveOkEffect : Stmt.ReserveOkEffect := by
  intro pre key src dst amount post h
  obtain ⟨_, hb, hi, hf, hn⟩ := spec_ok_iff.mp h
  refine ⟨balancesChangedBy_accounts hb, fun x => ?_, IsInsertion.lookup_self hi,
    fun k hk => IsInsertion.lookup_ne hi hk, hf, hn⟩
  rw [balancesChangedBy_balanceOf hb]
  cases pre.balanceOf x <;> simp
  split <;> omega

/-! ## Hold life-cycle -/

/-- The only ways `holdAt k` can change in one step. -/
theorem spec_holdAt {pre post : State} {op : Op} {r : Resp} (h : Spec pre op r post) (k : String) :
    post.holdAt k = pre.holdAt k ∨
    (r = .ok ∧ pre.holdAt k = none ∧ ∃ src dst amount, op = .reserve k src dst amount ∧
      post.holdAt k = some { src, dst, amount, fee := fee amount,
                             expiresAt := pre.now + HOLD_TTL, status := .Held }) ∨
    (r = .ok ∧ ∃ h0, pre.holdAt k = some h0 ∧ h0.status = .Held ∧
      (op = .commit k ∧ post.holdAt k = some { h0 with status := .Committed } ∨
       op = .cancel k ∧ post.holdAt k = some { h0 with status := .Cancelled } ∨
       op = .expire k ∧ post.holdAt k = some { h0 with status := .Expired })) := by
  by_cases hok : r = .ok
  · subst hok
    obtain ⟨ho, he⟩ := spec_ok_iff.mp h
    cases op with
    | reserve key src dst amount =>
      obtain ⟨_, hi, _, _⟩ := he
      by_cases hkk : k = key
      · subst hkk
        exact .inr (.inl ⟨rfl, (outcome_reserve_ok.mp ho).1, src, dst, amount, rfl,
          IsInsertion.lookup_self hi⟩)
      · exact .inl (IsInsertion.lookup_ne hi hkk)
    | commit key =>
      obtain ⟨h0, hk0, hs0⟩ := outcome_commit_ok.mp ho
      obtain ⟨_, hr, _, _⟩ := (okEffect_commit hk0).mp he
      rw [holdReplaced_holdAt hr k]
      by_cases hkk : k = key
      · subst hkk; exact .inr (.inr ⟨rfl, h0, hk0, hs0, .inl ⟨rfl, by simp [hk0]⟩⟩)
      · left; cases pre.holdAt k <;> simp [hkk]
    | cancel key =>
      obtain ⟨h0, hk0, hs0⟩ := outcome_cancel_ok.mp ho
      obtain ⟨_, hr, _, _⟩ := (okEffect_cancel hk0).mp he
      rw [holdReplaced_holdAt hr k]
      by_cases hkk : k = key
      · subst hkk; exact .inr (.inr ⟨rfl, h0, hk0, hs0, .inr (.inl ⟨rfl, by simp [hk0]⟩)⟩)
      · left; cases pre.holdAt k <;> simp [hkk]
    | expire key =>
      obtain ⟨h0, hk0, hs0, _⟩ := outcome_expire_ok.mp ho
      obtain ⟨_, hr, _, _⟩ := (okEffect_expire hk0).mp he
      rw [holdReplaced_holdAt hr k]
      by_cases hkk : k = key
      · subst hkk; exact .inr (.inr ⟨rfl, h0, hk0, hs0, .inr (.inr ⟨rfl, by simp [hk0]⟩)⟩)
      · left; cases pre.holdAt k <;> simp [hkk]
    | tick =>
      obtain ⟨_, hh, _, _⟩ := he
      exact .inl (by simp [State.holdAt, hh])
  · exact .inl (by rw [((spec_nonok_iff hok).mp h).2])

theorem TerminalAbsorbing : Stmt.TerminalAbsorbing := by
  intro pre op r post k h hs hk hterm
  rcases spec_holdAt hs k with e | ⟨_, hn, _⟩ | ⟨_, h0, hk0, hs0, _⟩
  · rw [e, hk]
  · rw [hk] at hn; cases hn
  · rw [hk] at hk0; cases hk0; exact absurd hs0 hterm

theorem SettleOnlyFromHeld : Stmt.SettleOnlyFromHeld := by
  intro pre op r post k h h' hs hk hk' hne
  rcases spec_holdAt hs k with e | ⟨_, hn, _⟩ | ⟨hr, h0, hk0, hs0, hop⟩
  · rw [e, hk] at hk'; cases hk'; exact absurd rfl hne
  · rw [hk] at hn; cases hn
  · rw [hk] at hk0; cases hk0
    refine ⟨hs0, hr, ?_⟩
    rcases hop with ⟨rfl, e⟩ | ⟨rfl, e⟩ | ⟨rfl, e⟩ <;> rw [e] at hk' <;> cases hk' <;> simp

theorem HoldsNeverDeleted : Stmt.HoldsNeverDeleted := by
  intro pre op r post k hs hk
  rcases spec_holdAt hs k with e | ⟨_, hn, _⟩ | ⟨_, h0, _, _, hop⟩
  · rw [e]; exact hk
  · rw [hn] at hk; cases hk
  · rcases hop with ⟨_, e⟩ | ⟨_, e⟩ | ⟨_, e⟩ <;> simp [e]

/-! ## Idempotency and deadline -/

theorem ReserveIdempotent : Stmt.ReserveIdempotent := by
  intro pre key src dst amount mid h
  obtain ⟨_, _, hi, _, _⟩ := spec_ok_iff.mp h
  have hl := IsInsertion.lookup_self hi
  apply spec_iff_of_replayed
  simp [outcome, State.holdAt, hl]

theorem CommitIdempotent : Stmt.CommitIdempotent := by
  intro pre key mid h
  obtain ⟨ho, he⟩ := spec_ok_iff.mp h
  obtain ⟨h0, hk0, _⟩ := outcome_commit_ok.mp ho
  obtain ⟨_, hr, _, _⟩ := (okEffect_commit hk0).mp he
  apply spec_iff_of_replayed
  simp [outcome, holdReplaced_holdAt hr, hk0]

theorem CancelIdempotent : Stmt.CancelIdempotent := by
  intro pre key mid h
  obtain ⟨ho, he⟩ := spec_ok_iff.mp h
  obtain ⟨h0, hk0, _⟩ := outcome_cancel_ok.mp ho
  obtain ⟨_, hr, _, _⟩ := (okEffect_cancel hk0).mp he
  apply spec_iff_of_replayed
  simp [outcome, holdReplaced_holdAt hr, hk0]

theorem ExpireRespectsDeadline : Stmt.ExpireRespectsDeadline := by
  intro pre key post h
  exact outcome_expire_ok.mp (spec_ok_iff.mp h).1

end Ledger.Proofs
