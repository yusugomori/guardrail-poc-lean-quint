package ledger

import (
	"fmt"
	"math/rand/v2"
	"sync"
	"testing"
)

func TestFeeTable(t *testing.T) {
	for _, c := range []struct{ a, fee int64 }{
		{1, 1}, {33, 1}, {34, 2}, {66, 2}, {67, 3}, {100, 3}, {101, 4}, {133, 4}, {134, 5}, {MaxAmount, 5},
	} {
		if got := Fee(c.a); got != c.fee {
			t.Errorf("Fee(%d) = %d, want %d", c.a, got, c.fee)
		}
	}
}

func total(s Snapshot) int64 {
	var sum int64
	for _, b := range s.Balances {
		sum += b
	}
	for _, h := range s.Holds {
		if h.Status == Held {
			sum += h.Amount + h.Fee
		}
	}
	return sum + s.FeePool
}

func newSvc() (*Service, *ManualClock) {
	clk := &ManualClock{}
	return New(map[string]int64{"alice": 100, "bob": 50, "carol": 0}, clk), clk
}

func expect(t *testing.T, what string, r Result, o Outcome, reason Reason) {
	t.Helper()
	if r.Outcome != o || r.Reason != reason {
		t.Errorf("%s = %s/%s, want %s/%s", what, r.Outcome, r.Reason, o, reason)
	}
	if (o == OutcomeRejected) != (r.Hold == nil) {
		t.Errorf("%s: hold presence wrong: %+v", what, r.Hold)
	}
}

func TestReserveRules(t *testing.T) {
	s, _ := newSvc()
	expect(t, "invalid 0", s.Reserve("k", "alice", "bob", 0), OutcomeRejected, InvalidAmount)
	expect(t, "invalid max+1", s.Reserve("k", "alice", "bob", MaxAmount+1), OutcomeRejected, InvalidAmount)
	expect(t, "unknown", s.Reserve("k", "alice", "mallory", 1), OutcomeRejected, UnknownAccount)
	expect(t, "unknown before same", s.Reserve("k", "mallory", "mallory", 1), OutcomeRejected, UnknownAccount)
	expect(t, "same", s.Reserve("k", "alice", "alice", 1), OutcomeRejected, SameAccount)
	expect(t, "insufficient", s.Reserve("k", "alice", "bob", 98), OutcomeRejected, InsufficientFunds)
	if len(s.Snapshot().Holds) != 0 {
		t.Fatal("rejections must not record the key")
	}
	r := s.Reserve("k", "alice", "bob", 97) // 97 + 3 == 100 exactly
	expect(t, "exact", r, OutcomeOK, "")
	if r.Hold.Fee != 3 || r.Hold.ExpiresAt != HoldTTL || r.Hold.Status != Held {
		t.Errorf("hold = %+v", r.Hold)
	}
	if b, _ := s.Balance("alice"); b != 0 {
		t.Errorf("alice = %d", b)
	}
	expect(t, "retry", s.Reserve("k", "alice", "bob", 97), OutcomeReplayed, "")
	expect(t, "conflict", s.Reserve("k", "alice", "bob", 1), OutcomeRejected, KeyConflict)
	expect(t, "conflict before invalid", s.Reserve("k", "x", "y", -1), OutcomeRejected, KeyConflict)
}

func TestCommitThenExpire(t *testing.T) {
	s, clk := newSvc()
	s.Reserve("k1", "alice", "bob", 10)
	expect(t, "expire early", s.Expire("k1"), OutcomeRejected, NotYetExpired)
	clk.Advance(HoldTTL)
	expect(t, "commit late", s.Commit("k1"), OutcomeOK, "")
	expect(t, "expire after commit", s.Expire("k1"), OutcomeRejected, HoldNotActive)
	expect(t, "commit again", s.Commit("k1"), OutcomeReplayed, "")
	expect(t, "cancel after commit", s.Cancel("k1"), OutcomeRejected, HoldNotActive)
	snap := s.Snapshot()
	if snap.Balances["bob"] != 60 || snap.FeePool != 1 || snap.Balances["alice"] != 89 || total(snap) != 150 {
		t.Errorf("snapshot = %+v", snap)
	}
	expect(t, "unknown", s.Commit("zz"), OutcomeRejected, UnknownKey)
}

func TestExpireThenCommitAndCancel(t *testing.T) {
	s, clk := newSvc()
	s.Reserve("k1", "alice", "bob", 50)
	s.Reserve("k2", "alice", "carol", 10)
	clk.Advance(5)
	if rs := s.SweepExpired(); len(rs) != 2 || rs[0].Hold.Key != "k1" || rs[1].Hold.Key != "k2" {
		t.Fatalf("sweep = %+v", rs)
	}
	expect(t, "commit after expire", s.Commit("k1"), OutcomeRejected, HoldNotActive)
	expect(t, "expire again", s.Expire("k1"), OutcomeRejected, HoldNotActive)
	if b, _ := s.Balance("alice"); b != 100 {
		t.Errorf("alice = %d (fee must be refunded)", b)
	}
	s.Reserve("k3", "bob", "alice", 40)
	expect(t, "cancel", s.Cancel("k3"), OutcomeOK, "")
	expect(t, "cancel again", s.Cancel("k3"), OutcomeReplayed, "")
	if b, _ := s.Balance("bob"); b != 50 {
		t.Errorf("bob = %d (cancel refunds fee)", b)
	}
	if len(s.SweepExpired()) != 0 {
		t.Error("nothing left to sweep")
	}
}

