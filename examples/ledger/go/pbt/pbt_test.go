package pbt

import (
	"math"
	"testing"

	gpbt "example.com/guardrail/pbt"
	"example.com/ledger/internal/harness"
	"example.com/ledger/ledger"
	"example.com/ledger/spec"
)

const (
	defaultN   = 5000
	walks      = 200
	walkSteps  = 30
	maxReports = 10
)

// stepCases generates n single-step cases from seed by running the implementation.
func stepCases(t *testing.T, seed uint64, n int) []spec.Case {
	t.Helper()
	g := gen{gpbt.Rand(seed)}
	cases := make([]spec.Case, 0, n)
	for i := 0; i < n; i++ {
		pre := g.State()
		op := g.Op(pre)
		resp, post, err := harness.Exec(pre, op)
		if err != nil {
			t.Fatalf("case %d: %v (pre %s)", i, err, spec.MarshalLine(pre))
		}
		cases = append(cases, spec.Case{ID: gpbt.CaseID("pbt", seed, i), Pre: pre, Op: op, Resp: resp, Post: post})
	}
	return cases
}

// walkCases runs `walks` random walks of `walkSteps` steps from the Quint
// initial state and records every step as a case.
func walkCases(t *testing.T, seed uint64) []spec.Case {
	t.Helper()
	g := gen{gpbt.Rand(seed)}
	cases := make([]spec.Case, 0, walks*walkSteps)
	for w := 0; w < walks; w++ {
		clk := &ledger.ManualClock{}
		svc := ledger.New(map[string]int64{"alice": 100, "bob": 50, "carol": 0}, clk)
		for s := 0; s < walkSteps; s++ {
			pre := spec.FromSnapshot(svc.Snapshot())
			op := g.WalkOp(pre)
			resp, err := harness.Apply(svc, clk, op)
			if err != nil {
				t.Fatal(err)
			}
			post := spec.FromSnapshot(svc.Snapshot())
			n := w*walkSteps + s
			cases = append(cases, spec.Case{ID: gpbt.CaseID("walk", seed, n), Pre: pre, Op: op, Resp: resp, Post: post})
		}
	}
	return cases
}

// TestStepAgainstOracle is (A): random WF pre-states and biased ops, one
// step each, checked by the Lean oracle.
func TestStepAgainstOracle(t *testing.T) {
	cl := harness.Oracle(t)
	seed := gpbt.Seed(t)
	n := gpbt.N(t, defaultN)
	cases := stepCases(t, seed, n)
	logMix(t, cases)
	harness.CheckCases(t, cl, cases, n, &seed, maxReports)
}

// TestWalksAgainstOracle checks 200 random walks × 30 steps from the fixed
// initial state (alice 100, bob 50, carol 0) against the oracle.
func TestWalksAgainstOracle(t *testing.T) {
	cl := harness.Oracle(t)
	seed := gpbt.Seed(t)
	cases := walkCases(t, seed)
	logMix(t, cases)
	harness.CheckCases(t, cl, cases, walks*walkSteps, &seed, maxReports)
}

func mix(cases []spec.Case) map[string]int {
	m := map[string]int{}
	for _, c := range cases {
		m[c.Op.Type+":"+c.Resp.String()]++
	}
	return m
}

func logMix(t *testing.T, cases []spec.Case) {
	t.Logf("%d cases; op:outcome mix %v", len(cases), mix(cases))
}

