// -*- mode: Bluespec; -*-
//
// Scenario tests for the ledger model (DESIGN.md §5.2.5). Run with:
//   npx quint test examples/ledger/quint/ledger_test.qnt
module ledger_test {
  import ledger.* from "./ledger"

  // Snapshot helpers
  def bal(a: str): int = balances.get(a)
  def statusOf(k: str): HoldStatus = holds.get(k).status
  // State-preservation helper for rejected/replayed steps.
  def sameAsInitBalances: bool = balances == INIT_BALANCES
  // Initial balance of an account (alice 200, bob 50, carol 0).
  def init0(a: str): int = INIT_BALANCES.get(a)

  // §4.2 fee table boundaries: 1,33,34,66,67,100,101,133,134,MAX_AMOUNT
  run feeTableTest =
    init.expect(and {
      feeOf(1) == 1,
      feeOf(33) == 1,
      feeOf(34) == 2,
      feeOf(66) == 2,
      feeOf(67) == 3,
      feeOf(100) == 3,
      feeOf(101) == 4,
      feeOf(133) == 4,
      feeOf(134) == 5,
      feeOf(MAX_AMOUNT) == FEE_CAP,
    })

  // A Reserve retried with identical parameters is `replayed` (any status), and changes nothing.
  run reserveRetryReplayedTest =
    init
      .then(reserve("k1", "alice", "bob", 10))
      .expect(and {
        lastResult == Ok,
        bal("alice") == init0("alice") - 11,
        holds.get("k1") == { src: "alice", dst: "bob", amount: 10, fee: 1, expiresAt: 3, status: Held },
        ghostDebits.get("k1") == 1,
      })
      .then(retryReserve("k1"))
      .expect(and {
        lastResult == Replayed,
        bal("alice") == init0("alice") - 11,
        statusOf("k1") == Held,
        ghostDebits.get("k1") == 1,
      })
      .then(reserve("k1", "alice", "bob", 10))
      .expect(and { lastResult == Replayed, bal("alice") == init0("alice") - 11, ghostDebits.get("k1") == 1 })
      .then(commit("k1"))
      .expect(and { lastResult == Ok, bal("bob") == init0("bob") + 10, feePool == 1 })
      // still replayed after the hold is terminal
      .then(retryReserve("k1"))
      .expect(and {
        lastResult == Replayed,
        bal("alice") == init0("alice") - 11,
        bal("bob") == init0("bob") + 10,
        feePool == 1,
        statusOf("k1") == Committed,
        ghostDebits.get("k1") == 1,
      })

  // Same key, different parameters -> KeyConflict, state unchanged.
  run keyConflictTest =
    init
      .then(reserve("k1", "alice", "bob", 10))
      .expect(lastResult == Ok)
      .then(reserve("k1", "alice", "bob", 11))
      .expect(and { lastResult == Rejected(KeyConflict), bal("alice") == init0("alice") - 11, holds.get("k1").amount == 10 })
      .then(reserve("k1", "alice", "carol", 10))
      .expect(and { lastResult == Rejected(KeyConflict), bal("alice") == init0("alice") - 11, holds.get("k1").dst == "bob" })
      .then(reserve("k1", "bob", "alice", 10))
      .expect(and { lastResult == Rejected(KeyConflict), bal("bob") == init0("bob"), holds.get("k1").src == "alice" })
      // key check precedes amount validation
      .then(reserve("k1", "alice", "bob", 0))
      .expect(lastResult == Rejected(KeyConflict))

  // After the deadline: Commit wins, then Expire is HoldNotActive; re-Commit is replayed.
  run commitThenExpireTest =
    init
      .then(reserve("k1", "alice", "bob", 40))      // fee 2, expiresAt 3
      .expect(and { lastResult == Ok, bal("alice") == init0("alice") - 42 })
      .then(3.reps(_ => tick))
      .expect(and { now == 3, statusOf("k1") == Held })
      .then(commit("k1"))
      .expect(and {
        lastResult == Ok,
        statusOf("k1") == Committed,
        bal("alice") == init0("alice") - 42,
        bal("bob") == init0("bob") + 40,
        feePool == 2,
        ghostSettles.get("k1") == 1,
      })
      .then(expire("k1"))
      .expect(and {
        lastResult == Rejected(HoldNotActive),
        statusOf("k1") == Committed,
        bal("alice") == init0("alice") - 42,
        ghostSettles.get("k1") == 1,
      })
      .then(commit("k1"))
      .expect(and { lastResult == Replayed, bal("bob") == init0("bob") + 40, feePool == 2 })
      .then(cancel("k1"))
      .expect(lastResult == Rejected(HoldNotActive))

