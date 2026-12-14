import Lean.Data.Json
import Ledger.Spec.Types
/-!
# JSON decoding of oracle cases  [HUMAN-OWNED, TCB — DESIGN §5.1.1]

This file decides what the oracle checks, so it is human-owned and boxed in:

* `guardrail-audit --isolate Ledger.Json=…` — it may only depend on `Ledger.Spec.Types`,
  `Guardrail.List` and the toolchain (`Init`, `Lean.Data.Json`): no checker, executor or proof
  code is reachable from here.
* **No cross-field logic.** Every value is built by one parser per field
  (`Case.mk <$> pre <*> op <*> resp <*> post`, `State.mk <$> …`); no parser sees another field.
* `Ledger.Stmt.DecodeRoundTrip` (proven): `instFromJsonCase.fromJson? (caseToJson c) = .ok c` for
  **every** case `c`, so the decoder cannot rewrite, drop or "normalise" any field. The encoder
  `caseToJson` is the reference wire format.

Wire format (unknown fields are ignored, `id` is handled by `Guardrail.Oracle`):
```
{"id":..,"pre":STATE,"op":OP,"resp":{"outcome":"ok"|"replayed"|"rejected","reason":REASON|null},"post":STATE}
STATE = {"now":INT,"feePool":INT,"balances":[{"account":STR,"balance":INT}..],
         "holds":[{"key":STR,"src":STR,"dst":STR,"amount":INT,"fee":INT,"expiresAt":INT,
                   "status":"Held"|"Committed"|"Cancelled"|"Expired"}..]}
OP    = {"type":"Reserve","key":STR,"src":STR,"dst":STR,"amount":INT}
      | {"type":"Commit"|"Cancel"|"Expire","key":STR} | {"type":"Tick"}
```
`reason` missing = `null`. Invalid outcome/reason combinations and unknown strings are decode
errors. Row order is preserved verbatim: canonical order is checked by `pre.wf`, not here.
-/
open Lean

namespace Ledger
namespace Json

/-! ## Decoding: one independent parser per field -/

def withContext {α : Type} (ctx : String) : Except String α → Except String α
  | .ok a => .ok a
  | .error e => .error s!"{ctx}: {e}"

/-- Field `k` of object `j`, parsed by `d` (a missing field is an error). -/
def field {α : Type} (d : Lean.Json → Except String α) (k : String) (j : Lean.Json) :
    Except String α :=
  withContext k (j.getObjVal? k >>= d)

def decInt (j : Lean.Json) : Except String Int := j.getInt?

def decStr (j : Lean.Json) : Except String String := j.getStr?

def decList {α : Type} (d : Lean.Json → Except String α) : Lean.Json → Except String (List α)
  | .arr a => a.toList.mapM d
  | _ => .error "array expected"

def parseStatus : String → Except String Status
  | "Held" => .ok .Held
  | "Committed" => .ok .Committed
  | "Cancelled" => .ok .Cancelled
  | "Expired" => .ok .Expired
  | s => .error s!"unknown hold status {(Lean.Json.str s).compress}"

def parseReason : String → Except String Reason
  | "KeyConflict" => .ok .KeyConflict
  | "InvalidAmount" => .ok .InvalidAmount
  | "UnknownAccount" => .ok .UnknownAccount
  | "SameAccount" => .ok .SameAccount
  | "InsufficientFunds" => .ok .InsufficientFunds
  | "UnknownKey" => .ok .UnknownKey
  | "HoldNotActive" => .ok .HoldNotActive
  | "NotYetExpired" => .ok .NotYetExpired
  | s => .error s!"unknown reason {(Lean.Json.str s).compress}"

def decStatus (j : Lean.Json) : Except String Status := j.getStr? >>= parseStatus

/-- `{"account":STR,"balance":INT}` -/
def balanceRowFromJson (j : Lean.Json) : Except String (String × Int) :=
  Prod.mk <$> field decStr "account" j <*> field decInt "balance" j

/-- `{"src":..,"dst":..,"amount":..,"fee":..,"expiresAt":..,"status":..}` (the hold part of a row) -/
def holdFromJson (j : Lean.Json) : Except String Hold :=
  Hold.mk <$> field decStr "src" j <*> field decStr "dst" j <*> field decInt "amount" j
    <*> field decInt "fee" j <*> field decInt "expiresAt" j <*> field decStatus "status" j

/-- `{"key":STR, …hold fields}` -/
def holdRowFromJson (j : Lean.Json) : Except String (String × Hold) :=
  Prod.mk <$> field decStr "key" j <*> holdFromJson j

def stateFromJson (j : Lean.Json) : Except String State :=
  State.mk <$> field decInt "now" j <*> field decInt "feePool" j
    <*> field (decList balanceRowFromJson) "balances" j <*> field (decList holdRowFromJson) "holds" j

