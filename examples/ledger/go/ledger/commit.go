package ledger

// Commit settles a held transfer: dst receives amount, the fee goes to the
// fee pool. Committing after the deadline is allowed while the hold is
// still Held (a racing Expire then gets HoldNotActive).
func (s *Service) Commit(key string) Result {
	defer s.lock()()
	h, found := s.holds[key]
	if !found {
		return rejected(UnknownKey)
	}
	if h.Status == Committed {
		return replayed(h)
	}
	if h.Status != Held {
		return rejected(HoldNotActive)
	}
	s.balances[h.Dst] += h.Amount
	s.feePool += h.Fee
	h.Status = Committed
	s.holds[key] = h
	return ok(h)
}
