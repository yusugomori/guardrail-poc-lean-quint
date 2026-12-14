import Ledger.Proofs.Checker
/-! Checker diagnostics: each failure name means what DESIGN §5.1.2 says. -/
namespace Ledger.Proofs

open Guardrail

/-- The post checks selected by the decided outcome. -/
def postChecks (c : Case) : Checks :=
  match outcome c.pre c.op with
  | .ok => effectChecks c.pre c.op c.post
  | _ => [("post.unchanged", decide (c.post = c.pre))]

theorem checks_eq (c : Case) :
    checks c = ("pre.wf", wfB c.pre) :: ("resp.outcome", decide (c.resp = outcome c.pre c.op)) ::
      postChecks c := rfl

theorem effectChecks_names (pre : State) (op : Op) (post : State) :
    ∀ p ∈ effectChecks pre op post,
      p.1 = "post.balances" ∨ p.1 = "post.holds" ∨ p.1 = "post.feePool" ∨ p.1 = "post.now" := by
  cases op with
  | reserve => simp [effectChecks]
  | commit key => cases hk : pre.holdAt key <;> simp [effectChecks, settleChecks, hk]
  | cancel key => cases hk : pre.holdAt key <;> simp [effectChecks, settleChecks, hk]
  | expire key => cases hk : pre.holdAt key <;> simp [effectChecks, settleChecks, hk]
  | tick => simp [effectChecks]

theorem postChecks_names (c : Case) :
    ∀ p ∈ postChecks c, p.1 = "post.unchanged" ∨
      p.1 = "post.balances" ∨ p.1 = "post.holds" ∨ p.1 = "post.feePool" ∨ p.1 = "post.now" := by
  intro p hp
  unfold postChecks at hp
  split at hp
  · exact .inr (effectChecks_names _ _ _ p hp)
  · simp at hp; simp [hp]

theorem not_mem_postChecks {n : String} {b : Bool} (c : Case) (hn : n ≠ "post.unchanged")
    (h1 : n ≠ "post.balances") (h2 : n ≠ "post.holds") (h3 : n ≠ "post.feePool")
    (h4 : n ≠ "post.now") : (n, b) ∉ postChecks c := fun h => by
  rcases postChecks_names c _ h with e | e | e | e | e <;> simp_all

theorem CheckNamesKnown : Stmt.CheckNamesKnown checks := by
  intro c n hn
  rw [mem_failures, checks_eq] at hn
  simp only [List.mem_cons, Prod.mk.injEq] at hn
  rcases hn with ⟨rfl, _⟩ | ⟨rfl, _⟩ | hn
  · simp [Diag.names]
  · simp [Diag.names]
  · rcases postChecks_names c _ hn with e | e | e | e | e <;> simp only at e <;> simp [e, Diag.names]

theorem CheckPreWF : Stmt.CheckPreWF checks := by
  intro c
  rw [mem_failures, checks_eq, ← wfB_iff]
  simp only [List.mem_cons, Prod.mk.injEq, true_and]
  have := not_mem_postChecks (n := "pre.wf") (b := false) c (by decide) (by decide) (by decide)
    (by decide) (by decide)
  simp only [this, or_false]
  constructor
  · rintro (h | ⟨h, _⟩)
    · simp [← h]
    · exact absurd h (by decide)
  · intro h; left; simpa using h

theorem CheckRespOutcome : Stmt.CheckRespOutcome checks := by
  intro c
  rw [mem_failures, checks_eq]
  simp only [List.mem_cons, Prod.mk.injEq]
  have := not_mem_postChecks (n := "resp.outcome") (b := false) c (by decide) (by decide)
    (by decide) (by decide) (by decide)
  simp only [this, or_false]
  constructor
  · rintro (⟨h, _⟩ | ⟨_, h⟩)
    · exact absurd h (by decide)
    · simpa [eq_comm] using h
  · intro h; right; simpa [eq_comm] using h

theorem mem_checks_post {n : String} (c : Case) (h1 : n ≠ "pre.wf") (h2 : n ≠ "resp.outcome") :
    n ∈ failures (checks c) ↔ (n, false) ∈ postChecks c := by
  rw [mem_failures, checks_eq]
  simp [h1, h2]

theorem CheckPostUnchanged : Stmt.CheckPostUnchanged checks := by
  intro c
  rw [mem_checks_post c (by decide) (by decide)]
  unfold postChecks
  split
  · rename_i ho
    simp only [ho, ne_eq, not_true_eq_false, false_and, iff_false]
    intro h
    rcases effectChecks_names _ _ _ _ h with e | e | e | e <;> simp at e
  · rename_i ho
    simp only [List.mem_cons, Prod.mk.injEq, true_and, List.not_mem_nil, or_false, ne_eq]
    constructor
    · intro h; exact ⟨ho, by simpa [eq_comm] using h⟩
    · rintro ⟨_, h⟩; simpa [eq_comm] using h

theorem effect_feePool {pre post : State} {op : Op} (ho : outcome pre op = .ok) :
    ("post.feePool", false) ∈ effectChecks pre op post ↔ post.feePool ≠ Diag.feePoolAfter pre op := by
  cases op with
  | reserve => simp [effectChecks, Diag.feePoolAfter]
  | commit key =>
    obtain ⟨h0, hk, _⟩ := outcome_commit_ok.mp ho
    simp [effectChecks, settleChecks, Diag.feePoolAfter, hk]
  | cancel key =>
    obtain ⟨h0, hk, _⟩ := outcome_cancel_ok.mp ho
    simp [effectChecks, settleChecks, Diag.feePoolAfter, hk]
  | expire key =>
    obtain ⟨h0, hk, _⟩ := outcome_expire_ok.mp ho
    simp [effectChecks, settleChecks, Diag.feePoolAfter, hk]
  | tick => simp [effectChecks, Diag.feePoolAfter]

