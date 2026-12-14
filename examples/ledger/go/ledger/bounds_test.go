package ledger

import (
	"errors"
	"math"
	"reflect"
	"sync/atomic"
	"testing"
)

// The constructors enforce total <= MaxTotalSupply, so the a->b commit that
// used to wrap b's balance to MinInt64 can no longer be set up.
func TestConstructorsBoundTotal(t *testing.T) {
	if _, err := NewChecked(map[string]int64{"a": 2, "b": math.MaxInt64}, &ManualClock{}); err == nil {
		t.Fatal("NewChecked: MaxInt64 balance accepted")
	}
	func() {
		defer func() {
			if recover() == nil {
				t.Error("New: want panic on total > MaxTotalSupply")
			}
		}()
		New(map[string]int64{"a": 2, "b": math.MaxInt64}, &ManualClock{})
	}()
	for name, m := range map[string]map[string]int64{
		"over by one":      {"a": MaxTotalSupply, "b": 1},
		"sum wraps":        {"a": math.MaxInt64, "b": math.MaxInt64, "c": 2},
		"negative":         {"a": -1},
		"negative masking": {"a": math.MaxInt64, "b": math.MinInt64 + 1},
	} {
		if _, err := NewChecked(m, &ManualClock{}); err == nil {
			t.Errorf("NewChecked %s: want error", name)
		}
	}
	if _, err := NewChecked(map[string]int64{"a": 1}, nil); err == nil {
		t.Error("nil clock: want error")
	}
	// exactly at the bound is accepted and operations stay in range
	s, err := NewChecked(map[string]int64{"a": 200, "b": MaxTotalSupply - 200}, &ManualClock{})
	if err != nil {
		t.Fatal(err)
	}
	expect(t, "reserve", s.Reserve("k", "a", "b", 1), OutcomeOK, "")
	expect(t, "commit", s.Commit("k"), OutcomeOK, "")
	if snap := s.Snapshot(); total(snap) != MaxTotalSupply || snap.Balances["b"] != MaxTotalSupply-199 {
		t.Errorf("snapshot = %+v", snap)
	}

	base := Snapshot{Balances: map[string]int64{"a": 2, "b": 0}, Holds: map[string]Hold{}}
	held := func(amount, fee int64) map[string]Hold {
		return map[string]Hold{"k": {Src: "a", Dst: "b", Amount: amount, Fee: fee, ExpiresAt: 3, Status: Held}}
	}
	cases := map[string]func(*Snapshot){
		"balance MaxInt64":  func(s *Snapshot) { s.Balances["b"] = math.MaxInt64 },
		"balance over":      func(s *Snapshot) { s.Balances["b"] = MaxTotalSupply - 1 },
		"negative balance":  func(s *Snapshot) { s.Balances["b"] = -1 },
		"feePool over":      func(s *Snapshot) { s.FeePool = MaxTotalSupply - 1 },
		"negative feePool":  func(s *Snapshot) { s.FeePool = -1 },
		"held amount over":  func(s *Snapshot) { s.Holds = held(MaxTotalSupply, 1) },
		"held fee wraps":    func(s *Snapshot) { s.Holds = held(1, math.MaxInt64) },
		"negative held fee": func(s *Snapshot) { s.Holds = held(1, -1) },
		"negative held amt": func(s *Snapshot) { s.Holds = held(-5, 1) },
		"masking via feePool": func(s *Snapshot) {
			s.Balances["b"] = math.MaxInt64
			s.FeePool = math.MinInt64
		},
	}
	for name, mod := range cases {
		snap := Snapshot{Balances: map[string]int64{}, Holds: map[string]Hold{}}
		for k, v := range base.Balances {
			snap.Balances[k] = v
		}
		mod(&snap)
		if _, err := Restore(snap, &ManualClock{}); err == nil {
			t.Errorf("Restore %s: want error", name)
		}
	}
	// non-Held holds are not part of the total; exactly MaxTotalSupply is fine
	ok := Snapshot{FeePool: 1, Balances: map[string]int64{"a": MaxTotalSupply - 9, "b": 0},
		Holds: map[string]Hold{
			"k": {Src: "a", Dst: "b", Amount: 5, Fee: 3, ExpiresAt: 3, Status: Held},
			"x": {Src: "a", Dst: "b", Amount: MaxTotalSupply, Fee: 5, ExpiresAt: 3, Status: Committed},
		}}
	if _, err := Restore(ok, &ManualClock{}); err != nil {
		t.Errorf("Restore at the bound: %v", err)
	}
}

