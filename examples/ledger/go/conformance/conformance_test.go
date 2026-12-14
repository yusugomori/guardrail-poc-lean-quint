package conformance

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"example.com/guardrail/itf"
	"example.com/guardrail/replay"
	"example.com/ledger/internal/harness"
	"example.com/ledger/ledger"
	"example.com/ledger/spec"
)

var allowedActions = map[string]bool{"init": true, "reserve": true, "retryReserve": true, "commit": true,
	"cancel": true, "expire": true, "tick": true}

// traceRequire: traces must come from a model run that ended without an
// invariant violation and start with init (replay.Require).
var traceRequire = replay.Require{Status: "ok", InitAction: "init"}

func opts() replay.Options[Obs] { return replay.Options[Obs]{Diff: Diff, Require: traceRequire} }

// minTransitions is the minimum number of transitions (B) and (C) must see.
// `make traces` writes 100 traces of up to 30 steps (3000 transitions); a
// thin or degenerate trace directory (e.g. one init-only trace) fails.
const minTransitions = 1000

// RequiredLabels are the coverage labels (see Labels) every trace set must
// reach at least once: each (op, outcome[, reason]) pair the model can
// produce (DESIGN §4.4; this includes every Reason), each Quint action, the
// Commit-vs-Expire race in both orders, a Reserve at the fee cap and one
// where the cap binds (amount >= 167), and a Reserve of the exact balance.
func RequiredLabels() []string {
	want := []string{
		"Reserve:ok", "Reserve:replayed",
		"Commit:ok", "Commit:replayed", "Cancel:ok", "Cancel:replayed", "Expire:ok", "Tick:ok",
		"race:Commit:ok", "race:Expire:ok", "race:Expire-after-Commit", "race:Commit-after-Expire",
		"shape:feeCap", "shape:feeCapBinds", "shape:exactBalance",
	}
	for _, r := range []ledger.Reason{ledger.KeyConflict, ledger.InvalidAmount, ledger.UnknownAccount,
		ledger.SameAccount, ledger.InsufficientFunds} {
		want = append(want, "Reserve:rejected("+string(r)+")")
	}
	for _, op := range []string{spec.OpCommit, spec.OpCancel, spec.OpExpire} {
		want = append(want, op+":rejected(UnknownKey)", op+":rejected(HoldNotActive)")
	}
	want = append(want, "Expire:rejected(NotYetExpired)")
	for a := range allowedActions {
		if a != "init" {
			want = append(want, "action:"+a)
		}
	}
	sort.Strings(want)
	return want
}

// TestReplayQuintTraces is (B): every trace in LEDGER_TRACES_DIR is replayed
// against the implementation; response and canonical state must match the
// model after every step, and the replayed transitions must cover
// RequiredLabels (at least minTransitions of them).
func TestReplayQuintTraces(t *testing.T) {
	dir := harness.Traces(t)
	o := opts()
	o.Coverage, o.NewLabel = replay.NewCoverage(), NewLabel
	replay.Dir(t, dir, func() replay.Adapter[Obs] { return &Adapter{} }, o)
	o.Coverage.Require(t, minTransitions, RequiredLabels()...)
}

