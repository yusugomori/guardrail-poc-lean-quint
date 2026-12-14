import Ledger.Check
import Ledger.Json
import Guardrail.Oracle
/-!
# The ledger oracle  [HUMAN-OWNED GLUE]

The oracle reports the failed checks of `Ledger.checks` (proven equivalent to `WF pre ∧ Spec`,
`Ledger.Stmt.ChecksSoundComplete`), with JSON decoding from `Ledger/Json.lean` (TCB).
`Ledger.Stmt.OracleUsesChecks Ledger.checks Ledger.oracle` pins `check` to exactly that, and
`guardrail-audit --oracle-main Ledger.oracle` pins the executable's `main` to this oracle.
-/
namespace Ledger

def oracle : Guardrail.Oracle Case where
  check c := _root_.Guardrail.failures (_root_.Ledger.checks c)
  constants := _root_.Ledger.constantsJson

end Ledger