def opFromJson (j : Lean.Json) : Except String Op := do
  match ← field decStr "type" j with
  | "Reserve" =>
    Op.reserve <$> field decStr "key" j <*> field decStr "src" j <*> field decStr "dst" j
      <*> field decInt "amount" j
  | "Commit" => Op.commit <$> field decStr "key" j
  | "Cancel" => Op.cancel <$> field decStr "key" j
  | "Expire" => Op.expire <$> field decStr "key" j
  | "Tick" => pure .tick
  | other => throw s!"unknown op type {(Lean.Json.str other).compress}"

/-- `reason`: missing or `null` = none. -/
def decReason (j : Lean.Json) : Except String (Option String) :=
  match j.getObjVal? "reason" with
  | .error _ => .ok none
  | .ok .null => .ok none
  | .ok (.str s) => .ok (some s)
  | .ok _ => .error "reason must be a string or null"

def respFromJson (j : Lean.Json) : Except String Resp := do
  match ← field decStr "outcome" j, ← decReason j with
  | "ok", none => return .ok
  | "replayed", none => return .replayed
  | "rejected", some r => return .rejected (← parseReason r)
  | "rejected", none => throw "outcome \"rejected\" requires a reason"
  | "ok", some _ => throw "outcome \"ok\" must have reason null"
  | "replayed", some _ => throw "outcome \"replayed\" must have reason null"
  | o, _ => throw s!"unknown outcome {(Lean.Json.str o).compress}"

def caseFromJson (j : Lean.Json) : Except String Case :=
  Case.mk <$> field stateFromJson "pre" j <*> field opFromJson "op" j
    <*> field respFromJson "resp" j <*> field stateFromJson "post" j

/-- The decoder used by the oracle executable (`guardrail-audit --oracle-instance`). -/
instance instFromJsonCase : FromJson Case := ⟨caseFromJson⟩

/-! ## Encoding: the reference wire format (`DecodeRoundTrip`) -/

def encInt (n : Int) : Lean.Json := .num (JsonNumber.fromInt n)

def encList {α : Type} (e : α → Lean.Json) (l : List α) : Lean.Json := .arr (l.map e).toArray

def statusName : Status → String
  | .Held => "Held"
  | .Committed => "Committed"
  | .Cancelled => "Cancelled"
  | .Expired => "Expired"

def reasonName : Reason → String
  | .KeyConflict => "KeyConflict"
  | .InvalidAmount => "InvalidAmount"
  | .UnknownAccount => "UnknownAccount"
  | .SameAccount => "SameAccount"
  | .InsufficientFunds => "InsufficientFunds"
  | .UnknownKey => "UnknownKey"
  | .HoldNotActive => "HoldNotActive"
  | .NotYetExpired => "NotYetExpired"

def balanceRowToJson (r : String × Int) : Lean.Json :=
  Lean.Json.mkObj [("account", .str r.1), ("balance", encInt r.2)]

def holdRowToJson (r : String × Hold) : Lean.Json :=
  Lean.Json.mkObj [("key", .str r.1), ("src", .str r.2.src), ("dst", .str r.2.dst),
    ("amount", encInt r.2.amount), ("fee", encInt r.2.fee), ("expiresAt", encInt r.2.expiresAt),
    ("status", .str (statusName r.2.status))]

def stateToJson (s : State) : Lean.Json :=
  Lean.Json.mkObj [("now", encInt s.now), ("feePool", encInt s.feePool),
    ("balances", encList balanceRowToJson s.balances), ("holds", encList holdRowToJson s.holds)]

def opToJson : Op → Lean.Json
  | .reserve k s d a => Lean.Json.mkObj [("type", "Reserve"), ("key", .str k), ("src", .str s),
      ("dst", .str d), ("amount", encInt a)]
  | .commit k => Lean.Json.mkObj [("type", "Commit"), ("key", .str k)]
  | .cancel k => Lean.Json.mkObj [("type", "Cancel"), ("key", .str k)]
  | .expire k => Lean.Json.mkObj [("type", "Expire"), ("key", .str k)]
  | .tick => Lean.Json.mkObj [("type", "Tick")]

def respToJson : Resp → Lean.Json
  | .ok => Lean.Json.mkObj [("outcome", "ok"), ("reason", .null)]
  | .replayed => Lean.Json.mkObj [("outcome", "replayed"), ("reason", .null)]
  | .rejected r => Lean.Json.mkObj [("outcome", "rejected"), ("reason", .str (reasonName r))]

def caseToJson (c : Case) : Lean.Json :=
  Lean.Json.mkObj [("pre", stateToJson c.pre), ("op", opToJson c.op), ("resp", respToJson c.resp),
    ("post", stateToJson c.post)]

end Json

/-- The constants of §4.1, printed by `ledger-oracle --constants` (built from the Spec constants;
this file cannot see anything else). -/
def constantsJson : Lean.Json :=
  Lean.Json.mkObj [("FEE_BPS", toJson FEE_BPS), ("FEE_DENOM", toJson FEE_DENOM),
    ("FEE_CAP", toJson FEE_CAP), ("MAX_AMOUNT", toJson MAX_AMOUNT), ("HOLD_TTL", toJson HOLD_TTL)]

end Ledger
