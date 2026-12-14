import Ledger.Proofs.Checker
/-!
Non-vacuity witnesses. Concrete cases are validated by evaluating the checker with `decide`
(kernel evaluation, no native evaluation) and transported to `WF ∧ Spec` by `ChecksSoundComplete`.
-/
namespace Ledger.Proofs

open Guardrail Ledger.Golden

theorem of_checks (c : Case) (h : failures (checks c) = []) : WF c.pre ∧ Spec c.pre c.op c.resp c.post :=
  (ChecksSoundComplete c).mp h

/-- alice 0, bob 50, k1 = (alice→bob 97, fee 3, expires 3, Held). -/
def g1post : State :=
  { now := 0, feePool := 0, balances := [("alice", 0), ("bob", 50)],
    holds := [("k1", { src := "alice", dst := "bob", amount := 97, fee := 3, expiresAt := 3,
                       status := .Held })] }

def withStatus (s : State) (st : Status) : State :=
  { s with holds := s.holds.map (fun p => (p.1, { p.2 with status := st })) }

theorem WitnessOutcomes : Stmt.WitnessOutcomes := by
  refine ⟨⟨S0, "k1", "alice", "bob", 97, g1post, of_checks ⟨S0, .reserve "k1" "alice" "bob" 97, .ok, g1post⟩ (by decide)⟩,
    ⟨g1post, "k1", g4post, of_checks ⟨g1post, .commit "k1", .ok, g4post⟩ (by decide)⟩,
    ⟨g1post, "k1", _, of_checks ⟨g1post, .cancel "k1", .ok,
      { withStatus g1post .Cancelled with balances := [("alice", 100), ("bob", 50)] }⟩ (by decide)⟩,
    ⟨{ g1post with now := 3 }, "k1", _, of_checks ⟨{ g1post with now := 3 }, .expire "k1", .ok,
      { withStatus g1post .Expired with now := 3, balances := [("alice", 100), ("bob", 50)] }⟩
      (by decide)⟩,
    ⟨S0, _, of_checks ⟨S0, .tick, .ok, { S0 with now := 1 }⟩ (by decide)⟩,
    ⟨g1post, _, _, of_checks ⟨g1post, .reserve "k1" "alice" "bob" 97, .replayed, g1post⟩ (by decide)⟩⟩

theorem WitnessEachReason : Stmt.WitnessEachReason := by
  intro r
  cases r with
  | KeyConflict =>
    exact ⟨g1post, _, _, of_checks ⟨g1post, .reserve "k1" "alice" "bob" 50, .rejected .KeyConflict, g1post⟩ (by decide)⟩
  | InvalidAmount =>
    exact ⟨S0, _, _, of_checks ⟨S0, .reserve "k1" "alice" "bob" 0, .rejected .InvalidAmount, S0⟩ (by decide)⟩
  | UnknownAccount =>
    exact ⟨S0, _, _, of_checks ⟨S0, .reserve "k1" "alice" "mallory" 10, .rejected .UnknownAccount, S0⟩ (by decide)⟩
  | SameAccount =>
    exact ⟨S0, _, _, of_checks ⟨S0, .reserve "k1" "alice" "alice" 10, .rejected .SameAccount, S0⟩ (by decide)⟩
  | InsufficientFunds =>
    exact ⟨S0, _, _, of_checks ⟨S0, .reserve "k1" "alice" "bob" 98, .rejected .InsufficientFunds, S0⟩ (by decide)⟩
  | UnknownKey =>
    exact ⟨S0, _, _, of_checks ⟨S0, .commit "k1", .rejected .UnknownKey, S0⟩ (by decide)⟩
  | HoldNotActive =>
    exact ⟨g4post, _, _, of_checks ⟨g4post, .cancel "k1", .rejected .HoldNotActive, g4post⟩ (by decide)⟩
  | NotYetExpired =>
    exact ⟨g1post, _, _, of_checks ⟨g1post, .expire "k1", .rejected .NotYetExpired, g1post⟩ (by decide)⟩

theorem WitnessFeeCapAndBelow : Stmt.WitnessFeeCapAndBelow := by
  refine ⟨⟨134, ?_⟩, ⟨133, ?_⟩⟩ <;> (unfold fee FEE_CAP FEE_BPS FEE_DENOM MAX_AMOUNT; decide)

theorem CheckerRejectsFloorFee : Stmt.CheckerRejectsFloorFee checks := by
  unfold Stmt.CheckerRejectsFloorFee; decide

theorem CheckerRejectsDoubleRelease : Stmt.CheckerRejectsDoubleRelease checks := by
  unfold Stmt.CheckerRejectsDoubleRelease; decide

end Ledger.Proofs