// TestQuintTransitionsAgainstLean is (C): every transition
// (pre, op, lastResult, post) of every trace is checked by the Lean oracle,
// with the same coverage requirement as (B).
func TestQuintTransitionsAgainstLean(t *testing.T) {
	dir := harness.Traces(t)
	cl := harness.Oracle(t)
	files, err := replay.Files(dir)
	if err != nil {
		t.Fatal(err)
	}
	var cases []spec.Case
	cov := replay.NewCoverage()
	// the expected number of cases comes straight from the traces, not from
	// TransitionCases: a transition dropped in the conversion is caught
	want := 0
	for _, f := range files {
		tr, err := itf.ParseFile(f)
		if err != nil {
			t.Fatal(err)
		}
		want += len(tr.States) - 1
		ts, err := TransitionCases(tr)
		if err != nil {
			t.Errorf("%v", err)
			continue
		}
		lb := &Labeler{} // race labels are per trace
		for _, tc := range ts {
			cov.Record(lb.Labels(tc.Action, tc.Case)...)
			cases = append(cases, tc.Case)
		}
	}
	t.Logf("%d transitions from %d traces", len(cases), len(files))
	cov.Require(t, minTransitions, RequiredLabels()...)
	// the traces, the coverage histogram, the batch sent and the oracle's
	// results must all count the same transitions
	if cov.Transitions() != want {
		t.Fatalf("coverage recorded %d transitions, the traces have %d", cov.Transitions(), want)
	}
	harness.CheckCases(t, cl, cases, want, nil, 10)
}

// Transition is one oracle case built from a trace, with its Quint action.
type Transition struct {
	Action string
	spec.Case
}

// TransitionCases converts a trace into oracle cases, one per transition.
// It rejects traces that fail traceRequire (status not "ok", state 0 not
// init) and unknown actions.
func TransitionCases(tr *itf.Trace) ([]Transition, error) {
	name := filepath.Base(tr.Path)
	if err := traceRequire.Check(tr); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	if _, _, err := spec.FromITF(tr.States[0]); err != nil {
		return nil, fmt.Errorf("%s: %w", name, err)
	}
	var out []Transition
	for st := range replay.Transitions(tr) {
		if !allowedActions[st.Action] || st.Action == "init" {
			return nil, fmt.Errorf("%s: state %d: unexpected action %q", name, st.Index, st.Action)
		}
		op, err := OpFromStep(st.Action, st.Picks, st.Pre)
		if err != nil {
			return nil, fmt.Errorf("%s: state %d: %w", name, st.Index, err)
		}
		pre, _, err := spec.FromITF(st.Pre)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		post, resp, err := spec.FromITF(st.Post)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		out = append(out, Transition{Action: st.Action,
			Case: spec.Case{ID: fmt.Sprintf("quint:%s:%d", name, st.Index), Pre: pre, Op: op, Resp: resp, Post: post}})
	}
	return out, nil
}

// --- self-tests that run without generated artifacts ---

// The design-spike trace (real `quint run --mbt` output of an early model
// with the same state shape) replays cleanly.
func TestAdapterOnSpikeTrace(t *testing.T) {
	tr, err := itf.ParseFile("testdata/ledger_spike.itf.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts()); err != nil {
		t.Fatal(err)
	}
	cs, err := TransitionCases(tr)
	if err != nil {
		t.Fatal(err)
	}
	if len(cs) != len(tr.States)-1 || !strings.HasPrefix(cs[0].ID, "quint:ledger_spike.itf.json:1") {
		t.Errorf("cases = %d, first id %q", len(cs), cs[0].ID)
	}
}

// A hand-made trace in the §5.2 shape covering every action, including
// retryReserve and the commit/expire race.
const handTrace = `{"#meta":{"status":"ok"},
"vars":["balances","feePool","ghostDebits","ghostSettles","holds","lastResult","mbt::actionTaken","mbt::nondetPicks","now"],
"states":[
%s
]}`

type hs struct {
	action, picks, balances, holds, result string
	feePool, now                           int
}

