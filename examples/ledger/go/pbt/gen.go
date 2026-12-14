// Package pbt drives the ledger implementation with random (pre, op) cases
// and checks every resulting (pre, op, resp, post) against the Lean oracle
// (DESIGN §2 (A), §6.3).
package pbt

import (
	"fmt"
	"math/rand/v2"
	"sort"

	"example.com/ledger/spec"
)

// Constants restated here on purpose: the generator must not depend on the
// implementation (a mutated ledger.Fee must not leak into pre-states).
const (
	maxAmount = 1_000_000
	unknown   = "mallory" // never a registered account
	// feeCapBinds is the smallest amount whose uncapped fee exceeds the cap
	// (ceil(167*300/10000) = 6 > 5): only from here on does the cap matter.
	feeCapBinds = 167
	// productionNow is a Unix-seconds-sized "now" (ledgerd's clock).
	productionNow = 1_700_000_000
)

// specFee is an independent restatement of DESIGN §4.2 used to build WF
// pre-states: ceil(a*300/10000) capped at 5.
func specFee(a int64) int64 {
	f := a * 300 / 10000
	if a*300%10000 != 0 {
		f++
	}
	if f > 5 {
		f = 5
	}
	return f
}

// boundaryAmounts are the amounts from DESIGN §6.3.
var boundaryAmounts = []int64{-1, 0, 1, 33, 34, 66, 67, 100, 101, 133, 134, maxAmount, maxAmount + 1}

var (
	accountPool = []string{"alice", "bob", "carol", "dave", "erin"}
	keyPool     = []string{"k1", "k2", "k3", "k4", "k5", "k6", "K7", "k_8", "k-9"}
	statuses    = []string{"Held", "Committed", "Cancelled", "Expired"}
)

type gen struct{ r *rand.Rand }

func (g gen) pct(p int) bool { return g.r.IntN(100) < p }

func pick[T any](g gen, xs []T) T { return xs[g.r.IntN(len(xs))] }

func (g gen) balance() int64 {
	switch g.r.IntN(6) {
	case 0:
		return 0
	case 1:
		return int64(g.r.IntN(10))
	case 2:
		return int64(g.r.IntN(2_000_000))
	default:
		return int64(g.r.IntN(300))
	}
}

// validAmount returns an amount in [1, maxAmount], biased to small values and boundaries.
func (g gen) validAmount() int64 {
	switch g.r.IntN(4) {
	case 0:
		for {
			a := pick(g, boundaryAmounts)
			if a >= 1 && a <= maxAmount {
				return a
			}
		}
	case 1:
		return 1 + int64(g.r.IntN(maxAmount))
	default:
		return 1 + int64(g.r.IntN(200))
	}
}

// State generates a WF pre-state: 2–4 accounts, 0–4 holds with mixed status,
// now in [0,10] (15%: in [1.7e9, 1.7e9+10], production-sized Unix seconds),
// expiresAt in [now-3, now+3] (clamped at 0).
func (g gen) State() spec.State {
	nAcc := 2 + g.r.IntN(3)
	accs := append([]string{}, accountPool...)
	g.r.Shuffle(len(accs), func(i, j int) { accs[i], accs[j] = accs[j], accs[i] })
	accs = accs[:nAcc]
	sort.Strings(accs)
	now := int64(g.r.IntN(11))
	if g.pct(15) {
		now += productionNow
	}
	st := spec.State{Now: now, FeePool: int64(g.r.IntN(30)), Balances: []spec.BalanceRow{}, Holds: []spec.HoldRow{}}
	for _, a := range accs {
		st.Balances = append(st.Balances, spec.BalanceRow{Account: a, Balance: g.balance()})
	}
	keys := append([]string{}, keyPool...)
	g.r.Shuffle(len(keys), func(i, j int) { keys[i], keys[j] = keys[j], keys[i] })
	for _, k := range keys[:g.r.IntN(5)] {
		src := pick(g, accs)
		dst := pick(g, accs)
		for dst == src {
			dst = pick(g, accs)
		}
		amt := g.validAmount()
		exp := max(0, st.Now-3+int64(g.r.IntN(7)))
		st.Holds = append(st.Holds, spec.HoldRow{Key: k, Src: src, Dst: dst, Amount: amt,
			Fee: specFee(amt), ExpiresAt: exp, Status: pick(g, statuses)})
	}
	return st.Canonical()
}

func accountsOf(st spec.State) []string {
	out := make([]string, len(st.Balances))
	for i, b := range st.Balances {
		out[i] = b.Account
	}
	return out
}

func balanceOf(st spec.State, a string) int64 {
	for _, b := range st.Balances {
		if b.Account == a {
			return b.Balance
		}
	}
	return 0
}

// freshKey returns a key not present in st.
func (g gen) freshKey(st spec.State) string {
	used := map[string]bool{}
	for _, h := range st.Holds {
		used[h.Key] = true
	}
	for i := 0; i < 20; i++ {
		if k := pick(g, keyPool); !used[k] {
			return k
		}
	}
	return fmt.Sprintf("n%d", g.r.IntN(1_000_000))
}

