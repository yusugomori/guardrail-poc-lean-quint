import Ledger.Spec.Statements
import Ledger.Proofs
import Ledger.Oracle
import Ledger.Json
/-!
# Obligations  [HUMAN-OWNED, DESIGN §6.1]

Each statement `Ledger.Stmt.X` is matched against its proof `Ledger.Proofs.X`; statements about
agent-written code are instantiated with `Ledger.checks` / `Ledger.oracle`.

This file imports agent-owned modules, so it is **not** where the gate runs. The gate is
`guardrail-audit` (run by `make lean` after `lake build`), which loads the built `.olean` files
and checks, outside of any elaboration: every `Ledger.Stmt.*` is declared in
`Ledger.Spec.Statements` and has an obligation `Ledger.Obligation.X_holds` here whose type is
*exactly* `Ledger.Stmt.X` (applied to `Ledger.checks` / `Ledger.oracle`); no axiom beyond
`propext`/`Classical.choice`/`Quot.sound` is reachable; no `unsafe`/`opaque`/`partial`/
`implemented_by`/`extern`/`export`/`initialize` anywhere in the workspace; and the kernel
re-checks every workspace declaration (replayed on a toolchain-only environment).
-/
namespace Ledger.Obligation

theorem FeePositive_holds : Ledger.Stmt.FeePositive := Ledger.Proofs.FeePositive
theorem FeeBoundedByCap_holds : Ledger.Stmt.FeeBoundedByCap := Ledger.Proofs.FeeBoundedByCap
theorem FeeMonotone_holds : Ledger.Stmt.FeeMonotone := Ledger.Proofs.FeeMonotone
theorem FeeSubadditive_holds : Ledger.Stmt.FeeSubadditive := Ledger.Proofs.FeeSubadditive
theorem FeeSplitNoEvasion_holds : Ledger.Stmt.FeeSplitNoEvasion := Ledger.Proofs.FeeSplitNoEvasion
theorem FeeIsCeilBelowCap_holds : Ledger.Stmt.FeeIsCeilBelowCap := Ledger.Proofs.FeeIsCeilBelowCap
theorem FeeTable_holds : Ledger.Stmt.FeeTable := Ledger.Proofs.FeeTable
theorem SpecDeterministic_holds : Ledger.Stmt.SpecDeterministic := Ledger.Proofs.SpecDeterministic
theorem SpecTotal_holds : Ledger.Stmt.SpecTotal := Ledger.Proofs.SpecTotal
theorem WFPreserved_holds : Ledger.Stmt.WFPreserved := Ledger.Proofs.WFPreserved
theorem Conservation_holds : Ledger.Stmt.Conservation := Ledger.Proofs.Conservation
theorem NoOverdraft_holds : Ledger.Stmt.NoOverdraft := Ledger.Proofs.NoOverdraft
theorem NonOkUnchanged_holds : Ledger.Stmt.NonOkUnchanged := Ledger.Proofs.NonOkUnchanged
theorem Reject_KeyConflict_Exact_holds : Ledger.Stmt.Reject_KeyConflict_Exact := Ledger.Proofs.Reject_KeyConflict_Exact
theorem Reject_InvalidAmount_Exact_holds : Ledger.Stmt.Reject_InvalidAmount_Exact := Ledger.Proofs.Reject_InvalidAmount_Exact
theorem Reject_UnknownAccount_Exact_holds : Ledger.Stmt.Reject_UnknownAccount_Exact := Ledger.Proofs.Reject_UnknownAccount_Exact
theorem Reject_SameAccount_Exact_holds : Ledger.Stmt.Reject_SameAccount_Exact := Ledger.Proofs.Reject_SameAccount_Exact
theorem Reject_InsufficientFunds_Exact_holds : Ledger.Stmt.Reject_InsufficientFunds_Exact := Ledger.Proofs.Reject_InsufficientFunds_Exact
theorem Reject_UnknownKey_Exact_holds : Ledger.Stmt.Reject_UnknownKey_Exact := Ledger.Proofs.Reject_UnknownKey_Exact
theorem Reject_HoldNotActive_Exact_holds : Ledger.Stmt.Reject_HoldNotActive_Exact := Ledger.Proofs.Reject_HoldNotActive_Exact
theorem Reject_NotYetExpired_Exact_holds : Ledger.Stmt.Reject_NotYetExpired_Exact := Ledger.Proofs.Reject_NotYetExpired_Exact
theorem ReserveOkEffect_holds : Ledger.Stmt.ReserveOkEffect := Ledger.Proofs.ReserveOkEffect
theorem CommitOkEffect_holds : Ledger.Stmt.CommitOkEffect := Ledger.Proofs.CommitOkEffect
theorem CancelOkEffect_holds : Ledger.Stmt.CancelOkEffect := Ledger.Proofs.CancelOkEffect
theorem ExpireOkEffect_holds : Ledger.Stmt.ExpireOkEffect := Ledger.Proofs.ExpireOkEffect
theorem TickEffect_holds : Ledger.Stmt.TickEffect := Ledger.Proofs.TickEffect
theorem Replayed_Exact_holds : Ledger.Stmt.Replayed_Exact := Ledger.Proofs.Replayed_Exact
theorem CommitAllowedAfterDeadline_holds : Ledger.Stmt.CommitAllowedAfterDeadline := Ledger.Proofs.CommitAllowedAfterDeadline
theorem TerminalAbsorbing_holds : Ledger.Stmt.TerminalAbsorbing := Ledger.Proofs.TerminalAbsorbing
theorem SettleOnlyFromHeld_holds : Ledger.Stmt.SettleOnlyFromHeld := Ledger.Proofs.SettleOnlyFromHeld
theorem HoldsNeverDeleted_holds : Ledger.Stmt.HoldsNeverDeleted := Ledger.Proofs.HoldsNeverDeleted
theorem ReserveIdempotent_holds : Ledger.Stmt.ReserveIdempotent := Ledger.Proofs.ReserveIdempotent
theorem CommitIdempotent_holds : Ledger.Stmt.CommitIdempotent := Ledger.Proofs.CommitIdempotent
theorem CancelIdempotent_holds : Ledger.Stmt.CancelIdempotent := Ledger.Proofs.CancelIdempotent
theorem ExpireRespectsDeadline_holds : Ledger.Stmt.ExpireRespectsDeadline := Ledger.Proofs.ExpireRespectsDeadline
theorem ChecksSoundComplete_holds : Ledger.Stmt.ChecksSoundComplete Ledger.checks := Ledger.Proofs.ChecksSoundComplete
theorem OracleUsesChecks_holds : Ledger.Stmt.OracleUsesChecks Ledger.checks Ledger.oracle := Ledger.Proofs.OracleUsesChecks
theorem CheckNamesKnown_holds : Ledger.Stmt.CheckNamesKnown Ledger.checks := Ledger.Proofs.CheckNamesKnown
theorem CheckPreWF_holds : Ledger.Stmt.CheckPreWF Ledger.checks := Ledger.Proofs.CheckPreWF
theorem CheckRespOutcome_holds : Ledger.Stmt.CheckRespOutcome Ledger.checks := Ledger.Proofs.CheckRespOutcome
theorem CheckPostUnchanged_holds : Ledger.Stmt.CheckPostUnchanged Ledger.checks := Ledger.Proofs.CheckPostUnchanged
theorem CheckPostBalances_holds : Ledger.Stmt.CheckPostBalances Ledger.checks := Ledger.Proofs.CheckPostBalances
theorem CheckPostHolds_holds : Ledger.Stmt.CheckPostHolds Ledger.checks := Ledger.Proofs.CheckPostHolds
theorem CheckPostFeePool_holds : Ledger.Stmt.CheckPostFeePool Ledger.checks := Ledger.Proofs.CheckPostFeePool
theorem CheckPostNow_holds : Ledger.Stmt.CheckPostNow Ledger.checks := Ledger.Proofs.CheckPostNow
theorem WitnessOutcomes_holds : Ledger.Stmt.WitnessOutcomes := Ledger.Proofs.WitnessOutcomes
theorem WitnessEachReason_holds : Ledger.Stmt.WitnessEachReason := Ledger.Proofs.WitnessEachReason
theorem WitnessFeeCapAndBelow_holds : Ledger.Stmt.WitnessFeeCapAndBelow := Ledger.Proofs.WitnessFeeCapAndBelow
theorem CheckerRejectsFloorFee_holds : Ledger.Stmt.CheckerRejectsFloorFee Ledger.checks := Ledger.Proofs.CheckerRejectsFloorFee
theorem CheckerRejectsDoubleRelease_holds : Ledger.Stmt.CheckerRejectsDoubleRelease Ledger.checks := Ledger.Proofs.CheckerRejectsDoubleRelease

theorem DecodeRoundTrip_holds : Ledger.Stmt.DecodeRoundTrip Ledger.Json.instFromJsonCase Ledger.Json.caseToJson := Ledger.Proofs.DecodeRoundTrip

end Ledger.Obligation
