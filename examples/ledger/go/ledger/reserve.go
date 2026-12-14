package ledger

import "fmt"

// Reserve requests a transfer of amount from src to dst under the
// idempotency key: amount+fee is moved out of src's available balance into a
// hold that expires at now+HoldTTL. Rules are applied in DESIGN §4.4 order;
// rejected and replayed calls leave the state untouched (and record nothing).
//
// The clock must honour the Clock contract (0 <= now <= MaxTime), which
// NewChecked, Restore and ManualClock enforce. A Clock that breaks it is a
// programming error outside the domain: Reserve then panics with
// ErrTimeRange before any balance is debited (the state is unchanged and the
// service lock is released), instead of letting now+HoldTTL wrap around.
func (s *Service) Reserve(key, src, dst string, amount int64) Result {
	defer s.lock()()
	if h, exists := s.holds[key]; exists {
		if h.Src == src && h.Dst == dst && h.Amount == amount {
			return replayed(h)
		}
		return rejected(KeyConflict)
	}
	if amount < 1 || amount > MaxAmount {
		return rejected(InvalidAmount)
	}
	if !s.known(src) || !s.known(dst) {
		return rejected(UnknownAccount)
	}
	if src == dst {
		return rejected(SameAccount)
	}
	fee := Fee(amount)
	if s.balances[src] < amount+fee {
		return rejected(InsufficientFunds)
	}
	now := s.clk.Now()
	if !InTimeRange(now) {
		panic(fmt.Errorf("%w: Reserve at now = %d", ErrTimeRange, now))
	}
	s.balances[src] -= amount + fee
	h := Hold{Key: key, Src: src, Dst: dst, Amount: amount, Fee: fee, ExpiresAt: now + HoldTTL, Status: Held}
	s.holds[key] = h
	return ok(h)
}
