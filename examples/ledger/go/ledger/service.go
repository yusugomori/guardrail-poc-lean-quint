// Package ledger implements the point ledger with two-phase, idempotent
// transfers (DESIGN §4): Reserve -> Commit | Cancel | Expire.
//
// Every operation performs its checks and updates inside one critical
// section (the service mutex), so Commit and Expire racing on the same hold
// are linearised: the first wins, the other gets HoldNotActive.
package ledger

import (
	"fmt"
	"maps"
	"sort"
	"sync"
)

// Service is the in-memory ledger.
type Service struct {
	mu       sync.Mutex
	clk      Clock
	balances map[string]int64 // available balances (held funds excluded)
	holds    map[string]Hold  // by idempotency key; never deleted
	feePool  int64
}

// MaxTotalSupply bounds the total of a ledger (DESIGN §4.3: available
// balances + amount and fee of every Held hold + fee pool), 1e15. Every
// operation conserves the total, so with total <= MaxTotalSupply no balance,
// hold or the fee pool can exceed it and int64 arithmetic cannot overflow.
// New, NewChecked and Restore enforce it; cmd/ledgerd uses the same bound.
const MaxTotalSupply int64 = 1_000_000_000_000_000

// supply accumulates the total, rejecting negative terms and any total above
// MaxTotalSupply without ever overflowing (every term is checked against the
// remaining room before it is added).
type supply struct{ sum int64 }

func (t *supply) add(what string, v int64) error {
	if v < 0 {
		return fmt.Errorf("ledger: %s is negative (%d)", what, v)
	}
	if v > MaxTotalSupply-t.sum {
		return fmt.Errorf("ledger: total exceeds MaxTotalSupply (%d) at %s", MaxTotalSupply, what)
	}
	t.sum += v
	return nil
}

// NewChecked creates a service with the given accounts and balances.
//
// Input contract: clk is non-nil and its time is in [0, MaxTime] (see
// Clock), every balance is >= 0 and the balances sum to at most
// MaxTotalSupply; otherwise it returns an error.
func NewChecked(initial map[string]int64, clk Clock) (*Service, error) {
	if clk == nil {
		return nil, fmt.Errorf("ledger: nil clock")
	}
	if err := checkTime("clock time", clk.Now()); err != nil {
		return nil, err
	}
	var t supply
	for a, b := range initial {
		if err := t.add(fmt.Sprintf("balance of %q", a), b); err != nil {
			return nil, err
		}
	}
	svc := &Service{clk: clk, balances: make(map[string]int64, len(initial)), holds: map[string]Hold{}}
	maps.Copy(svc.balances, initial)
	return svc, nil
}

// New is NewChecked for inputs known to be valid (tests, already validated
// configuration): it panics if the input contract of NewChecked is violated
// (nil clock, a clock time outside [0, MaxTime], a negative balance, or a
// total above MaxTotalSupply).
func New(initial map[string]int64, clk Clock) *Service {
	svc, err := NewChecked(initial, clk)
	if err != nil {
		panic(err)
	}
	return svc
}

// Restore creates a service from an arbitrary state (for tests that inject a
// pre-state). The clock must already show s.Now.
//
// Input contract (else an error): clk is non-nil and shows s.Now, which is
// in [0, MaxTime] (see Clock; a negative now is not a well-formed state,
// DESIGN §4.3, and a larger one is not representable in Go); every hold
// is stored under its own key with a valid status; every balance, the fee
// pool, and the amount and fee of every Held hold are >= 0, and their total
// (DESIGN §4.3) is at most MaxTotalSupply.
func Restore(s Snapshot, clk Clock) (*Service, error) {
	if clk == nil {
		return nil, fmt.Errorf("ledger: nil clock")
	}
	if err := checkTime("snapshot now", s.Now); err != nil {
		return nil, err
	}
	if got := clk.Now(); got != s.Now {
		return nil, fmt.Errorf("ledger: clock shows %d, snapshot now is %d", got, s.Now)
	}
	var t supply
	if err := t.add("feePool", s.FeePool); err != nil {
		return nil, err
	}
	for a, b := range s.Balances {
		if err := t.add(fmt.Sprintf("balance of %q", a), b); err != nil {
			return nil, err
		}
	}
	svc := &Service{clk: clk, balances: map[string]int64{}, holds: map[string]Hold{}, feePool: s.FeePool}
	maps.Copy(svc.balances, s.Balances)
	for k, h := range s.Holds {
		if h.Key == "" {
			h.Key = k
		}
		if h.Key != k {
			return nil, fmt.Errorf("ledger: hold stored under %q has key %q", k, h.Key)
		}
		if !h.Status.Valid() {
			return nil, fmt.Errorf("ledger: hold %q has invalid status %q", k, h.Status)
		}
		if h.Status == Held {
			if err := t.add(fmt.Sprintf("amount of hold %q", k), h.Amount); err != nil {
				return nil, err
			}
			if err := t.add(fmt.Sprintf("fee of hold %q", k), h.Fee); err != nil {
				return nil, err
			}
		}
		svc.holds[k] = h
	}
	return svc, nil
}

// lock enters the service's critical section; call as `defer s.lock()()`.
func (s *Service) lock() (unlock func()) {
	mu := &s.mu
	mu.Lock()
	return mu.Unlock
}

func (s *Service) known(account string) bool {
	_, ok := s.balances[account]
	return ok
}

// Snapshot returns a deep copy of the current state.
func (s *Service) Snapshot() Snapshot {
	defer s.lock()()
	snap := Snapshot{
		Now:      s.clk.Now(),
		FeePool:  s.feePool,
		Balances: make(map[string]int64, len(s.balances)),
		Holds:    make(map[string]Hold, len(s.holds)),
	}
	maps.Copy(snap.Balances, s.balances)
	maps.Copy(snap.Holds, s.holds)
	return snap
}

// Get returns the hold stored under key.
func (s *Service) Get(key string) (Hold, bool) {
	defer s.lock()()
	h, ok := s.holds[key]
	return h, ok
}

// Balance returns the available balance of an account.
func (s *Service) Balance(account string) (int64, bool) {
	defer s.lock()()
	b, ok := s.balances[account]
	return b, ok
}

// SweepExpired expires every Held hold whose deadline has passed
// (now >= expiresAt), in key order, and returns the results.
func (s *Service) SweepExpired() []Result {
	defer s.lock()()
	now := s.clk.Now()
	var keys []string
	for k, h := range s.holds {
		if h.Status == Held && now >= h.ExpiresAt {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	var out []Result
	for _, k := range keys {
		out = append(out, s.expireLocked(k))
	}
	return out
}