// TestGeneratorCoverage runs without the oracle: the generators must be WF
// (by an independent check) and must reach every outcome and reason, both in
// single steps and in walks — otherwise the oracle tests would be vacuous.
func TestGeneratorCoverage(t *testing.T) {
	seed := gpbt.Seed(t)
	steps := stepCases(t, seed, 5000)
	for _, c := range steps {
		if err := wf(c.Pre); err != nil {
			t.Fatalf("generated pre-state is not WF: %v\n%s", err, spec.MarshalLine(c.Pre))
		}
	}
	m := mix(steps)
	want := []string{"Reserve:ok", "Reserve:replayed", "Commit:ok", "Commit:replayed", "Cancel:ok", "Cancel:replayed",
		"Expire:ok", "Tick:ok"}
	for _, r := range ledger.Reasons {
		switch r {
		case ledger.KeyConflict, ledger.InvalidAmount, ledger.UnknownAccount, ledger.SameAccount, ledger.InsufficientFunds:
			want = append(want, "Reserve:rejected("+string(r)+")")
		case ledger.NotYetExpired:
			want = append(want, "Expire:rejected("+string(r)+")")
		default:
			want = append(want, "Commit:rejected("+string(r)+")", "Cancel:rejected("+string(r)+")", "Expire:rejected("+string(r)+")")
		}
	}
	for _, k := range want {
		if m[k] < minCount {
			t.Errorf("single-step generator produced %s only %d times (want >= %d; mix %v)", k, m[k], minCount, m)
		}
	}
	// production-sized clocks (DESIGN §5.3.6: 15% of the pre-states)
	prod := 0
	for _, c := range steps {
		if c.Pre.Now >= productionNow {
			prod++
		}
	}
	if lo, hi := productionShareBounds(len(steps)); prod < lo || prod > hi {
		t.Errorf("production-sized now in %d/%d pre-states, want %d..%d (15%% ± 5σ)", prod, len(steps), lo, hi)
	}
	// specific boundary shapes the mutants rely on
	shapes := map[string]int{}
	for _, c := range steps {
		if c.Pre.Now >= productionNow && c.Resp.Outcome == "ok" && c.Op.Type != spec.OpTick {
			shapes["productionNow"]++
		}
		if c.Op.Type != spec.OpReserve || c.Op.Amount == nil {
			continue
		}
		a := *c.Op.Amount
		if c.Resp.Outcome == "ok" && balanceOf(c.Post, c.Op.Src) == 0 && len(c.Pre.Holds) < len(c.Post.Holds) {
			shapes["exactBalance"]++
		}
		if c.Op.Src == unknown && c.Op.Dst == unknown && c.Resp.String() == "rejected(UnknownAccount)" {
			shapes["mallory→mallory"]++
		}
		if c.Resp.Outcome == "ok" && a >= feeCapBinds {
			shapes["feeCapBinds"]++ // M2 (no cap) is only visible here
		}
		if c.Resp.Outcome == "ok" && a >= 134 && a < feeCapBinds {
			shapes["feeCapNotBinding"]++
		}
	}
	for _, k := range []string{"exactBalance", "mallory→mallory", "feeCapBinds", "feeCapNotBinding", "productionNow"} {
		if shapes[k] < minCount {
			t.Errorf("single-step generator reached shape %s only %d times (want >= %d): %v", k, shapes[k], minCount, shapes)
		}
	}

	walks := walkCases(t, seed)
	wm := mix(walks)
	for _, k := range []string{"Reserve:ok", "Reserve:replayed", "Commit:ok", "Cancel:ok", "Expire:ok",
		"Expire:rejected(NotYetExpired)", "Commit:rejected(HoldNotActive)", "Expire:rejected(HoldNotActive)"} {
		if wm[k] < minCount {
			t.Errorf("walk generator produced %s only %d times (want >= %d; mix %v)", k, wm[k], minCount, wm)
		}
	}
	// the Commit-vs-Expire race (DESIGN §4.4) in both orders, with the same
	// per-walk labelling as the trace coverage (harness.Race: a loser counts
	// only after a winner settled the key at or after its deadline)
	race := walkRaces(walks)
	for _, k := range []string{harness.RaceCommitOK, harness.RaceExpireOK, harness.RaceExpireAfterCommit, harness.RaceCommitAfterExpire} {
		if race[k] < minCount {
			t.Errorf("walks reached %s only %d times (want >= %d): %v", k, race[k], minCount, race)
		}
	}
	t.Logf("production-sized now %d/%d; single-step mix %v; shapes %v; walk mix %v; race %v", prod, len(steps), m, shapes, wm, race)
}

// minCount is how often TestGeneratorCoverage wants every outcome/reason,
// shape and race label (DESIGN §5.3.6, §6.3: at least 5 times each).
const minCount = 5

