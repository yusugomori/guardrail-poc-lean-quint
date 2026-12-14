// -*- mode: Bluespec; -*-
//
// Point ledger with idempotent two-phase transfers (Reserve -> Commit | Cancel | Expire).
//
// Written from docs/DESIGN.md §4 (domain spec) and §5.2 (fixed Quint contract) only.
// Names of constants, types, state variables, actions and nondet bindings are part of the
// contract: they appear verbatim in ITF traces consumed by the Go conformance replayer.
//
// Every action is always enabled: a rejection (or replay) is a state-preserving transition
// that only sets `lastResult` (and the `ghostPrev*` snapshot of the pre-state). Rejected/replayed
// steps leave ALL compared state unchanged, including `now`, and also ghostDebits/ghostSettles.
module ledger {
  // ---------------------------------------------------------------------------
  // Constants (§4.1, must match examples/ledger/contract/constants.json)
  // ---------------------------------------------------------------------------
  pure val FEE_BPS = 300
  pure val FEE_DENOM = 10000
  pure val FEE_CAP = 5
  pure val MAX_AMOUNT = 1000000
  pure val HOLD_TTL = 3

  // Model instance (§5.2.1, with the documented deviations in examples/ledger/quint/README.md)
  pure val ACCOUNTS = Set("alice", "bob", "carol")
  // DEVIATION from the §5.2.1 literal (alice 100): alice starts with 200 so that a Reserve whose
  // ceil-fee exceeds FEE_CAP (amount >= 167, needs >= 172) is affordable from the initial state.
  // With alice 100 the cap could only matter for amount >= 167 but TOTAL_SUPPLY was 150, so the
  // `min(FEE_CAP, ..)` in feeOf never bound in any reachable state.
  pure val INIT_BALANCES = Map("alice" -> 200, "bob" -> 50, "carol" -> 0)
  pure val TOTAL_SUPPLY = ACCOUNTS.fold(0, (s, a) => s + INIT_BALANCES.get(a))   // = 250
  pure val KEYS = Set("k1", "k2", "k3")
  pure val SRC_DST = ACCOUNTS.union(Set("mallory"))                       // mallory is not registered
  // Sampling set for Reserve amounts. DEVIATION from the §5.2.1 literal `...union(1.to(140))`:
  // the set is boundary-biased (every §4.2 fee-table boundary, the cap-binding boundary 166/167,
  // exact balance / exact balance + 1 for alice and bob, one interior point per fee bucket).
  // Semantics are unchanged; only the sampling distribution differs.
  // See examples/ledger/quint/README.md.
  pure val AMOUNTS =
    Set(-1, 0, MAX_AMOUNT, MAX_AMOUNT + 1)                // InvalidAmount / valid but unaffordable
      .union(Set(1, 33, 34, 66, 67, 100, 101, 133, 134))  // §4.2 fee-table boundaries
      .union(Set(166, 167))                               // ceil-fee 5 (cap not binding) / ceil-fee 6 -> capped to 5
      .union(Set(10, 50, 80, 120, 150, 180))              // one interior point per fee bucket (180: cap binds)
      .union(Set(48, 49))                                 // bob: exact balance (48 + 2 = 50) / +1 -> InsufficientFunds
      .union(Set(195, 196))                               // alice: exact balance (195 + 5 = 200, cap binds) / +1

  // ---------------------------------------------------------------------------
  // Types (§5.2.1)
  // ---------------------------------------------------------------------------
  type HoldStatus = Held | Committed | Cancelled | Expired
  type Hold = { src: str, dst: str, amount: int, fee: int, expiresAt: int, status: HoldStatus }
  type Reason = KeyConflict | InvalidAmount | UnknownAccount | SameAccount
              | InsufficientFunds | UnknownKey | HoldNotActive | NotYetExpired
  type Result = Init | Ok | Replayed | Rejected(Reason)

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------
  // Compared against the Go implementation in conformance:
  var balances: str -> int
  var holds: str -> Hold
  var feePool: int
  var now: int
  var lastResult: Result
  // Ghosts (not compared; only used by invariants):
  var ghostDebits: str -> int    // number of successful Reserve per key
  var ghostSettles: str -> int   // number of successful Commit/Cancel/Expire per key
  // Snapshot of the compared state BEFORE the last step (set by every action; equal to the
  // initial state in `init`). Lets single-state invariants express two-state properties.
  var ghostPrevBalances: str -> int
  var ghostPrevHolds: str -> Hold
  var ghostPrevFeePool: int
  var ghostPrevNow: int