func none() string { return `{"tag":"None","value":{"#tup":[]}}` }
func some(v string) string {
	return `{"tag":"Some","value":` + v + `}`
}
func bi(n int) string { return fmt.Sprintf(`{"#bigint":"%d"}`, n) }
func picks(key, src, dst, amount string) string {
	f := func(s string) string {
		if s == "" {
			return none()
		}
		return some(s)
	}
	return fmt.Sprintf(`{"amount":%s,"dst":%s,"key":%s,"src":%s}`, f(amount), f(dst), f(key), f(src))
}
func bals(a, b, c int) string {
	return fmt.Sprintf(`{"#map":[["alice",%s],["bob",%s],["carol",%s]]}`, bi(a), bi(b), bi(c))
}
func hold(key, src, dst string, amount, fee, exp int, status string) string {
	return fmt.Sprintf(`["%s",{"amount":%s,"dst":"%s","expiresAt":%s,"fee":%s,"src":"%s","status":{"tag":"%s","value":{"#tup":[]}}}]`,
		key, bi(amount), dst, bi(exp), bi(fee), src, status)
}
func res(tag string) string { return `{"tag":"` + tag + `","value":{"#tup":[]}}` }
func rej(r string) string   { return `{"tag":"Rejected","value":` + res(r) + `}` }

func buildTrace(states []hs) string {
	var parts []string
	for i, s := range states {
		parts = append(parts, fmt.Sprintf(`{"#meta":{"index":%d},"balances":%s,"feePool":%s,"ghostDebits":{"#map":[]},"ghostSettles":{"#map":[]},"holds":{"#map":[%s]},"lastResult":%s,"mbt::actionTaken":"%s","mbt::nondetPicks":%s,"now":%s}`,
			i, s.balances, bi(s.feePool), s.holds, s.result, s.action, s.picks, bi(s.now)))
	}
	return fmt.Sprintf(handTrace, strings.Join(parts, ",\n"))
}

func raceTrace() []hs {
	k1 := func(st string) string { return hold("k1", "alice", "bob", 97, 3, 3, st) }
	k2 := func(st string) string { return hold("k2", "bob", "carol", 10, 1, 6, st) }
	np := picks("", "", "", "")
	return []hs{
		{"init", np, bals(100, 50, 0), "", res("Init"), 0, 0},
		{"reserve", picks(`"k1"`, `"alice"`, `"bob"`, bi(97)), bals(0, 50, 0), k1("Held"), res("Ok"), 0, 0},
		{"retryReserve", picks(`"k1"`, "", "", ""), bals(0, 50, 0), k1("Held"), res("Replayed"), 0, 0},
		{"reserve", picks(`"k1"`, `"alice"`, `"bob"`, bi(-1)), bals(0, 50, 0), k1("Held"), rej("KeyConflict"), 0, 0},
		{"expire", picks(`"k1"`, "", "", ""), bals(0, 50, 0), k1("Held"), rej("NotYetExpired"), 0, 0},
		{"tick", np, bals(0, 50, 0), k1("Held"), res("Ok"), 0, 1},
		{"tick", np, bals(0, 50, 0), k1("Held"), res("Ok"), 0, 2},
		{"tick", np, bals(0, 50, 0), k1("Held"), res("Ok"), 0, 3},
		{"commit", picks(`"k1"`, "", "", ""), bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 3},
		{"expire", picks(`"k1"`, "", "", ""), bals(0, 147, 0), k1("Committed"), rej("HoldNotActive"), 3, 3},
		{"commit", picks(`"k1"`, "", "", ""), bals(0, 147, 0), k1("Committed"), res("Replayed"), 3, 3},
		{"reserve", picks(`"k2"`, `"bob"`, `"carol"`, bi(10)), bals(0, 136, 0), k1("Committed") + "," + k2("Held"), res("Ok"), 3, 3},
		{"cancel", picks(`"k2"`, "", "", ""), bals(0, 147, 0), k1("Committed") + "," + k2("Cancelled"), res("Ok"), 3, 3},
		{"cancel", picks(`"k3"`, "", "", ""), bals(0, 147, 0), k1("Committed") + "," + k2("Cancelled"), rej("UnknownKey"), 3, 3},
		{"reserve", picks(`"k3"`, `"mallory"`, `"mallory"`, bi(5)), bals(0, 147, 0), k1("Committed") + "," + k2("Cancelled"), rej("UnknownAccount"), 3, 3},
	}
}

