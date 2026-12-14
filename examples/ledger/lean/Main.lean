import Ledger.Oracle
/-! `ledger-oracle`: JSONL oracle for the ledger spec (DESIGN §5.1).  [HUMAN-OWNED GLUE]
`guardrail-audit --oracle-main Ledger.oracle` checks that `main` is exactly this. -/

def main (args : List String) : IO UInt32 := _root_.Guardrail.Oracle.main _root_.Ledger.oracle args
