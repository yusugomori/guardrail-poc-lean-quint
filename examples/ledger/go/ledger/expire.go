package ledger

// Expire releases a held transfer whose deadline has passed (system/sweeper
// operation; not idempotent): src is refunded amount and fee.
func (s *Service) Expire(key string) Result {
	defer s.lock()()
	return s.expireLocked(key)
}

// expireLocked implements Expire; the caller holds the service lock.
func (s *Service) expireLocked(key string) Result {
	h, found := s.holds[key]
	if !found {
		return rejected(UnknownKey)
	}
	if h.Status != Held {
		return rejected(HoldNotActive)
	}
	if s.clk.Now() < h.ExpiresAt {
		return rejected(NotYetExpired)
	}
	s.balances[h.Src] += h.Amount + h.Fee
	h.Status = Expired
	s.holds[key] = h
	return ok(h)
}