func TestAdapterOnHandTrace(t *testing.T) {
	tr, err := itf.Parse([]byte(buildTrace(raceTrace())))
	if err != nil {
		t.Fatal(err)
	}
	tr.Path = "hand.itf.json"
	if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts()); err != nil {
		t.Fatal(err)
	}
	cs, err := TransitionCases(tr)
	if err != nil {
		t.Fatal(err)
	}
	if got := spec.MarshalLine(cs[1].Op); got != `{"type":"Reserve","key":"k1","src":"alice","dst":"bob","amount":97}` || cs[1].Action != "retryReserve" {
		t.Errorf("retryReserve op = %s (%s)", got, cs[1].Action)
	}
	if cs[4].Op.Type != spec.OpTick || cs[0].Pre.Now != 0 || cs[7].Post.FeePool != 3 {
		t.Errorf("cases = %+v", cs[:8])
	}
	// (B) and (C) label the transitions identically
	cov := replay.NewCoverage()
	o := opts()
	o.Coverage, o.NewLabel = cov, NewLabel
	if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), o); err != nil {
		t.Fatal(err)
	}
	covC := replay.NewCoverage()
	lb := &Labeler{}
	for _, c := range cs {
		covC.Record(lb.Labels(c.Action, c.Case)...)
	}
	if cov.String() != covC.String() {
		t.Errorf("(B) coverage %s\n(C) coverage %s", cov, covC)
	}
	for _, l := range []string{"race:Commit:ok", "race:Expire-after-Commit", "action:retryReserve", "Reserve:replayed",
		"Expire:rejected(NotYetExpired)", "shape:exactBalance", "Reserve:rejected(UnknownAccount)"} {
		if cov.Count(l) == 0 {
			t.Errorf("hand trace should cover %s: %s", l, cov)
		}
	}
	if cov.Count("race:Commit-after-Expire") != 0 || cov.Count("shape:feeCap") != 0 || cov.Transitions() != len(cs) {
		t.Errorf("coverage = %s", cov)
	}
}