  // After the deadline: Expire wins (full refund incl. fee), then Commit is HoldNotActive.
  run expireThenCommitTest =
    init
      .then(reserve("k1", "alice", "bob", 40))
      .expect(lastResult == Ok)
      .then(3.reps(_ => tick))
      .then(expire("k1"))
      .expect(and {
        lastResult == Ok,
        statusOf("k1") == Expired,
        sameAsInitBalances,
        feePool == 0,
        ghostSettles.get("k1") == 1,
      })
      .then(commit("k1"))
      .expect(and { lastResult == Rejected(HoldNotActive), statusOf("k1") == Expired, sameAsInitBalances, feePool == 0 })
      // Expire is not idempotent: a second Expire is HoldNotActive, not replayed
      .then(expire("k1"))
      .expect(and { lastResult == Rejected(HoldNotActive), sameAsInitBalances, ghostSettles.get("k1") == 1 })

  // Expire before the deadline is NotYetExpired; at now == expiresAt it succeeds.
  run expireBeforeDeadlineTest =
    init
      .then(expire("k1"))
      .expect(lastResult == Rejected(UnknownKey))
      .then(reserve("k1", "alice", "bob", 10))
      .expect(lastResult == Ok)
      .then(expire("k1"))
      .expect(and { lastResult == Rejected(NotYetExpired), statusOf("k1") == Held, bal("alice") == init0("alice") - 11, now == 0 })
      .then(2.reps(_ => tick))
      .then(expire("k1"))
      .expect(and { lastResult == Rejected(NotYetExpired), statusOf("k1") == Held, now == 2 })
      .then(tick)
      .then(expire("k1"))
      .expect(and { lastResult == Ok, statusOf("k1") == Expired, sameAsInitBalances })

  // alice (200) can send exactly 195: fee(195) = min(5, ceil(5.85)) = 5, i.e. the cap binds (without
  // the cap the fee would be 6 and 195 would be InsufficientFunds). 196 (+5 = 201) is
  // InsufficientFunds and is not recorded. After the commit bob (245) can send exactly 240 (capped fee).
  run exactBalanceTest =
    init
      .then(reserve("k1", "alice", "bob", 196))
      .expect(and {
        lastResult == Rejected(InsufficientFunds),
        sameAsInitBalances,
        holds.keys() == Set(),
        ghostDebits.get("k1") == 0,
      })
      .then(reserve("k1", "alice", "bob", 195))
      .expect(and {
        lastResult == Ok,
        bal("alice") == 0,
        holds.get("k1") == { src: "alice", dst: "bob", amount: 195, fee: 5, expiresAt: 3, status: Held },
      })
      .then(commit("k1"))
      .expect(and { lastResult == Ok, bal("alice") == 0, bal("bob") == 245, feePool == 5 })
      .then(reserve("k2", "bob", "carol", 241))
      .expect(and { lastResult == Rejected(InsufficientFunds), bal("bob") == 245, not(holds.keys().contains("k2")) })
      .then(reserve("k2", "bob", "carol", 240))
      .expect(and { lastResult == Ok, bal("bob") == 0, holds.get("k2").fee == FEE_CAP })

  // Cancel refunds amount AND fee; re-Cancel is replayed; Commit/Expire afterwards are HoldNotActive.
  run cancelRefundsFeeTest =
    init
      .then(reserve("k2", "bob", "carol", 34))      // fee 2
      .expect(and { lastResult == Ok, bal("bob") == init0("bob") - 36 })
      .then(cancel("k2"))
      .expect(and {
        lastResult == Ok,
        statusOf("k2") == Cancelled,
        sameAsInitBalances,
        feePool == 0,
        ghostSettles.get("k2") == 1,
      })
      .then(cancel("k2"))
      .expect(and { lastResult == Replayed, sameAsInitBalances, ghostSettles.get("k2") == 1 })
      .then(commit("k2"))
      .expect(and { lastResult == Rejected(HoldNotActive), sameAsInitBalances, feePool == 0 })
      .then(3.reps(_ => tick))
      .then(expire("k2"))
      .expect(and { lastResult == Rejected(HoldNotActive), sameAsInitBalances })
      .then(cancel("k9"))
      .expect(lastResult == Rejected(UnknownKey))
}