// amountNearBalance targets amount+fee(amount) ∈ {bal-1, bal, bal+1}.
func (g gen) amountNearBalance(bal int64) int64 {
	target := bal + int64(g.r.IntN(3)) - 1
	var hits []int64
	for a := max(1, target-6); a <= target && a <= maxAmount; a++ {
		if s := a + specFee(a); s >= target-1 && s <= target+1 {
			hits = append(hits, a)
		}
	}
	if len(hits) == 0 {
		return g.validAmount()
	}
	return pick(g, hits)
}

// Op generates an operation for st with the DESIGN §6.3 mix:
// Reserve 40% (existing key 25%, half with identical parameters; unknown
// account 10%; boundary amounts and amount+fee = balance±1), Commit/Cancel/
// Expire 15% each (existing key 80%), Tick 15%.
func (g gen) Op(st spec.State) spec.Op {
	accs := accountsOf(st)
	n := g.r.IntN(100)
	switch {
	case n < 40:
		return g.reserve(st, accs)
	case n < 55:
		return spec.KeyOp(spec.OpCommit, g.opKey(st))
	case n < 70:
		return spec.KeyOp(spec.OpCancel, g.opKey(st))
	case n < 85:
		return spec.KeyOp(spec.OpExpire, g.opKey(st))
	default:
		return spec.Tick()
	}
}

func (g gen) opKey(st spec.State) string {
	if len(st.Holds) > 0 && g.pct(80) {
		return pick(g, st.Holds).Key
	}
	return g.freshKey(st)
}

func (g gen) reserve(st spec.State, accs []string) spec.Op {
	if len(st.Holds) > 0 && g.pct(25) {
		h := pick(g, st.Holds)
		if g.pct(50) {
			return spec.Reserve(h.Key, h.Src, h.Dst, h.Amount) // retry: replayed
		}
		src, dst, amt := h.Src, h.Dst, h.Amount
		switch g.r.IntN(3) {
		case 0:
			amt = g.validAmount()
			if amt == h.Amount {
				amt++
			}
		case 1:
			src = pick(g, append(accs, unknown))
		default:
			dst = pick(g, append(accs, unknown))
		}
		if g.pct(20) {
			amt = pick(g, boundaryAmounts) // conflict must win over invalid amount
		}
		return spec.Reserve(h.Key, src, dst, amt)
	}
	key := g.freshKey(st)
	src, dst := pick(g, accs), pick(g, accs)
	if g.pct(85) {
		for dst == src {
			dst = pick(g, accs)
		}
	}
	if g.pct(10) {
		switch g.r.IntN(3) {
		case 0:
			src = unknown
		case 1:
			dst = unknown
		default:
			src, dst = unknown, unknown // UnknownAccount must win over SameAccount
		}
	}
	var amt int64
	switch g.r.IntN(10) {
	case 0, 1, 2:
		amt = pick(g, boundaryAmounts)
	case 3, 4, 5:
		amt = g.amountNearBalance(balanceOf(st, src))
	case 6:
		amt = 1 + int64(g.r.IntN(maxAmount))
	case 7:
		amt = g.capAmount(balanceOf(st, src))
	default:
		amt = 1 + int64(g.r.IntN(150))
	}
	return spec.Reserve(key, src, dst, amt)
}

// capAmount returns an amount >= feeCapBinds (where the fee cap changes the
// fee), affordable (amount + 5 <= bal) whenever bal allows it.
func (g gen) capAmount(bal int64) int64 {
	if room := min(bal-5, maxAmount) - feeCapBinds; room >= 0 {
		return feeCapBinds + g.r.Int64N(room+1)
	}
	return feeCapBinds + int64(g.r.IntN(1000))
}

// WalkOp is Op biased for walks from a small fixed state: when some Held
// hold is due (now >= expiresAt) it often plays the Commit-vs-Expire race on
// it (both orders), and while holds are pending it ticks more, so that
// Expire:ok and the race are reached regularly.
func (g gen) WalkOp(st spec.State) spec.Op {
	var held, due []spec.HoldRow
	for _, h := range st.Holds {
		if h.Status == "Held" {
			held = append(held, h)
			if st.Now >= h.ExpiresAt {
				due = append(due, h)
			}
		}
	}
	switch {
	case len(due) > 0 && g.pct(40):
		typ := spec.OpExpire
		if g.pct(40) {
			typ = spec.OpCommit
		}
		return spec.KeyOp(typ, pick(g, due).Key)
	case len(held) > 0 && g.pct(25):
		return spec.Tick()
	case len(st.Holds) > 0 && g.pct(10):
		// the loser of a race: the other operation on a settled hold
		h := pick(g, st.Holds)
		return spec.KeyOp(pick(g, []string{spec.OpCommit, spec.OpExpire}), h.Key)
	}
	return g.Op(st)
}