  // ---------------------------------------------------------------------------
  // Fee (§4.2): fee(a) = min(FEE_CAP, ceil(a * FEE_BPS / FEE_DENOM)), defined for 1 <= a <= MAX_AMOUNT
  // ---------------------------------------------------------------------------
  pure def feeOf(a: int): int =
    val ceilFee = (a * FEE_BPS + FEE_DENOM - 1) / FEE_DENOM
    if (ceilFee < FEE_CAP) ceilFee else FEE_CAP

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------
  def hasHold(key: str): bool = holds.keys().contains(key)
  def isAccount(a: str): bool = ACCOUNTS.contains(a)

  // Every action records the pre-state in the ghostPrev* variables.
  action savePrev: bool = all {
    ghostPrevBalances' = balances,
    ghostPrevHolds' = holds,
    ghostPrevFeePool' = feePool,
    ghostPrevNow' = now,
  }

  // A rejected / replayed step: all compared state (incl. now) and ghostDebits/ghostSettles unchanged;
  // only lastResult and the ghostPrev* snapshot are set.
  action unchangedWith(r: Result): bool = all {
    balances' = balances,
    holds' = holds,
    feePool' = feePool,
    now' = now,
    lastResult' = r,
    ghostDebits' = ghostDebits,
    ghostSettles' = ghostSettles,
    savePrev,
  }

  // ---------------------------------------------------------------------------
  // Initial state (§5.2.1)
  // ---------------------------------------------------------------------------
  action init = all {
    balances' = INIT_BALANCES,
    holds' = Map(),
    feePool' = 0,
    now' = 0,
    lastResult' = Init,
    ghostDebits' = KEYS.mapBy(_ => 0),
    ghostSettles' = KEYS.mapBy(_ => 0),
    ghostPrevBalances' = INIT_BALANCES,
    ghostPrevHolds' = Map(),
    ghostPrevFeePool' = 0,
    ghostPrevNow' = 0,
  }

  // ---------------------------------------------------------------------------
  // Operations (§4.4). The first matching line in the decision order wins.
  // ---------------------------------------------------------------------------

  // Reserve(key, src, dst, amount): hold amount + fee(amount) from src.
  action reserve(key: str, src: str, dst: str, amount: int): bool =
    if (hasHold(key))
      val h = holds.get(key)
      // 1. replayed regardless of status if (src,dst,amount) match, otherwise KeyConflict
      if (h.src == src and h.dst == dst and h.amount == amount) unchangedWith(Replayed)
      else unchangedWith(Rejected(KeyConflict))
    else if (amount < 1 or amount > MAX_AMOUNT) unchangedWith(Rejected(InvalidAmount))   // 2.
    else if (not(isAccount(src)) or not(isAccount(dst))) unchangedWith(Rejected(UnknownAccount))   // 3.
    else if (src == dst) unchangedWith(Rejected(SameAccount))   // 4.
    else
      // fee is computed only after amount validation
      val fee = feeOf(amount)
      if (balances.get(src) < amount + fee) unchangedWith(Rejected(InsufficientFunds))   // 5. (exact balance succeeds)
      else all {   // 6. ok
        balances' = balances.set(src, balances.get(src) - (amount + fee)),
        holds' = holds.put(key, { src: src, dst: dst, amount: amount, fee: fee, expiresAt: now + HOLD_TTL, status: Held }),
        feePool' = feePool,
        now' = now,
        lastResult' = Ok,
        ghostDebits' = ghostDebits.setBy(key, n => n + 1),
        ghostSettles' = ghostSettles,
        savePrev,
      }