func TestLabels(t *testing.T) {
	held := spec.HoldRow{Key: "k", Src: "a", Dst: "b", Amount: 200, Fee: 5, ExpiresAt: 3, Status: "Held"}
	st := func(now int64, h spec.HoldRow, bal int64) spec.State {
		return spec.State{Now: now, Balances: []spec.BalanceRow{{Account: "a", Balance: bal}, {Account: "b"}}, Holds: []spec.HoldRow{h}}
	}
	committed, expired := held, held
	committed.Status, expired.Status = "Committed", "Expired"
	type step struct {
		c    spec.Case
		want string
	}
	commitAt := func(now int64) step {
		want := ""
		if now >= held.ExpiresAt {
			want = harness.RaceCommitOK
		}
		return step{spec.Case{Pre: st(now, held, 0), Op: spec.KeyOp(spec.OpCommit, "k"), Resp: spec.OK()}, want}
	}
	expireLoses := func(want string) step {
		return step{spec.Case{Pre: st(4, committed, 0), Op: spec.KeyOp(spec.OpExpire, "k"), Resp: spec.Rejected("HoldNotActive")}, want}
	}
	commitLoses := func(want string) step {
		return step{spec.Case{Pre: st(4, expired, 0), Op: spec.KeyOp(spec.OpCommit, "k"), Resp: spec.Rejected("HoldNotActive")}, want}
	}
	expireWins := step{spec.Case{Pre: st(4, held, 0), Op: spec.KeyOp(spec.OpExpire, "k"), Resp: spec.OK()}, harness.RaceExpireOK}
	// each sequence is one trace (a fresh Labeler)
	for name, seq := range map[string][]step{
		// one race, one loser: a repeated rejection is no second race
		"commit at deadline, expire loses": {commitAt(3), expireLoses(harness.RaceExpireAfterCommit), expireLoses(""), expireLoses("")},
		"expire wins, commit loses once":   {expireWins, commitLoses(harness.RaceCommitAfterExpire), commitLoses("")},
		"commit after deadline":            {commitAt(5), expireLoses(harness.RaceExpireAfterCommit)},
		// a Commit before the deadline settles the hold without a race: the
		// later HoldNotActive of Expire is not the losing side of a race
		"commit before deadline": {commitAt(2), expireLoses("")},
		"commit long before":     {commitAt(0), expireLoses(""), expireLoses("")},
		// a loser with no recorded winner in this trace (e.g. a fresh trace)
		"no winner":                            {expireLoses(""), commitLoses("")},
		"expire wins, commit loses":            {expireWins, commitLoses(harness.RaceCommitAfterExpire)},
		"expire wins, cancel is not a race":    {expireWins, {spec.Case{Pre: st(4, expired, 0), Op: spec.KeyOp(spec.OpCancel, "k"), Resp: spec.Rejected("HoldNotActive")}, ""}},
		"commit wins, commit replayed":         {commitAt(3), {spec.Case{Pre: st(4, committed, 0), Op: spec.KeyOp(spec.OpCommit, "k"), Resp: spec.Replayed()}, ""}},
		"winner on another key does not count": {commitAt(3), {spec.Case{Pre: st(4, func() spec.HoldRow { h := committed; h.Key = "z"; return h }(), 0), Op: spec.KeyOp(spec.OpExpire, "z"), Resp: spec.Rejected("HoldNotActive")}, ""}},
		"reserve shapes": {
			{spec.Case{Pre: st(0, spec.HoldRow{Key: "z"}, 205), Op: spec.Reserve("k", "a", "b", 200), Resp: spec.OK(), Post: st(0, held, 0)},
				"shape:feeCap shape:feeCapBinds shape:exactBalance"},
			{spec.Case{Pre: st(0, spec.HoldRow{Key: "z"}, 205), Op: spec.Reserve("k", "a", "b", 166), Resp: spec.OK(), Post: st(0, func() spec.HoldRow { h := held; h.Amount = 166; return h }(), 34)},
				"shape:feeCap"},
		},
	} {
		lb := &Labeler{}
		for i, s := range seq {
			got := strings.Join(lb.Labels("x", s.c)[2:], " ")
			if got != s.want {
				t.Errorf("%s: step %d %s %s: labels %q, want %q", name, i, s.c.Op.Type, s.c.Resp, got, s.want)
			}
		}
	}
}

// (B) must not count a HoldNotActive Expire after a Commit that settled the
// hold before its deadline as the losing side of a race.
func TestHandTraceCommitBeforeDeadlineIsNoRace(t *testing.T) {
	k1 := func(st string) string { return hold("k1", "alice", "bob", 97, 3, 3, st) }
	np := picks("", "", "", "")
	ex := picks(`"k1"`, "", "", "")
	states := []hs{
		{"init", np, bals(100, 50, 0), "", res("Init"), 0, 0},
		{"reserve", picks(`"k1"`, `"alice"`, `"bob"`, bi(97)), bals(0, 50, 0), k1("Held"), res("Ok"), 0, 0},
		{"commit", ex, bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 0}, // now 0 < expiresAt 3
		{"tick", np, bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 1},
		{"tick", np, bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 2},
		{"tick", np, bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 3},
		{"expire", ex, bals(0, 147, 0), k1("Committed"), rej("HoldNotActive"), 3, 3},
		{"tick", np, bals(0, 147, 0), k1("Committed"), res("Ok"), 3, 4},
		{"expire", ex, bals(0, 147, 0), k1("Committed"), rej("HoldNotActive"), 3, 4},
	}
	tr, err := itf.Parse([]byte(buildTrace(states)))
	if err != nil {
		t.Fatal(err)
	}
	cov := replay.NewCoverage()
	o := opts()
	o.Coverage, o.NewLabel = cov, NewLabel
	if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), o); err != nil {
		t.Fatal(err)
	}
	if cov.Count("Expire:rejected(HoldNotActive)") != 2 || cov.Count("Commit:ok") != 1 {
		t.Fatalf("coverage = %s", cov)
	}
	for _, l := range []string{harness.RaceCommitOK, harness.RaceExpireAfterCommit} {
		if cov.Count(l) != 0 {
			t.Errorf("commit before the deadline counted as %s: %s", l, cov)
		}
	}
	// the race-trace replayed afterwards with the same Options still gets its
	// labels (per-trace labeller), and this trace's state does not leak into it
	tr2, _ := itf.Parse([]byte(buildTrace(raceTrace())))
	if err := replay.Trace(tr2, replay.Adapter[Obs](&Adapter{}), o); err != nil {
		t.Fatal(err)
	}
	if cov.Count(harness.RaceExpireAfterCommit) != 1 || cov.Count(harness.RaceCommitOK) != 1 {
		t.Errorf("coverage = %s", cov)
	}
	// (C) labels it the same way
	cs, err := TransitionCases(tr)
	if err != nil {
		t.Fatal(err)
	}
	lb := &Labeler{}
	for _, c := range cs {
		for _, l := range lb.Labels(c.Action, c.Case) {
			if strings.HasPrefix(l, "race:") {
				t.Errorf("(C) step %s labelled %s", c.ID, l)
			}
		}
	}
}

