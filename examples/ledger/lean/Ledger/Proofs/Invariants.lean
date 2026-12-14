import Ledger.Proofs.Step
/-! `WFPreserved`, `Conservation`, `NoOverdraft`. -/
namespace Ledger.Proofs

open Guardrail

/-! ## Facts about well-formed states -/

theorem wf_nodup_accounts {s : State} (hwf : WF s) : (keys s.balances).Nodup :=
  nodup_of_sortedStrict hwf.1

theorem wf_nodup_holdKeys {s : State} (hwf : WF s) : (keys s.holds).Nodup :=
  nodup_of_sortedStrict hwf.2.1

theorem balance_of_mem {s : State} (hwf : WF s) {q : String × Int} (hq : q ∈ s.balances) :
    s.balance q.1 = q.2 := by
  have : s.balanceOf q.1 = some q.2 := lookup_eq_some_of_mem (wf_nodup_accounts hwf) hq
  simp [State.balance, this]

theorem holdWF_of_holdAt {s : State} (hwf : WF s) {k : String} {h : Hold} (hk : s.holdAt k = some h) :
    HoldWF s h :=
  hwf.2.2.2.2.1 (k, h) (mem_of_lookup_eq_some hk)

theorem holdWF_congr {s t : State} (he : t.accounts = s.accounts) (h : Hold) :
    HoldWF t h ↔ HoldWF s h := by
  unfold HoldWF; rw [he]

theorem holdWF_status {s : State} {h : Hold} (st : Status) :
    HoldWF s { h with status := st } ↔ HoldWF s h := by
  unfold HoldWF; exact Iff.rfl

/-! ## WF after each kind of step -/

theorem wf_settle {pre post : State} {key : String} {h0 : Hold} {st : Status} {acct : String}
    {d F : Int} (hwf : WF pre) (hk : pre.holdAt key = some h0) (hd : 0 ≤ d) (hF : 0 ≤ F)
    (hb : BalancesChangedBy pre post (fun x => if x = acct then d else 0))
    (hr : HoldReplaced pre post key { h0 with status := st }) (hf : post.feePool = F)
    (hn : post.now = pre.now) :
    WF post := by
  have hacc := balancesChangedBy_accounts hb
  have hkeys := holdReplaced_holdKeys hr
  refine ⟨hacc ▸ hwf.1, hkeys ▸ hwf.2.1, ?_, hf ▸ hF, ?_, hn ▸ hwf.2.2.2.2.2⟩
  · rw [balancesChangedBy_iff] at hb
    rw [hb]
    intro p hp
    obtain ⟨q, hq, rfl⟩ := List.mem_map.mp hp
    have := hwf.2.2.1 q hq
    simp only
    split <;> omega
  · rw [holdReplaced_iff] at hr
    rw [hr]
    intro p hp
    obtain ⟨q, hq, rfl⟩ := List.mem_map.mp hp
    rw [holdWF_congr hacc]
    simp only
    split
    · exact (holdWF_status st).mpr (holdWF_of_holdAt hwf hk)
    · exact hwf.2.2.2.2.1 q hq