  // Client retry of a Reserve: re-sends the parameters stored in the existing hold.
  // Its domain is holds.keys() (the `step` branch picks key from there), so `key` always exists.
  action retryReserve(key: str): bool = all {
    hasHold(key),
    val h = holds.get(key)
    reserve(key, h.src, h.dst, h.amount),
  }

  // Commit(key): finalize. Allowed after the deadline as long as the hold is still Held.
  action commit(key: str): bool =
    if (not(hasHold(key))) unchangedWith(Rejected(UnknownKey))   // 1.
    else
      val h = holds.get(key)
      if (h.status == Committed) unchangedWith(Replayed)   // 2.
      else if (h.status != Held) unchangedWith(Rejected(HoldNotActive))   // 3.
      else all {   // 4. ok
        balances' = balances.set(h.dst, balances.get(h.dst) + h.amount),
        holds' = holds.set(key, { ...h, status: Committed }),
        feePool' = feePool + h.fee,
        now' = now,
        lastResult' = Ok,
        ghostDebits' = ghostDebits,
        ghostSettles' = ghostSettles.setBy(key, n => n + 1),
        savePrev,
      }

  // Cancel(key): client cancellation, refunds amount + fee to src.
  action cancel(key: str): bool =
    if (not(hasHold(key))) unchangedWith(Rejected(UnknownKey))   // 1.
    else
      val h = holds.get(key)
      if (h.status == Cancelled) unchangedWith(Replayed)   // 2.
      else if (h.status != Held) unchangedWith(Rejected(HoldNotActive))   // 3.
      else all {   // 4. ok
        balances' = balances.set(h.src, balances.get(h.src) + h.amount + h.fee),
        holds' = holds.set(key, { ...h, status: Cancelled }),
        feePool' = feePool,
        now' = now,
        lastResult' = Ok,
        ghostDebits' = ghostDebits,
        ghostSettles' = ghostSettles.setBy(key, n => n + 1),
        savePrev,
      }

  // Expire(key): sweeper release after the deadline. NOT idempotent (no replayed outcome).
  // The status check comes BEFORE the deadline check.
  action expire(key: str): bool =
    if (not(hasHold(key))) unchangedWith(Rejected(UnknownKey))   // 1.
    else
      val h = holds.get(key)
      if (h.status != Held) unchangedWith(Rejected(HoldNotActive)) else if (now < h.expiresAt) unchangedWith(Rejected(NotYetExpired))   // 2. 3.
      else all {   // 4. ok
        balances' = balances.set(h.src, balances.get(h.src) + h.amount + h.fee),
        holds' = holds.set(key, { ...h, status: Expired }),
        feePool' = feePool,
        now' = now,
        lastResult' = Ok,
        ghostDebits' = ghostDebits,
        ghostSettles' = ghostSettles.setBy(key, n => n + 1),
        savePrev,
      }

  // Tick: logical clock advances by one; always ok.
  action tick: bool = all {
    balances' = balances,
    holds' = holds,
    feePool' = feePool,
    now' = now + 1,
    lastResult' = Ok,
    ghostDebits' = ghostDebits,
    ghostSettles' = ghostSettles,
    savePrev,
  }