// A trace directory holding a single init-only trace replays cleanly; the
// coverage requirement is what rejects it.
func TestCoverageRejectsThinTraces(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "trace_0.itf.json"), []byte(buildTrace(raceTrace()[:1])), 0o644); err != nil {
		t.Fatal(err)
	}
	o := opts()
	o.Coverage, o.NewLabel = replay.NewCoverage(), NewLabel
	replay.Dir(t, dir, func() replay.Adapter[Obs] { return &Adapter{} }, o)
	err := o.Coverage.Check(minTransitions, RequiredLabels()...)
	if err == nil || !strings.Contains(err.Error(), "0 transitions") || !strings.Contains(err.Error(), "never covered: Cancel:ok") {
		t.Errorf("err = %v", err)
	}
	// the hand trace alone is too thin as well
	o.Coverage = replay.NewCoverage()
	tr, _ := itf.Parse([]byte(buildTrace(raceTrace())))
	if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), o); err != nil {
		t.Fatal(err)
	}
	if err := o.Coverage.Check(minTransitions, RequiredLabels()...); err == nil {
		t.Error("hand trace: want coverage error")
	}
	if len(RequiredLabels()) != 6+8+4+3+5+6+1 {
		t.Errorf("RequiredLabels = %v", RequiredLabels())
	}
}

// Model drift must not be silently ignored: an unknown state variable or an
// extra hold field makes (B) and (C) fail.
func TestDriftRejected(t *testing.T) {
	for name, mutate := range map[string]func(string) string{
		"extra state var": func(s string) string {
			return strings.Replace(s, `"now":{"#bigint":"0"}}`, `"now":{"#bigint":"0"},"pending":{"#bigint":"7"}}`, 1)
		},
		"extra hold field": func(s string) string {
			return strings.Replace(s, `"status":{"tag":"Held","value":{"#tup":[]}}}`, `"status":{"tag":"Held","value":{"#tup":[]}},"memo":"x"}`, 1)
		},
		"violation status": func(s string) string { return strings.Replace(s, `"status":"ok"`, `"status":"violation"`, 1) },
		"no init action": func(s string) string {
			return strings.Replace(s, `"mbt::actionTaken":"init"`, `"mbt::actionTaken":"step"`, 1)
		},
	} {
		t.Run(name, func(t *testing.T) {
			src := buildTrace(raceTrace())
			bad := mutate(src)
			if bad == src {
				t.Fatal("mutation did not apply")
			}
			tr, err := itf.Parse([]byte(bad))
			if err != nil {
				t.Fatal(err)
			}
			if err := replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts()); err == nil {
				t.Error("(B): want error")
			}
			if _, err := TransitionCases(tr); err == nil {
				t.Error("(C): want error")
			}
		})
	}
}

