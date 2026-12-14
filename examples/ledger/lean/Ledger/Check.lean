import Ledger.Spec.Step
import Guardrail.Check
/-!
# Named Boolean checker  [AGENT-OWNED; proven equivalent to `WF ∧ Spec` in
`Ledger.Proofs.ChecksSoundComplete`]

Check names (DESIGN §5.1.2): `pre.wf`, `resp.outcome` (outcome *and* reason),
`post.unchanged` (non-ok responses), `post.balances`, `post.holds`, `post.feePool`, `post.now`
(ok responses). Which post checks run is selected by the *expected* outcome.
-/
namespace Ledger

open Guardrail

def holdWFB (s : State) (h : Hold) : Bool :=
  decide (h.src ∈ s.accounts) && decide (h.dst ∈ s.accounts) && decide (h.src ≠ h.dst) &&
    decide (1 ≤ h.amount) && decide (h.amount ≤ MAX_AMOUNT) && decide (h.fee = fee h.amount)

def wfB (s : State) : Bool :=
  sortedStrict s.accounts && sortedStrict s.holdKeys &&
    s.balances.all (fun p => decide (0 ≤ p.2)) && decide (0 ≤ s.feePool) &&
    s.holds.all (fun p => holdWFB s p.2) && decide (0 ≤ s.now)

def balancesChangedByB (pre post : State) (δ : String → Int) : Bool :=
  decide (post.balances = pre.balances.map (fun p => (p.1, p.2 + δ p.1)))

def holdReplacedB (pre post : State) (key : String) (h' : Hold) : Bool :=
  decide (post.holds = pre.holds.map (fun p => (p.1, if p.1 = key then h' else p.2)))

def holdInsertedB (pre post : State) (key : String) (h : Hold) : Bool :=
  isInsertionB pre.holds post.holds key h

/-- Post checks shared by Commit / Cancel / Expire. -/
def settleChecks (pre post : State) (key : String) (h' : Hold) (δ : String → Int)
    (feePool' : Int) : Checks :=
  [("post.balances", balancesChangedByB pre post δ),
   ("post.holds", holdReplacedB pre post key h'),
   ("post.feePool", decide (post.feePool = feePool')),
   ("post.now", decide (post.now = pre.now))]

/-- Post checks for an operation whose expected outcome is `ok`. -/
def effectChecks (pre : State) (op : Op) (post : State) : Checks :=
  match op with
  | .reserve key src dst amount =>
    [("post.balances",
        balancesChangedByB pre post (fun x => if x = src then -(amount + fee amount) else 0)),
     ("post.holds", holdInsertedB pre post key
        { src, dst, amount, fee := fee amount, expiresAt := pre.now + HOLD_TTL, status := .Held }),
     ("post.feePool", decide (post.feePool = pre.feePool)),
     ("post.now", decide (post.now = pre.now))]
  | .commit key =>
    match pre.holdAt key with
    | none => [("post.holds", false)]
    | some h => settleChecks pre post key { h with status := .Committed }
        (fun x => if x = h.dst then h.amount else 0) (pre.feePool + h.fee)
  | .cancel key =>
    match pre.holdAt key with
    | none => [("post.holds", false)]
    | some h => settleChecks pre post key { h with status := .Cancelled }
        (fun x => if x = h.src then h.amount + h.fee else 0) pre.feePool
  | .expire key =>
    match pre.holdAt key with
    | none => [("post.holds", false)]
    | some h => settleChecks pre post key { h with status := .Expired }
        (fun x => if x = h.src then h.amount + h.fee else 0) pre.feePool
  | .tick =>
    [("post.balances", decide (post.balances = pre.balances)),
     ("post.holds", decide (post.holds = pre.holds)),
     ("post.feePool", decide (post.feePool = pre.feePool)),
     ("post.now", decide (post.now = pre.now + 1))]

/-- All checks for one case. `failures (checks c) = []` iff `WF c.pre ∧ Spec c.pre c.op c.resp c.post`. -/
def checks (c : Case) : Checks :=
  let expected := outcome c.pre c.op
  [("pre.wf", wfB c.pre), ("resp.outcome", decide (c.resp = expected))] ++
    match expected with
    | .ok => effectChecks c.pre c.op c.post
    | _ => [("post.unchanged", decide (c.post = c.pre))]

end Ledger