func TestRestore(t *testing.T) {
	clk := &ManualClock{T: 4}
	snap := Snapshot{Now: 4, FeePool: 2, Balances: map[string]int64{"a": 1, "b": 2},
		Holds: map[string]Hold{"k": {Src: "a", Dst: "b", Amount: 5, Fee: 1, ExpiresAt: 2, Status: Held}}}
	s, err := Restore(snap, clk)
	if err != nil {
		t.Fatal(err)
	}
	got := s.Snapshot()
	if got.Holds["k"].Key != "k" || got.FeePool != 2 || got.Now != 4 {
		t.Errorf("restored = %+v", got)
	}
	// snapshot is a deep copy
	got.Balances["a"] = 99
	if b, _ := s.Balance("a"); b != 1 {
		t.Error("Snapshot must not alias internal state")
	}
	if _, err := Restore(snap, &ManualClock{T: 3}); err == nil {
		t.Error("clock mismatch: want error")
	}
	bad := snap
	bad.Holds = map[string]Hold{"k": {Key: "other", Status: Held}}
	if _, err := Restore(bad, clk); err == nil {
		t.Error("key mismatch: want error")
	}
	bad.Holds = map[string]Hold{"k": {Status: "Bogus"}}
	if _, err := Restore(bad, clk); err == nil {
		t.Error("bad status: want error")
	}
}

// TestConcurrentConservation is informal (DESIGN §6.3/§8.5): hammer the
// service concurrently, then check conservation and at-most-once settlement.
// Its main value is under `go test -race`.
func TestConcurrentConservation(t *testing.T) {
	const (
		workers = 8
		opsEach = 3000
		nKeys   = 64
	)
	accounts := map[string]int64{"a0": 5000, "a1": 5000, "a2": 500, "a3": 0}
	var initial int64
	for _, b := range accounts {
		initial += b
	}
	clk := &ManualClock{}
	s := New(accounts, clk)
	names := []string{"a0", "a1", "a2", "a3", "nobody"}

	var mu sync.Mutex
	reserved := map[string]int{}
	settled := map[string]int{}
	record := func(m map[string]int, r Result) {
		if r.Outcome == OutcomeOK && r.Hold != nil {
			mu.Lock()
			m[r.Hold.Key]++
			mu.Unlock()
		}
	}

	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			rng := rand.New(rand.NewPCG(uint64(w), 99))
			for i := 0; i < opsEach; i++ {
				key := fmt.Sprintf("k%d", rng.IntN(nKeys))
				switch rng.IntN(10) {
				case 0, 1, 2, 3:
					r := s.Reserve(key, names[rng.IntN(len(names))], names[rng.IntN(len(names))], int64(rng.IntN(300)))
					record(reserved, r)
				case 4, 5:
					record(settled, s.Commit(key))
				case 6:
					record(settled, s.Cancel(key))
				case 7:
					record(settled, s.Expire(key))
				case 8:
					for _, r := range s.SweepExpired() {
						record(settled, r)
					}
				case 9:
					clk.Advance(1)
					_ = s.Snapshot()
				}
			}
		}(w)
	}
	wg.Wait()

	snap := s.Snapshot()
	if got := total(snap); got != initial {
		t.Errorf("total = %d, want %d", got, initial)
	}
	for a, b := range snap.Balances {
		if b < 0 {
			t.Errorf("balance %s = %d < 0", a, b)
		}
	}
	for k, n := range reserved {
		if n > 1 {
			t.Errorf("key %s debited %d times", k, n)
		}
	}
	terminal := 0
	for k, h := range snap.Holds {
		if settled[k] > 1 {
			t.Errorf("key %s settled %d times", k, settled[k])
		}
		if (h.Status != Held) != (settled[k] == 1) {
			t.Errorf("key %s: status %s but settled %d times", k, h.Status, settled[k])
		}
		if reserved[k] != 1 {
			t.Errorf("key %s present but reserved %d times", k, reserved[k])
		}
		if h.Status != Held {
			terminal++
		}
	}
	for k := range settled {
		if _, ok := snap.Holds[k]; !ok {
			t.Errorf("settled unknown key %s", k)
		}
	}
	if len(snap.Holds) == 0 || terminal == 0 {
		t.Errorf("test is vacuous: %d holds, %d terminal", len(snap.Holds), terminal)
	}
	t.Logf("holds=%d terminal=%d feePool=%d now=%d", len(snap.Holds), terminal, snap.FeePool, snap.Now)
}
