module ledger {
  pure val FEE_BPS = 300
  pure val FEE_CAP = 5
  pure val MAX_AMOUNT = 1000000
  pure val HOLD_TTL = 3
  pure val ACCOUNTS = Set("alice", "bob", "carol")
  pure val KEYS = Set("k1", "k2", "k3")
  pure val INIT_BALANCES = Map("alice" -> 100, "bob" -> 50, "carol" -> 0)

  type HoldStatus = Held | Committed | Cancelled | Expired
  type Hold = { src: str, dst: str, amount: int, fee: int, expiresAt: int, status: HoldStatus }
  type Reason = KeyConflict | InvalidAmount | UnknownAccount | SameAccount | InsufficientFunds | UnknownKey | HoldNotActive | NotYetExpired
  type Result = Init | Ok | Replayed | Rejected(Reason)

  var balances: str -> int
  var holds: str -> Hold
  var feePool: int
  var now: int
  var lastResult: Result

  pure def feeOf(a: int): int = { val c = (a * FEE_BPS + 9999) / 10000 if (c < FEE_CAP) c else FEE_CAP }

  action init = all { balances' = INIT_BALANCES, holds' = Map(), feePool' = 0, now' = 0, lastResult' = Init }
  action unchangedWith(r: Result): bool = all { balances' = balances, holds' = holds, feePool' = feePool, now' = now, lastResult' = r }

  action reserve(key: str, src: str, dst: str, amount: int): bool =
    if (holds.keys().contains(key))
      val h = holds.get(key)
      if (h.src == src and h.dst == dst and h.amount == amount) unchangedWith(Replayed) else unchangedWith(Rejected(KeyConflict))
    else if (amount < 1 or amount > MAX_AMOUNT) unchangedWith(Rejected(InvalidAmount))
    else if (not(balances.keys().contains(src)) or not(balances.keys().contains(dst))) unchangedWith(Rejected(UnknownAccount))
    else if (src == dst) unchangedWith(Rejected(SameAccount))
    else if (balances.get(src) < amount + feeOf(amount)) unchangedWith(Rejected(InsufficientFunds))
    else all {
      balances' = balances.set(src, balances.get(src) - amount - feeOf(amount)),
      holds' = holds.put(key, { src: src, dst: dst, amount: amount, fee: feeOf(amount), expiresAt: now + HOLD_TTL, status: Held }),
      feePool' = feePool, now' = now, lastResult' = Ok,
    }

  action commit(key: str): bool =
    if (not(holds.keys().contains(key))) unchangedWith(Rejected(UnknownKey))
    else val h = holds.get(key)
      if (h.status == Committed) unchangedWith(Replayed)
      else if (h.status != Held) unchangedWith(Rejected(HoldNotActive))
      else all {
        balances' = balances.set(h.dst, balances.get(h.dst) + h.amount),
        holds' = holds.set(key, { ...h, status: Committed }),
        feePool' = feePool + h.fee, now' = now, lastResult' = Ok,
      }

  action retryReserve(key: str): bool = all { holds.keys().contains(key), val h = holds.get(key) reserve(key, h.src, h.dst, h.amount) }
  action tick: bool = all { balances' = balances, holds' = holds, feePool' = feePool, now' = now + 1, lastResult' = Ok }

  action step = any {
    nondet key = KEYS.oneOf()
    nondet src = ACCOUNTS.union(Set("mallory")).oneOf()
    nondet dst = ACCOUNTS.oneOf()
    nondet amount = Set(0, MAX_AMOUNT + 1).union(1.to(140)).oneOf()
    reserve(key, src, dst, amount),
    nondet key = KEYS.oneOf()
    commit(key),
    nondet key = holds.keys().oneOf()
    retryReserve(key),
    tick,
  }

  def heldTotal = holds.keys().fold(0, (s, k) => if (holds.get(k).status == Held) s + holds.get(k).amount + holds.get(k).fee else s)
  invariant conservation = ACCOUNTS.fold(0, (s, a) => s + balances.get(a)) + heldTotal + feePool == 150
  invariant noOverdraft = ACCOUNTS.forall(a => balances.get(a) >= 0)
  observation someCommitted = holds.keys().exists(k => holds.get(k).status == Committed)
  observation someInsufficient = lastResult == Rejected(InsufficientFunds)
}
