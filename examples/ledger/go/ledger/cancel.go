package ledger

// Cancel aborts a held transfer at the client's request; src is refunded
// amount and fee in full.
func (s *Service) Cancel(key string) Result {
	defer s.lock()()
	h, found := s.holds[key]
	if !found {
		return rejected(UnknownKey)
	}
	if h.Status == Cancelled {
		return replayed(h)
	}
	if h.Status != Held {
		return rejected(HoldNotActive)
	}
	s.balances[h.Src] += h.Amount + h.Fee
	h.Status = Cancelled
	s.holds[key] = h
	return ok(h)
}
