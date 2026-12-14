import Guardrail.List
/-!
# Ledger — types and constants  [HUMAN-OWNED SPEC, DESIGN §4.1 / §4.3]

Amounts, balances, times are `Int` on purpose (no `Nat` saturation hiding an overdraft).
-/
namespace Ledger

/-! ## Constants (must equal `examples/ledger/contract/constants.json`) -/

def FEE_BPS : Int := 300
def FEE_DENOM : Int := 10000
def FEE_CAP : Int := 5
def MAX_AMOUNT : Int := 1000000
def HOLD_TTL : Int := 3

/-! ## State -/

/-- `Held` is the only non-terminal status. -/
inductive Status where
  | Held
  | Committed
  | Cancelled
  | Expired
  deriving DecidableEq, Repr

/-- A hold (reservation) created by `Reserve`; stored under its idempotency key. -/
structure Hold where
  src : String
  dst : String
  amount : Int
  fee : Int
  expiresAt : Int
  status : Status
  deriving DecidableEq, Repr

/-- Ledger state. Maps are association lists; canonical form = keys strictly ascending
(byte order, = Lean's `String` `<`), which `WF` requires. -/
structure State where
  /-- logical time; only `Tick` advances it -/
  now : Int
  /-- collected fees -/
  feePool : Int
  /-- `(account, available balance)`; held funds are NOT included -/
  balances : List (String × Int)
  /-- `(key, hold)`; holds are never deleted -/
  holds : List (String × Hold)
  deriving DecidableEq, Repr

/-! ## Operations and responses -/

inductive Op where
  | reserve (key src dst : String) (amount : Int)
  | commit (key : String)
  | cancel (key : String)
  | expire (key : String)
  | tick
  deriving DecidableEq, Repr

inductive Reason where
  | KeyConflict
  | InvalidAmount
  | UnknownAccount
  | SameAccount
  | InsufficientFunds
  | UnknownKey
  | HoldNotActive
  | NotYetExpired
  deriving DecidableEq, Repr

/-- `outcome ∈ {ok, replayed, rejected}`; a reason exists exactly for `rejected`. -/
inductive Resp where
  | ok
  | replayed
  | rejected (reason : Reason)
  deriving DecidableEq, Repr

/-- One oracle case: `(pre, op) ↦ (resp, post)`. -/
structure Case where
  pre : State
  op : Op
  resp : Resp
  post : State
  deriving DecidableEq, Repr

/-! ## Read-only views of a state -/

/-- Account ids, in stored order. -/
def State.accounts (s : State) : List String := Guardrail.keys s.balances

/-- Hold keys, in stored order. -/
def State.holdKeys (s : State) : List String := Guardrail.keys s.holds

/-- Balance of account `a` (`none` if the account does not exist). -/
def State.balanceOf (s : State) (a : String) : Option Int := Guardrail.lookup a s.balances

/-- Balance of account `a`, `0` if unknown (only consulted after `a ∈ s.accounts` is checked). -/
def State.balance (s : State) (a : String) : Int := (s.balanceOf a).getD 0

/-- Hold stored under key `k` (`none` if the key is unknown). -/
def State.holdAt (s : State) (k : String) : Option Hold := Guardrail.lookup k s.holds

end Ledger