// The adapter must detect a model/impl disagreement and report it precisely.
func TestAdapterReportsMismatch(t *testing.T) {
	states := raceTrace()
	// model claims fee 2 for 97 (floor-fee model): the implementation disagrees
	states[1].balances = bals(1, 50, 0)
	states[1].holds = hold("k1", "alice", "bob", 97, 2, 3, "Held")
	tr, err := itf.Parse([]byte(buildTrace(states)))
	if err != nil {
		t.Fatal(err)
	}
	err = replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts())
	var m *replay.Mismatch
	if !errors.As(err, &m) || m.Index != 1 || m.Action != "reserve" {
		t.Fatalf("err = %v", err)
	}
	for _, s := range []string{"balances[alice]: quint 1, go 0", "holds[k1]", `"fee":2`, `"fee":3`, "amount=97"} {
		if !strings.Contains(err.Error(), s) {
			t.Errorf("message lacks %q:\n%v", s, err)
		}
	}
	// wrong response only
	states = raceTrace()
	states[4].result = rej("HoldNotActive")
	tr, _ = itf.Parse([]byte(buildTrace(states)))
	err = replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts())
	if err == nil || !strings.Contains(err.Error(), "resp: quint rejected(HoldNotActive), go rejected(NotYetExpired)") {
		t.Errorf("err = %v", err)
	}
}

func TestTransitionCasesRejectsBadTraces(t *testing.T) {
	states := raceTrace()
	states[2].action = "wrapper"
	tr, _ := itf.Parse([]byte(buildTrace(states)))
	if _, err := TransitionCases(tr); err == nil {
		t.Error("unknown action: want error")
	}
	tr, _ = itf.Parse([]byte(strings.Replace(buildTrace(raceTrace()), `"status":"ok"`, `"status":"violation"`, 1)))
	if _, err := TransitionCases(tr); err == nil {
		t.Error("violation trace: want error")
	}
	states = raceTrace()
	states[2].picks = picks(`"k9"`, "", "", "")
	tr, _ = itf.Parse([]byte(buildTrace(states)))
	if _, err := TransitionCases(tr); err == nil {
		t.Error("retryReserve of unknown key: want error")
	}
}

// An ITF initial state the implementation cannot represent (a negative
// balance, a total above ledger.MaxTotalSupply) must make the replay fail
// with an error that names the trace and state, not panic.
func TestInvalidInitialStateRejected(t *testing.T) {
	for name, b := range map[string]string{
		"negative balance": bals(-1, 50, 0),
		"total over MaxTotalSupply": fmt.Sprintf(`{"#map":[["alice",%s],["bob",%s],["carol",%s]]}`,
			bi64(ledger.MaxTotalSupply), bi(1), bi(0)),
	} {
		t.Run(name, func(t *testing.T) {
			states := raceTrace()[:2]
			states[0].balances = b
			tr, err := itf.Parse([]byte(buildTrace(states)))
			if err != nil {
				t.Fatal(err)
			}
			tr.Path = "bad-init.itf.json"
			err = func() (err error) {
				defer func() {
					if p := recover(); p != nil {
						err = fmt.Errorf("panic: %v", p)
						t.Errorf("replay panicked instead of returning an error: %v", p)
					}
				}()
				return replay.Trace(tr, replay.Adapter[Obs](&Adapter{}), opts())
			}()
			var m *replay.Mismatch
			if !errors.As(err, &m) || m.Index != 0 || m.Err == nil || !strings.Contains(err.Error(), "bad-init.itf.json") {
				t.Errorf("err = %v, want a *replay.Mismatch at state 0", err)
			}
		})
	}
}

func bi64(n int64) string { return fmt.Sprintf(`{"#bigint":"%d"}`, n) }