theorem effect_now {pre post : State} {op : Op} (ho : outcome pre op = .ok) :
    ("post.now", false) ∈ effectChecks pre op post ↔ post.now ≠ Diag.nowAfter pre op := by
  cases op with
  | reserve => simp [effectChecks, Diag.nowAfter]
  | commit key =>
    obtain ⟨h0, hk, _⟩ := outcome_commit_ok.mp ho
    simp [effectChecks, settleChecks, Diag.nowAfter, hk]
  | cancel key =>
    obtain ⟨h0, hk, _⟩ := outcome_cancel_ok.mp ho
    simp [effectChecks, settleChecks, Diag.nowAfter, hk]
  | expire key =>
    obtain ⟨h0, hk, _⟩ := outcome_expire_ok.mp ho
    simp [effectChecks, settleChecks, Diag.nowAfter, hk]
  | tick => simp [effectChecks, Diag.nowAfter]

theorem effect_balances {pre post : State} {op : Op} (ho : outcome pre op = .ok) :
    ("post.balances", false) ∈ effectChecks pre op post ↔
      ¬ BalancesChangedBy pre post (Diag.balanceDelta pre op) := by
  cases op with
  | reserve => simp [effectChecks, Diag.balanceDelta, balancesChangedByB, balancesChangedBy_iff]
  | commit key =>
    obtain ⟨h0, hk, _⟩ := outcome_commit_ok.mp ho
    simp [effectChecks, settleChecks, Diag.balanceDelta, hk, balancesChangedByB,
      balancesChangedBy_iff]
  | cancel key =>
    obtain ⟨h0, hk, _⟩ := outcome_cancel_ok.mp ho
    simp [effectChecks, settleChecks, Diag.balanceDelta, hk, balancesChangedByB,
      balancesChangedBy_iff]
  | expire key =>
    obtain ⟨h0, hk, _⟩ := outcome_expire_ok.mp ho
    simp [effectChecks, settleChecks, Diag.balanceDelta, hk, balancesChangedByB,
      balancesChangedBy_iff]
  | tick => simp [effectChecks, Diag.balanceDelta, balancesChangedBy_iff]

theorem effect_holds {pre post : State} {op : Op} (ho : outcome pre op = .ok) :
    ("post.holds", false) ∈ effectChecks pre op post ↔ ¬ Diag.HoldsAfter pre op post := by
  cases op with
  | reserve =>
    simp only [effectChecks, Diag.HoldsAfter, holdInsertedB, holdInserted_iff, List.mem_cons,
      Prod.mk.injEq, true_and, List.not_mem_nil, or_false]
    rw [← isInsertionB_iff]
    simp
  | commit key =>
    obtain ⟨h0, hk, _⟩ := outcome_commit_ok.mp ho
    simp [effectChecks, settleChecks, Diag.HoldsAfter, hk, holdReplacedB, holdReplaced_iff]
  | cancel key =>
    obtain ⟨h0, hk, _⟩ := outcome_cancel_ok.mp ho
    simp [effectChecks, settleChecks, Diag.HoldsAfter, hk, holdReplacedB, holdReplaced_iff]
  | expire key =>
    obtain ⟨h0, hk, _⟩ := outcome_expire_ok.mp ho
    simp [effectChecks, settleChecks, Diag.HoldsAfter, hk, holdReplacedB, holdReplaced_iff]
  | tick => simp [effectChecks, Diag.HoldsAfter]

theorem CheckPostBalances : Stmt.CheckPostBalances checks := by
  intro c
  rw [mem_checks_post c (by decide) (by decide)]
  unfold postChecks
  split
  · rename_i ho
    rw [effect_balances ho]
    simp [ho]
  · rename_i ho
    simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false]
    constructor
    · rintro ⟨h, _⟩; exact absurd h (by decide)
    · rintro ⟨h, _⟩; exact absurd h ho

theorem CheckPostHolds : Stmt.CheckPostHolds checks := by
  intro c
  rw [mem_checks_post c (by decide) (by decide)]
  unfold postChecks
  split
  · rename_i ho
    rw [effect_holds ho]
    simp [ho]
  · rename_i ho
    simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false]
    constructor
    · rintro ⟨h, _⟩; exact absurd h (by decide)
    · rintro ⟨h, _⟩; exact absurd h ho

theorem CheckPostFeePool : Stmt.CheckPostFeePool checks := by
  intro c
  rw [mem_checks_post c (by decide) (by decide)]
  unfold postChecks
  split
  · rename_i ho
    rw [effect_feePool ho]
    simp [ho]
  · rename_i ho
    simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false]
    constructor
    · rintro ⟨h, _⟩; exact absurd h (by decide)
    · rintro ⟨h, _⟩; exact absurd h ho

theorem CheckPostNow : Stmt.CheckPostNow checks := by
  intro c
  rw [mem_checks_post c (by decide) (by decide)]
  unfold postChecks
  split
  · rename_i ho
    rw [effect_now ho]
    simp [ho]
  · rename_i ho
    simp only [List.mem_cons, Prod.mk.injEq, List.not_mem_nil, or_false]
    constructor
    · rintro ⟨h, _⟩; exact absurd h (by decide)
    · rintro ⟨h, _⟩; exact absurd h ho

end Ledger.Proofs