// lateClock is a Clock that breaks the Clock contract after the service was
// created (NewChecked saw a valid time).
type lateClock struct{ t atomic.Int64 }

func (c *lateClock) Now() int64 { return c.t.Load() }

// Times outside [0, MaxTime] never reach the domain: NewChecked, Restore and
// NewManualClock reject them up front, and a Clock that breaks the contract
// later makes Reserve panic before anything is debited — no fourth outcome.
func TestReserveTimeOverflow(t *testing.T) {
	bals := map[string]int64{"a": 100, "b": 0}
	for _, now := range []int64{-1, math.MinInt64, MaxTime + 1, math.MaxInt64 - 2, math.MaxInt64} {
		if _, err := NewChecked(bals, &ManualClock{T: now}); !errors.Is(err, ErrTimeRange) {
			t.Errorf("NewChecked at now=%d: %v, want ErrTimeRange", now, err)
		}
		if _, err := NewManualClock(now); !errors.Is(err, ErrTimeRange) {
			t.Errorf("NewManualClock(%d): %v, want ErrTimeRange", now, err)
		}
		snap := Snapshot{Now: now, Balances: bals, Holds: map[string]Hold{}}
		if _, err := Restore(snap, &ManualClock{T: now}); !errors.Is(err, ErrTimeRange) {
			t.Errorf("Restore at now=%d: %v, want ErrTimeRange", now, err)
		}
	}
	// a negative snapshot now is rejected even when the clock is fine
	if _, err := Restore(Snapshot{Now: -1, Balances: bals}, &ManualClock{}); err == nil {
		t.Error("Restore with snapshot now -1: want error")
	}

	// a contract-breaking clock: Reserve panics, the state is unchanged and
	// the service stays usable (the lock was released)
	clk := &lateClock{}
	s := New(bals, clk)
	clk.t.Store(math.MaxInt64 - 2)
	before := s.Snapshot()
	func() {
		defer func() {
			r := recover()
			err, _ := r.(error)
			if !errors.Is(err, ErrTimeRange) {
				t.Errorf("Reserve: recovered %v, want an ErrTimeRange panic", r)
			}
		}()
		s.Reserve("k", "a", "b", 10)
		t.Error("Reserve did not panic")
	}()
	if after := s.Snapshot(); !reflect.DeepEqual(before, after) {
		t.Errorf("state changed: %+v -> %+v", before, after)
	}
	// the §4.4 rules still come first
	expect(t, "invalid", s.Reserve("k", "a", "b", 0), OutcomeRejected, InvalidAmount)

	// at exactly MaxTime it works
	clk2, err := NewManualClock(MaxTime)
	if err != nil {
		t.Fatal(err)
	}
	s2 := New(bals, clk2)
	if r := s2.Reserve("k", "a", "b", 10); r.Outcome != OutcomeOK || r.Hold.ExpiresAt != math.MaxInt64 {
		t.Errorf("Reserve at MaxTime = %+v", r)
	}
}

func TestManualClockAdvanceRange(t *testing.T) {
	for _, c := range []struct{ t, n int64 }{{MaxTime, 1}, {MaxTime - 2, 3}, {math.MaxInt64, 1}, {0, -1}} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("Advance(%d) at %d: want panic", c.n, c.t)
				}
			}()
			(&ManualClock{T: c.t}).Advance(c.n)
		}()
	}
	clk, err := NewManualClock(MaxTime - 1)
	if err != nil {
		t.Fatal(err)
	}
	clk.Advance(1)
	if clk.Now() != MaxTime {
		t.Errorf("Now = %d", clk.Now())
	}
	if c, err := NewManualClock(0); err != nil || c.Now() != 0 {
		t.Errorf("NewManualClock(0) = %v, %v", c, err)
	}
}
