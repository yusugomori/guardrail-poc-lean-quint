package ledger

// Fee returns the transfer fee for amount (DESIGN §4.2):
//
//	fee(a) = min(FEE_CAP, ceil(a * FEE_BPS / FEE_DENOM))
//
// It is only meaningful for 1 <= amount <= MaxAmount; callers validate the
// amount first.
func Fee(amount int64) int64 {
	ceil := (amount*FeeBps + 9999) / FeeDenom
	return min(ceil, FeeCap)
}