  // ---------------------------------------------------------------------------
  // Step (§5.2.2): every branch calls exactly one of the 6 contracted actions directly (no
  // wrapper), so mbt::actionTaken is one of reserve/retryReserve/commit/cancel/expire/tick, and
  // the nondet names are exactly key/src/dst/amount (same name => same type).
  //
  // DEVIATION (sampling only, see README): `any` picks uniformly among its ENABLED branches, so
  // the §5.2.2 branches are kept verbatim (they produce every rejection reason, incl.
  // UnknownKey) and extra branches calling the same actions bias the distribution towards
  // meaningful steps: a Reserve that can succeed, commit/cancel/expire on recorded keys, expire
  // on expirable holds, and a second `tick` so that holds actually reach their deadline.
  // Every transition the extra branches produce can also be produced by the verbatim branches.
  // ---------------------------------------------------------------------------
  def activeKeys: Set[str] = holds.keys().filter(k => holds.get(k).status == Held)
  def expirableKeys: Set[str] = activeKeys.filter(k => now >= holds.get(k).expiresAt)
  def fundedAccounts: Set[str] = ACCOUNTS.filter(a => balances.get(a) > 0)
  def affordableAmounts(src: str): Set[int] =
    AMOUNTS.filter(a => 1 <= a and a <= MAX_AMOUNT and a + feeOf(a) <= balances.get(src))

  action step = any {
    // --- §5.2.2 branches (verbatim) ---
    nondet key = KEYS.oneOf()
    nondet src = SRC_DST.oneOf()
    nondet dst = SRC_DST.oneOf()
    nondet amount = AMOUNTS.oneOf()
    reserve(key, src, dst, amount),
    nondet key = holds.keys().oneOf()     // branch disabled when holds is empty
    retryReserve(key),
    nondet key = KEYS.oneOf()
    commit(key),
    nondet key = KEYS.oneOf()
    cancel(key),
    nondet key = KEYS.oneOf()
    expire(key),
    tick,
    // --- bias branches (same actions; each is disabled when its pick set is empty) ---
    nondet key = KEYS.exclude(holds.keys()).oneOf()       // fresh key
    nondet src = fundedAccounts.oneOf()
    nondet dst = ACCOUNTS.exclude(Set(src)).oneOf()
    nondet amount = affordableAmounts(src).oneOf()        // -> ok (incl. exact balance, capped fee)
    reserve(key, src, dst, amount),
    nondet key = holds.keys().oneOf()                     // client re-send of a recorded key:
    nondet src = Set(holds.get(key).src).oneOf()          // same (src, amount), dst equal -> Replayed,
    nondet dst = ACCOUNTS.exclude(Set(src)).oneOf()       // dst different -> KeyConflict
    nondet amount = Set(holds.get(key).amount).oneOf()
    reserve(key, src, dst, amount),
    nondet key = holds.keys().oneOf()
    commit(key),
    nondet key = holds.keys().oneOf()
    cancel(key),
    nondet key = holds.keys().oneOf()
    expire(key),
    // Race window (Held and now >= expiresAt): Expire wins (2 branches: most holds are settled
    // before their deadline) ... or Commit wins after the deadline. Either way the loser later
    // gets HoldNotActive from the holds.keys() branches above.
    nondet key = expirableKeys.oneOf()
    expire(key),
    nondet key = expirableKeys.oneOf()
    expire(key),
    nondet key = expirableKeys.oneOf()
    commit(key),
    tick,                                                 // 3 ticks in total, so holds reach their deadline
    tick,
  }

  // ---------------------------------------------------------------------------
  // Invariants (§5.2.3)
  // ---------------------------------------------------------------------------
  def sumBalances: int = balances.keys().fold(0, (s, a) => s + balances.get(a))
  def heldTotal: int = holds.keys().fold(0, (s, k) =>
    val h = holds.get(k)
    if (h.status == Held) s + h.amount + h.fee else s)

  invariant conservation = sumBalances + heldTotal + feePool == TOTAL_SUPPLY

  invariant noOverdraft = ACCOUNTS.forall(a => balances.get(a) >= 0)

  invariant feePoolNonNeg = feePool >= 0

  invariant holdsWellFormed = holds.keys().forall(k =>
    val h = holds.get(k)
    and {
      h.src != h.dst,
      isAccount(h.src),
      isAccount(h.dst),
      1 <= h.amount,
      h.amount <= MAX_AMOUNT,
      h.fee == feeOf(h.amount),
      h.expiresAt <= now + HOLD_TTL,
    })