// productionShareBounds is the accepted number of production-sized pre-state
// clocks among n generated states: the generator picks them with p = 0.15,
// so the count is Binomial(n, 0.15); the window is ±5σ (for n = 5000:
// 750 ± 126, i.e. 12.5%..17.5%; a false alarm about once in 1.7e6 seeds).
func productionShareBounds(n int) (lo, hi int) {
	mean := 0.15 * float64(n)
	d := 5 * math.Sqrt(float64(n)*0.15*0.85)
	return int(math.Ceil(mean - d)), int(math.Floor(mean + d))
}

// walkRaces counts the race labels of walk cases (walkSteps consecutive
// cases per walk), with one harness.Race per walk.
func walkRaces(cases []spec.Case) map[string]int {
	out := map[string]int{}
	for w := 0; w*walkSteps < len(cases); w++ {
		var r harness.Race
		for _, c := range cases[w*walkSteps : min((w+1)*walkSteps, len(cases))] {
			for _, l := range r.Labels(c) {
				out[l]++
			}
		}
	}
	return out
}

func TestProductionShareBounds(t *testing.T) {
	if lo, hi := productionShareBounds(5000); lo != 624 || hi != 876 {
		t.Errorf("bounds(5000) = %d..%d", lo, hi)
	}
}

// wf is an independent restatement of DESIGN §4.3 WF + canonical order.
func wf(s spec.State) error {
	if s.Now < 0 {
		return errf("negative now")
	}
	accs := map[string]bool{}
	for i, b := range s.Balances {
		if i > 0 && !(s.Balances[i-1].Account < b.Account) {
			return errf("balances not strictly sorted")
		}
		if b.Balance < 0 {
			return errf("negative balance")
		}
		accs[b.Account] = true
	}
	if s.FeePool < 0 {
		return errf("negative feePool")
	}
	for i, h := range s.Holds {
		if i > 0 && !(s.Holds[i-1].Key < h.Key) {
			return errf("holds not strictly sorted")
		}
		if !accs[h.Src] || !accs[h.Dst] || h.Src == h.Dst {
			return errf("bad accounts in hold " + h.Key)
		}
		if h.Amount < 1 || h.Amount > maxAmount || h.Fee != specFee(h.Amount) {
			return errf("bad amount/fee in hold " + h.Key)
		}
		if !ledger.Status(h.Status).Valid() {
			return errf("bad status")
		}
	}
	return nil
}

type errf string

func (e errf) Error() string { return string(e) }

// The independent WF check rejects what DESIGN §4.3 rules out.
func TestWFRejects(t *testing.T) {
	good := func() spec.State {
		return spec.State{Now: 0, Balances: []spec.BalanceRow{{Account: "a", Balance: 10}, {Account: "b"}},
			Holds: []spec.HoldRow{{Key: "k", Src: "a", Dst: "b", Amount: 1, Fee: 1, ExpiresAt: 3, Status: "Held"}}}
	}
	if err := wf(good()); err != nil {
		t.Fatalf("good state: %v", err)
	}
	for name, mutate := range map[string]func(*spec.State){
		"negative now":     func(s *spec.State) { s.Now = -1 },
		"negative balance": func(s *spec.State) { s.Balances[1].Balance = -1 },
		"negative feePool": func(s *spec.State) { s.FeePool = -1 },
		"unsorted":         func(s *spec.State) { s.Balances[0].Account = "c" },
		"bad fee":          func(s *spec.State) { s.Holds[0].Fee = 0 },
		"bad status":       func(s *spec.State) { s.Holds[0].Status = "Gone" },
		"self hold":        func(s *spec.State) { s.Holds[0].Dst = "a" },
	} {
		s := good()
		mutate(&s)
		if wf(s) == nil {
			t.Errorf("%s: want error", name)
		}
	}
}

func TestSpecFee(t *testing.T) {
	for a := int64(1); a <= 2000; a++ {
		if specFee(a) != ledger.Fee(a) {
			t.Fatalf("specFee(%d)=%d, ledger.Fee=%d", a, specFee(a), ledger.Fee(a))
		}
	}
}
