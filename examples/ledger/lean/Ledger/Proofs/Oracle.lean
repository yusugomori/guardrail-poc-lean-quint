import Ledger.Oracle
import Ledger.Spec.Statements
/-! The oracle executable reports exactly `failures (checks c)`. -/
namespace Ledger.Proofs

theorem OracleUsesChecks : Stmt.OracleUsesChecks checks oracle := fun _ => rfl

end Ledger.Proofs