  invariant debitAtMostOnce = KEYS.forall(k => ghostDebits.get(k) <= 1)

  invariant settleAtMostOnce = KEYS.forall(k => ghostSettles.get(k) <= 1)

  invariant settledIffTerminal = KEYS.forall(k =>
    if (hasHold(k)) ((holds.get(k).status != Held) iff (ghostSettles.get(k) == 1))
    else ghostDebits.get(k) == 0)

  invariant expiredOnlyAfterDeadline = holds.keys().forall(k =>
    holds.get(k).status == Expired implies holds.get(k).expiresAt <= now)

  // Two-state properties over (ghostPrev*, current state), i.e. over the last step.
  def isNonOk(r: Result): bool = match r {
    | Replayed => true
    | Rejected(_) => true
    | _ => false
  }
  def unchangedSincePrev: bool = and {
    balances == ghostPrevBalances,
    holds == ghostPrevHolds,
    feePool == ghostPrevFeePool,
  }

  // §4.4: a replayed/rejected step changes nothing, including `now`.
  invariant nonOkUnchanged = isNonOk(lastResult) implies (unchangedSincePrev and now == ghostPrevNow)

  // §4.3/§4.4: `now` only moves by a Tick: +1, ok, and nothing else changes.
  invariant tickOnlyAdvancesNow = now == ghostPrevNow or (and {
    now == ghostPrevNow + 1,
    lastResult == Ok,
    unchangedSincePrev,
  })

  // §4.3: holds are never deleted, their parameters never change, and terminal holds are frozen.
  invariant holdsMonotone = ghostPrevHolds.keys().forall(k =>
    val p = ghostPrevHolds.get(k)
    and {
      holds.keys().contains(k),
      { ...holds.get(k), status: p.status } == p,
      p.status != Held implies holds.get(k) == p,
    })

  // ---------------------------------------------------------------------------
  // Observations (§5.2.4): non-vacuity witnesses, each must be reachable.
  // ---------------------------------------------------------------------------
  def someHoldWithStatus(st: HoldStatus): bool = holds.keys().exists(k => holds.get(k).status == st)

  observation obsCommitted = someHoldWithStatus(Committed)
  observation obsCancelled = someHoldWithStatus(Cancelled)
  observation obsExpired = someHoldWithStatus(Expired)
  observation obsReplayed = lastResult == Replayed
  observation obsRaceWindow = holds.keys().exists(k => holds.get(k).status == Held and now >= holds.get(k).expiresAt)
  observation obsFeeCap = holds.keys().exists(k => holds.get(k).fee == FEE_CAP)
  // The cap actually binds: ceil(amount * FEE_BPS / FEE_DENOM) > FEE_CAP  <=>  amount * FEE_BPS > FEE_CAP * FEE_DENOM
  // (amount >= 167). obsFeeCap alone is already hit at 134..166, where min(FEE_CAP, ..) is irrelevant.
  observation obsFeeCapBinds = holds.keys().exists(k => holds.get(k).amount * FEE_BPS > FEE_CAP * FEE_DENOM)
  observation obsBalanceZero = ACCOUNTS.exists(a => balances.get(a) == 0 and holds.keys().exists(k => holds.get(k).src == a))

  observation obsKeyConflict = lastResult == Rejected(KeyConflict)
  observation obsInvalidAmount = lastResult == Rejected(InvalidAmount)
  observation obsUnknownAccount = lastResult == Rejected(UnknownAccount)
  observation obsSameAccount = lastResult == Rejected(SameAccount)
  observation obsInsufficientFunds = lastResult == Rejected(InsufficientFunds)
  observation obsUnknownKey = lastResult == Rejected(UnknownKey)
  observation obsHoldNotActive = lastResult == Rejected(HoldNotActive)
  observation obsNotYetExpired = lastResult == Rejected(NotYetExpired)
}
