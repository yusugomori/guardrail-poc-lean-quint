import Ledger.Proofs.Exec
/-! Effects of Commit / Cancel / Expire / Tick, exact `replayed`, Commit after the deadline. -/
namespace Ledger.Proofs

open Guardrail

theorem settle_effect {pre post : State} {key : String} {h0 : Hold} {δ : String → Int}
    (hk : pre.holdAt key = some h0) (st : Status)
    (hb : BalancesChangedBy pre post δ) (hr : HoldReplaced pre post key { h0 with status := st }) :
    post.accounts = pre.accounts ∧
    (∀ x, post.balanceOf x = (pre.balanceOf x).map (fun b => b + δ x)) ∧
    post.holdKeys = pre.holdKeys ∧
    post.holdAt key = some { h0 with status := st } ∧
    (∀ k, k ≠ key → post.holdAt k = pre.holdAt k) := by
  refine ⟨balancesChangedBy_accounts hb, balancesChangedBy_balanceOf hb, holdReplaced_holdKeys hr,
    ?_, fun k hne => ?_⟩
  · rw [holdReplaced_holdAt hr, hk]; simp
  · rw [holdReplaced_holdAt hr]; cases pre.holdAt k <;> simp [hne]

theorem map_ite_add {o : Option Int} {x a : String} {d : Int} :
    o.map (fun b => b + (if x = a then d else 0)) = o.map (fun b => if x = a then b + d else b) := by
  cases o <;> simp; split <;> simp

theorem CommitOkEffect : Stmt.CommitOkEffect := by
  intro pre key post h
  obtain ⟨ho, he⟩ := spec_ok_iff.mp h
  obtain ⟨h0, hk0, hs0⟩ := outcome_commit_ok.mp ho
  obtain ⟨hb, hr, hf, hn⟩ := (okEffect_commit hk0).mp he
  obtain ⟨e1, e2, e3, e4, e5⟩ := settle_effect hk0 .Committed hb hr
  exact ⟨h0, hk0, hs0, e1, fun x => (e2 x).trans map_ite_add, e3, e4, e5, hf, hn⟩

theorem CancelOkEffect : Stmt.CancelOkEffect := by
  intro pre key post h
  obtain ⟨ho, he⟩ := spec_ok_iff.mp h
  obtain ⟨h0, hk0, hs0⟩ := outcome_cancel_ok.mp ho
  obtain ⟨hb, hr, hf, hn⟩ := (okEffect_cancel hk0).mp he
  obtain ⟨e1, e2, e3, e4, e5⟩ := settle_effect hk0 .Cancelled hb hr
  exact ⟨h0, hk0, hs0, e1, fun x => (e2 x).trans map_ite_add, e3, e4, e5, hf, hn⟩

theorem ExpireOkEffect : Stmt.ExpireOkEffect := by
  intro pre key post h
  obtain ⟨ho, he⟩ := spec_ok_iff.mp h
  obtain ⟨h0, hk0, hs0, _⟩ := outcome_expire_ok.mp ho
  obtain ⟨hb, hr, hf, hn⟩ := (okEffect_expire hk0).mp he
  obtain ⟨e1, e2, e3, e4, e5⟩ := settle_effect hk0 .Expired hb hr
  exact ⟨h0, hk0, hs0, e1, fun x => (e2 x).trans map_ite_add, e3, e4, e5, hf, hn⟩

theorem TickEffect : Stmt.TickEffect := by
  intro pre r post
  constructor
  · intro h
    have hr : r = .ok := (spec_outcome h).symm.trans outcome_tick
    subst hr
    obtain ⟨_, hb, hh, hf, hn⟩ := spec_ok_iff.mp h
    exact ⟨rfl, state_ext hn hf hb hh⟩
  · rintro ⟨rfl, rfl⟩
    exact spec_ok_iff.mpr ⟨outcome_tick, rfl, rfl, rfl, rfl⟩

theorem outcome_replayed_iff {pre : State} {op : Op} :
    outcome pre op = .replayed ↔
    ((∃ key src dst amount h, op = .reserve key src dst amount ∧ pre.holdAt key = some h ∧
        h.src = src ∧ h.dst = dst ∧ h.amount = amount) ∨
     (∃ key h, op = .commit key ∧ pre.holdAt key = some h ∧ h.status = .Committed) ∨
     (∃ key h, op = .cancel key ∧ pre.holdAt key = some h ∧ h.status = .Cancelled)) := by
  constructor
  · intro e
    cases op with
    | reserve key src dst amount =>
      simp only [outcome] at e
      cases hk : pre.holdAt key with
      | none =>
        simp only [hk] at e
        repeat' split at e
        all_goals cases e
      | some h0 =>
        simp only [hk] at e
        split at e
        · obtain ⟨h1, h2, h3⟩ := ‹_ ∧ _›
          exact .inl ⟨key, src, dst, amount, h0, rfl, hk, h1, h2, h3⟩
        · cases e
    | commit key =>
      simp only [outcome] at e
      cases hk : pre.holdAt key with
      | none => simp only [hk] at e; cases e
      | some h0 =>
        simp only [hk] at e
        split at e
        · exact .inr (.inl ⟨key, h0, rfl, hk, ‹_›⟩)
        · split at e <;> cases e
    | cancel key =>
      simp only [outcome] at e
      cases hk : pre.holdAt key with
      | none => simp only [hk] at e; cases e
      | some h0 =>
        simp only [hk] at e
        split at e
        · exact .inr (.inr ⟨key, h0, rfl, hk, ‹_›⟩)
        · split at e <;> cases e
    | expire key =>
      simp only [outcome] at e
      cases hk : pre.holdAt key with
      | none => simp only [hk] at e; cases e
      | some h0 =>
        simp only [hk] at e
        repeat' split at e
        all_goals cases e
    | tick => cases e
  · rintro (⟨_, _, _, _, h0, e, hk, h1, h2, h3⟩ | ⟨_, h0, e, hk, hs⟩ | ⟨_, h0, e, hk, hs⟩) <;>
      subst e <;> simp_all [outcome]

theorem Replayed_Exact : Stmt.Replayed_Exact := by
  intro pre op post
  rw [spec_nonok_iff (by simp), outcome_replayed_iff]
  exact And.comm

theorem CommitAllowedAfterDeadline : Stmt.CommitAllowedAfterDeadline := by
  intro pre key h hwf hk hs _
  obtain ⟨r, post, hspec⟩ := SpecTotal pre (.commit key) hwf
  have ho : outcome pre (.commit key) = .ok := outcome_commit_ok.mpr ⟨h, hk, hs⟩
  have hr : r = .ok := (spec_outcome hspec).symm.trans ho
  subst hr
  exact ⟨post, hspec⟩

end Ledger.Proofs