theorem WFPreserved : Stmt.WFPreserved := by
  intro pre op r post hwf hs
  by_cases hok : r = .ok
  · subst hok
    obtain ⟨ho, he⟩ := spec_ok_iff.mp hs
    cases op with
    | reserve key src dst amount =>
      obtain ⟨hk, ha1, ha2, hsrc, hdst, hne, hbal⟩ := outcome_reserve_ok.mp ho
      obtain ⟨hb, hi, hf, hn⟩ := he
      have hacc := balancesChangedBy_accounts hb
      refine ⟨hacc ▸ hwf.1, ?_, ?_, hf ▸ hwf.2.2.2.1, ?_, hn ▸ hwf.2.2.2.2.2⟩
      · exact sortedStrict_iff_pairwise.mpr
          (IsInsertion.sorted hi (sortedStrict_iff_pairwise.mp hwf.2.1))
      · rw [balancesChangedBy_iff] at hb
        rw [hb]
        intro p hp
        obtain ⟨q, hq, rfl⟩ := List.mem_map.mp hp
        have h0 := hwf.2.2.1 q hq
        simp only
        split
        · rename_i hqs
          have := balance_of_mem hwf hq
          rw [hqs] at this
          omega
        · omega
      · intro p hp
        rw [holdWF_congr hacc]
        rcases (IsInsertion.mem hi).mp hp with rfl | hp
        · exact ⟨hsrc, hdst, hne, ha1, ha2, rfl⟩
        · exact hwf.2.2.2.2.1 p hp
    | commit key =>
      obtain ⟨h0, hk0, _⟩ := outcome_commit_ok.mp ho
      obtain ⟨hb, hr, hf, hn⟩ := (okEffect_commit hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      have := fee_nonneg hw0.2.2.2.1
      have := hw0.2.2.2.1
      exact wf_settle hwf hk0 (by omega) (by rw [hw0.2.2.2.2.2]; have := hwf.2.2.2.1; omega) hb hr hf hn
    | cancel key =>
      obtain ⟨h0, hk0, _⟩ := outcome_cancel_ok.mp ho
      obtain ⟨hb, hr, hf, hn⟩ := (okEffect_cancel hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      have := fee_nonneg hw0.2.2.2.1
      have := hw0.2.2.2.1
      exact wf_settle hwf hk0 (by rw [hw0.2.2.2.2.2]; omega) hwf.2.2.2.1 hb hr hf hn
    | expire key =>
      obtain ⟨h0, hk0, _⟩ := outcome_expire_ok.mp ho
      obtain ⟨hb, hr, hf, hn⟩ := (okEffect_expire hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      have := fee_nonneg hw0.2.2.2.1
      have := hw0.2.2.2.1
      exact wf_settle hwf hk0 (by rw [hw0.2.2.2.2.2]; omega) hwf.2.2.2.1 hb hr hf hn
    | tick =>
      obtain ⟨hb, hh, hf, hn⟩ := he
      unfold WF HoldWF State.accounts State.holdKeys at *
      rw [hb, hh, hf, hn]
      exact ⟨hwf.1, hwf.2.1, hwf.2.2.1, hwf.2.2.2.1, hwf.2.2.2.2.1, by have := hwf.2.2.2.2.2; omega⟩
  · rw [((spec_nonok_iff hok).mp hs).2]
    exact hwf

theorem NoOverdraft : Stmt.NoOverdraft := by
  intro pre op r post hwf hs
  exact (WFPreserved pre op r post hwf hs).2.2.1

/-! ## Conservation -/

theorem sum_balances_changed {pre post : State} {acct : String} {d : Int} (hwf : WF pre)
    (hb : BalancesChangedBy pre post (fun x => if x = acct then d else 0))
    (hacct : acct ∈ pre.accounts) :
    (post.balances.map (·.2)).sum = (pre.balances.map (·.2)).sum + d := by
  rw [balancesChangedBy_iff] at hb
  rw [hb, List.map_map]
  obtain ⟨v, hv⟩ := exists_lookup_of_mem_keys hacct
  rw [sum_map_single _ (·.2) acct v pre.balances (wf_nodup_accounts hwf) hv
    (fun p _ hp => by simp [hp])]
  simp; omega

theorem sum_held_replaced {pre post : State} {key : String} {h0 h' : Hold} (hwf : WF pre)
    (hk : pre.holdAt key = some h0) (hr : HoldReplaced pre post key h') :
    (post.holds.map (fun p => heldFunds p.2)).sum =
      (pre.holds.map (fun p => heldFunds p.2)).sum + (heldFunds h' - heldFunds h0) := by
  rw [holdReplaced_iff] at hr
  rw [hr, List.map_map]
  rw [sum_map_single _ (fun p => heldFunds p.2) key h0 pre.holds (wf_nodup_holdKeys hwf) hk
    (fun p _ hp => by simp [hp])]
  simp

theorem Conservation : Stmt.Conservation := by
  intro pre op r post hwf hs
  by_cases hok : r = .ok
  · subst hok
    obtain ⟨ho, he⟩ := spec_ok_iff.mp hs
    unfold total
    cases op with
    | reserve key src dst amount =>
      obtain ⟨_, _, _, hsrc, _, _, _⟩ := outcome_reserve_ok.mp ho
      obtain ⟨hb, hi, hf, _⟩ := he
      rw [sum_balances_changed hwf hb hsrc, IsInsertion.sum hi, hf]
      simp [heldFunds]
      omega
    | commit key =>
      obtain ⟨h0, hk0, hs0⟩ := outcome_commit_ok.mp ho
      obtain ⟨hb, hr, hf, _⟩ := (okEffect_commit hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      rw [sum_balances_changed hwf hb hw0.2.1, sum_held_replaced hwf hk0 hr, hf]
      simp [heldFunds, hs0]
      omega
    | cancel key =>
      obtain ⟨h0, hk0, hs0⟩ := outcome_cancel_ok.mp ho
      obtain ⟨hb, hr, hf, _⟩ := (okEffect_cancel hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      rw [sum_balances_changed hwf hb hw0.1, sum_held_replaced hwf hk0 hr, hf]
      simp [heldFunds, hs0]
      omega
    | expire key =>
      obtain ⟨h0, hk0, hs0, _⟩ := outcome_expire_ok.mp ho
      obtain ⟨hb, hr, hf, _⟩ := (okEffect_expire hk0).mp he
      have hw0 := holdWF_of_holdAt hwf hk0
      rw [sum_balances_changed hwf hb hw0.1, sum_held_replaced hwf hk0 hr, hf]
      simp [heldFunds, hs0]
      omega
    | tick =>
      obtain ⟨hb, hh, hf, _⟩ := he
      rw [hb, hh, hf]
  · rw [((spec_nonok_iff hok).mp hs).2]

end Ledger.Proofs
