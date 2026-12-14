import Ledger.Proofs.Invariants
/-!
Reference executor `exec`, used ONLY to prove `SpecTotal` (the spec is satisfiable on every
well-formed pre-state). It is not used by the checker or the oracle.
-/
namespace Ledger.Proofs

open Guardrail

def execOk (pre : State) : Op → State
  | .reserve key src dst amount =>
    { pre with
      balances := pre.balances.map
        (fun p => (p.1, p.2 + if p.1 = src then -(amount + fee amount) else 0))
      holds := (splitLt key pre.holds).1 ++
        (key, { src, dst, amount, fee := fee amount, expiresAt := pre.now + HOLD_TTL,
                status := .Held }) :: (splitLt key pre.holds).2 }
  | .commit key =>
    match pre.holdAt key with
    | none => pre
    | some h =>
      { pre with
        balances := pre.balances.map (fun p => (p.1, p.2 + if p.1 = h.dst then h.amount else 0))
        holds := pre.holds.map
          (fun p => (p.1, if p.1 = key then { h with status := .Committed } else p.2))
        feePool := pre.feePool + h.fee }
  | .cancel key =>
    match pre.holdAt key with
    | none => pre
    | some h =>
      { pre with
        balances := pre.balances.map
          (fun p => (p.1, p.2 + if p.1 = h.src then h.amount + h.fee else 0))
        holds := pre.holds.map
          (fun p => (p.1, if p.1 = key then { h with status := .Cancelled } else p.2)) }
  | .expire key =>
    match pre.holdAt key with
    | none => pre
    | some h =>
      { pre with
        balances := pre.balances.map
          (fun p => (p.1, p.2 + if p.1 = h.src then h.amount + h.fee else 0))
        holds := pre.holds.map
          (fun p => (p.1, if p.1 = key then { h with status := .Expired } else p.2)) }
  | .tick => { pre with now := pre.now + 1 }

def exec (pre : State) (op : Op) : Resp × State :=
  match outcome pre op with
  | .ok => (.ok, execOk pre op)
  | r => (r, pre)

theorem execOk_effect {pre : State} {op : Op} (hwf : WF pre) (ho : outcome pre op = .ok) :
    OkEffect pre op (execOk pre op) := by
  cases op with
  | reserve key src dst amount =>
    obtain ⟨hk, _⟩ := outcome_reserve_ok.mp ho
    refine ⟨balancesChangedBy_iff.mpr rfl, ?_, rfl, rfl⟩
    exact isInsertion_splitLt key _ pre.holds (sortedStrict_iff_pairwise.mp hwf.2.1)
      (lookup_eq_none_iff.mp hk)
  | commit key =>
    obtain ⟨h0, hk0, _⟩ := outcome_commit_ok.mp ho
    refine (okEffect_commit hk0).mpr ?_
    simp [execOk, hk0, balancesChangedBy_iff, holdReplaced_iff]
  | cancel key =>
    obtain ⟨h0, hk0, _⟩ := outcome_cancel_ok.mp ho
    refine (okEffect_cancel hk0).mpr ?_
    simp [execOk, hk0, balancesChangedBy_iff, holdReplaced_iff]
  | expire key =>
    obtain ⟨h0, hk0, _⟩ := outcome_expire_ok.mp ho
    refine (okEffect_expire hk0).mpr ?_
    simp [execOk, hk0, balancesChangedBy_iff, holdReplaced_iff]
  | tick => exact ⟨rfl, rfl, rfl, rfl⟩

theorem exec_spec {pre : State} {op : Op} (hwf : WF pre) :
    Spec pre op (exec pre op).1 (exec pre op).2 := by
  unfold exec
  cases ho : outcome pre op with
  | ok => exact spec_ok_iff.mpr ⟨ho, execOk_effect hwf ho⟩
  | replayed => exact (spec_nonok_iff (by simp)).mpr ⟨ho, rfl⟩
  | rejected x => exact (spec_nonok_iff (by simp)).mpr ⟨ho, rfl⟩

theorem SpecTotal : Stmt.SpecTotal := by
  intro pre op hwf
  exact ⟨_, _, exec_spec hwf⟩

end Ledger.Proofs
