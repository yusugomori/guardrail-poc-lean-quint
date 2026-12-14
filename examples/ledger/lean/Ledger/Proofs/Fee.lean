import Ledger.Spec.Statements
/-! Proofs of the fee statements (all by `omega` after unfolding the constants). -/
namespace Ledger.Proofs

theorem fee_ge_one {a : Int} (h : 1 ≤ a) : 1 ≤ fee a := by
  unfold fee FEE_CAP FEE_BPS FEE_DENOM; omega

theorem fee_nonneg {a : Int} (h : 1 ≤ a) : 0 ≤ fee a := by
  have := fee_ge_one h; omega

theorem FeePositive : Stmt.FeePositive := by
  intro a h1 _; exact fee_ge_one h1

theorem FeeBoundedByCap : Stmt.FeeBoundedByCap := by
  intro a; unfold fee; omega

theorem FeeMonotone : Stmt.FeeMonotone := by
  intro a b _ h; unfold fee FEE_CAP FEE_BPS FEE_DENOM; omega

theorem FeeSubadditive : Stmt.FeeSubadditive := by
  intro a b ha hb; unfold fee FEE_CAP FEE_BPS FEE_DENOM; omega

theorem sum_pos_of_all_pos : ∀ (ps : List Int), ps ≠ [] → (∀ p ∈ ps, 1 ≤ p) → 1 ≤ ps.sum
  | [], h, _ => absurd rfl h
  | [p], _, hp => by simpa using hp p (by simp)
  | p :: q :: ps, _, hp => by
    have ih := sum_pos_of_all_pos (q :: ps) (by simp) (fun x hx => hp x (List.mem_cons_of_mem _ hx))
    have := hp p (by simp)
    rw [List.sum_cons]; omega

theorem FeeSplitNoEvasion : Stmt.FeeSplitNoEvasion := by
  intro ps
  induction ps with
  | nil => intro h; exact absurd rfl h
  | cons p ps ih =>
    intro _ hp
    have hp1 : 1 ≤ p := hp p (by simp)
    cases ps with
    | nil => simp
    | cons q qs =>
      have hrest : ∀ x ∈ q :: qs, 1 ≤ x := fun x hx => hp x (List.mem_cons_of_mem _ hx)
      have ih' := ih (by simp) hrest
      have hpos := sum_pos_of_all_pos (q :: qs) (by simp) hrest
      have hsub := FeeSubadditive p (q :: qs).sum hp1 hpos
      simp only [List.sum_cons, List.map_cons] at ih' hsub ⊢
      omega

theorem FeeIsCeilBelowCap : Stmt.FeeIsCeilBelowCap := by
  intro a h; unfold fee FEE_CAP FEE_BPS FEE_DENOM at *; omega

theorem FeeTable : Stmt.FeeTable := by
  unfold Stmt.FeeTable fee FEE_CAP FEE_BPS FEE_DENOM MAX_AMOUNT; decide

end Ledger.Proofs
