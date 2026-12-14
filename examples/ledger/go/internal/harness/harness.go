// Package harness holds ledger-specific test plumbing shared by the pbt,
// conformance and contract tests: artifact locations (DESIGN §5.3.5) and
// executing a spec.Op against the implementation.
package harness

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"example.com/guardrail/oracle"
	"example.com/guardrail/pbt"
	"example.com/ledger/ledger"
	"example.com/ledger/spec"
)

// Environment variables (DESIGN §5.3.5; GUARDRAIL_* live in guardrail/pbt).
const (
	EnvOracle    = "LEDGER_ORACLE"
	EnvTracesDir = "LEDGER_TRACES_DIR"
	// EnvQuint is the Quint CLI (the Makefile exports QUINT, default
	// <repo>/node_modules/.bin/quint).
	EnvQuint = "QUINT"
)

// Root returns the repository root (directory with go.work or .git).
func Root(t testing.TB) string {
	t.Helper()
	r, err := pbt.RepoRoot()
	if err != nil {
		t.Fatalf("cannot locate repository root: %v", err)
	}
	return r
}

// OraclePath is $LEDGER_ORACLE or <repo>/examples/ledger/lean/.lake/build/bin/ledger-oracle.
func OraclePath(t testing.TB) string {
	t.Helper()
	return pbt.EnvOr(EnvOracle, filepath.Join(Root(t), "examples", "ledger", "lean", ".lake", "build", "bin", "ledger-oracle"))
}

// TracesDir is $LEDGER_TRACES_DIR or <repo>/build/traces/ledger.
func TracesDir(t testing.TB) string {
	t.Helper()
	return pbt.EnvOr(EnvTracesDir, filepath.Join(Root(t), "build", "traces", "ledger"))
}

// QuintPath is $QUINT or <repo>/node_modules/.bin/quint.
func QuintPath(t testing.TB) string {
	t.Helper()
	return pbt.EnvOr(EnvQuint, filepath.Join(Root(t), "node_modules", ".bin", "quint"))
}

// Quint returns the Quint CLI, skipping (or failing under
// GUARDRAIL_STRICT=1|true) if it is missing.
func Quint(t testing.TB) string {
	t.Helper()
	return pbt.RequireFile(t, QuintPath(t), "Quint CLI (install with `npm ci`; or set "+EnvQuint+")", true)
}

// ContractDir is <repo>/examples/ledger/contract.
func ContractDir(t testing.TB) string {
	t.Helper()
	return filepath.Join(Root(t), "examples", "ledger", "contract")
}

// FailuresPath is <repo>/build/oracle/failures-<pkg>.jsonl, where <pkg> is
// the base name of the test's package directory (go test runs each package
// in its own process and directory; one file per package keeps parallel
// packages from truncating each other's dumps).
func FailuresPath(t testing.TB) string {
	t.Helper()
	pkg := "unknown"
	if wd, err := os.Getwd(); err == nil {
		pkg = filepath.Base(wd)
	}
	return filepath.Join(Root(t), "build", "oracle", "failures-"+pkg+".jsonl")
}

// OracleTimeout bounds one oracle round trip from a test (see Context).
const OracleTimeout = 5 * time.Minute

// Context is the context for oracle calls: cancelled when t ends, at most
// OracleTimeout, and ending before the `go test -timeout` deadline.
func Context(t testing.TB) context.Context {
	t.Helper()
	return pbt.Context(t, OracleTimeout)
}

// Oracle returns a client for the Lean oracle, skipping (or failing under
// GUARDRAIL_STRICT=1|true) if the executable is missing.
func Oracle(t testing.TB) *oracle.Client {
	t.Helper()
	p := pbt.RequireFile(t, OraclePath(t), "Lean oracle (build with `make lean`; or set "+EnvOracle+")", true)
	return &oracle.Client{Path: p}
}

// Traces returns the trace directory, skipping (or failing under
// GUARDRAIL_STRICT=1|true) if it holds no *.itf.json files.
func Traces(t testing.TB) string {
	t.Helper()
	dir := TracesDir(t)
	pbt.RequireGlob(t, filepath.Join(dir, "*.itf.json"), "Quint traces (generate with `make traces`; or set "+EnvTracesDir+")")
	return dir
}

// Exec restores pre into a fresh service, applies op and returns the
// response and canonical post-state.
func Exec(pre spec.State, op spec.Op) (spec.Resp, spec.State, error) {
	snap, err := spec.ToSnapshot(pre)
	if err != nil {
		return spec.Resp{}, spec.State{}, err
	}
	clk := &ledger.ManualClock{T: pre.Now}
	svc, err := ledger.Restore(snap, clk)
	if err != nil {
		return spec.Resp{}, spec.State{}, err
	}
	resp, err := Apply(svc, clk, op)
	if err != nil {
		return spec.Resp{}, spec.State{}, err
	}
	return resp, spec.FromSnapshot(svc.Snapshot()), nil
}

// Apply performs op on svc (Tick advances clk by one) and returns the response.
//
// It also checks ledger.Result.Hold, which neither the oracle nor the Quint
// model sees (DESIGN §5.3.1: "a copy of the affected hold"): a rejection
// carries no hold; ok and replayed carry exactly the hold now stored under
// the key (Key included), i.e. the post-operation hold, not a stale copy.
// A violation is returned as an error.
func Apply(svc *ledger.Service, clk *ledger.ManualClock, op spec.Op) (spec.Resp, error) {
	var res ledger.Result
	switch op.Type {
	case spec.OpReserve:
		if op.Amount == nil {
			return spec.Resp{}, fmt.Errorf("Reserve without amount")
		}
		res = svc.Reserve(op.Key, op.Src, op.Dst, *op.Amount)
	case spec.OpCommit:
		res = svc.Commit(op.Key)
	case spec.OpCancel:
		res = svc.Cancel(op.Key)
	case spec.OpExpire:
		res = svc.Expire(op.Key)
	case spec.OpTick:
		clk.Advance(1)
		return spec.OK(), nil
	default:
		return spec.Resp{}, fmt.Errorf("unknown op type %q", op.Type)
	}
	if err := CheckResultHold(svc, op.Key, res); err != nil {
		return spec.FromResult(res), fmt.Errorf("%s %s: %w", op.Type, spec.MarshalLine(op), err)
	}
	return spec.FromResult(res), nil
}

// CheckResultHold checks res.Hold against the hold svc now stores under key:
// nil for rejections; for ok/replayed non-nil and equal to the stored hold
// (all fields, including Key == key).
func CheckResultHold(svc *ledger.Service, key string, res ledger.Result) error {
	switch res.Outcome {
	case ledger.OutcomeRejected:
		if res.Hold != nil {
			return fmt.Errorf("rejected(%s) result carries hold %+v (want none)", res.Reason, *res.Hold)
		}
		return nil
	case ledger.OutcomeOK, ledger.OutcomeReplayed:
	default:
		return fmt.Errorf("unknown outcome %q", res.Outcome)
	}
	stored, found := svc.Snapshot().Holds[key]
	switch {
	case res.Hold == nil:
		return fmt.Errorf("%s result carries no hold", res.Outcome)
	case !found:
		return fmt.Errorf("%s result carries hold %+v but no hold is stored under %q", res.Outcome, *res.Hold, key)
	case stored.Key != key:
		return fmt.Errorf("hold stored under %q has Key %q", key, stored.Key)
	case *res.Hold != stored:
		return fmt.Errorf("%s result hold %+v != stored hold %+v", res.Outcome, *res.Hold, stored)
	}
	return nil
}

// Failure is one oracle disagreement, as dumped to failures-<pkg>.jsonl.
type Failure struct {
	Test     string    `json:"test"`
	Seed     *uint64   `json:"seed,omitempty"`
	Case     spec.Case `json:"case"`
	Failures []string  `json:"failures,omitempty"`
	Error    string    `json:"error,omitempty"`
}

// CountError checks the three case counts of one oracle round trip: want
// (counted independently by the caller, e.g. the coverage histogram of (C)
// or the number of generated cases), sent (cases handed to the oracle) and
// got (results returned). An empty batch is an error: the oracle client
// accepts zero cases without running the oracle, and a check over nothing
// passes vacuously.
func CountError(want, sent, got int) error {
	switch {
	case sent == 0:
		return fmt.Errorf("oracle: no cases to check (an empty batch passes vacuously)")
	case want != sent:
		return fmt.Errorf("oracle: %d cases sent, but the caller counted %d", sent, want)
	case got != sent:
		return fmt.Errorf("oracle: %d results for %d cases", got, sent)
	}
	return nil
}

// CheckCases sends cases to the oracle and reports every failing case: it
// is logged (first maxReport in full), dumped to build/oracle/failures-<pkg>.jsonl
// and fails the test. It returns the number of failing cases.
//
// want is the number of cases the caller counted independently of the
// slice (DESIGN §11.2: no vacuous checks). The test fails (t.Fatal) if
// cases is empty, len(cases) != want, or the oracle returned a different
// number of results (see CountError).
func CheckCases(t *testing.T, cl *oracle.Client, cases []spec.Case, want int, seed *uint64, maxReport int) int {
	t.Helper()
	if err := CountError(want, len(cases), len(cases)); err != nil {
		t.Fatal(err)
	}
	in := make([]any, len(cases))
	for i := range cases {
		in[i] = cases[i]
	}
	res, err := cl.Check(Context(t), in)
	var fails []any
	for i, r := range res {
		if i >= len(cases) || r.OK {
			continue
		}
		fails = append(fails, Failure{Test: t.Name(), Seed: seed, Case: cases[i], Failures: r.Failures, Error: r.Error})
	}
	if len(fails) > 0 {
		path := FailuresPath(t)
		if derr := pbt.AppendJSONL(path, fails...); derr != nil {
			t.Logf("could not write %s: %v", path, derr)
		} else {
			t.Logf("%d failing case(s) written to %s", len(fails), path)
		}
		// summary by failure name
		counts := map[string]int{}
		for _, f := range fails {
			for _, n := range f.(Failure).Failures {
				counts[n]++
			}
		}
		t.Errorf("oracle rejected %d/%d cases; failure counts: %v", len(fails), len(cases), counts)
		for i, f := range fails {
			if i >= maxReport {
				t.Logf("... %d more", len(fails)-maxReport)
				break
			}
			ff := f.(Failure)
			t.Errorf("case %s failed %s:\n%s", ff.Case.ID, strings.Join(ff.Failures, ","), spec.MarshalLine(ff.Case))
		}
	}
	if err != nil {
		t.Fatalf("oracle: %v", err)
	}
	if err := CountError(want, len(cases), len(res)); err != nil {
		t.Fatal(err)
	}
	t.Logf("oracle checked %d/%d cases (%d failing)", len(res), want, len(fails))
	return len(fails)
}

// Race labels the Commit-vs-Expire race (DESIGN §4.4) along one trace or
// walk. Once a Held hold reaches its deadline (now >= expiresAt), both Commit
// and Expire are enabled and exactly one of them can win; the other then
// gets HoldNotActive. Race remembers, per key, which operation won *at or
// after the deadline*, so that only a rejection of the other operation on
// that key counts as the losing side of the race. A Commit that settled the
// hold before its deadline is no race: a later Expire rejected with
// HoldNotActive is then not labelled.
//
// One race has one loser: only the first matching rejection after a winner
// is labelled (per trace or walk, key and winner); repeated rejections of
// the same settled hold are ordinary "<Op>:rejected(HoldNotActive)"
// transitions, not further races. So a count of the loser labels is a count
// of distinct races.
//
// Keys are never reused (a Reserve on an existing key is replayed or
// rejected), so the per-key winner stays valid for the rest of the trace.
// Use one Race per trace or walk; the zero value is ready to use.
type Race struct {
	winner map[string]string // key -> spec.OpCommit | spec.OpExpire
	lost   map[string]bool   // key -> the loser of its race was already labelled
}

// Race labels.
const (
	RaceCommitOK           = "race:Commit:ok"           // Commit ok of a Held hold at/after its deadline
	RaceExpireOK           = "race:Expire:ok"           // Expire ok (always at/after the deadline)
	RaceExpireAfterCommit  = "race:Expire-after-Commit" // Expire rejected(HoldNotActive) after a RaceCommitOK on the key
	RaceCommitAfterExpire  = "race:Commit-after-Expire" // Commit rejected(HoldNotActive) after a RaceExpireOK on the key
	holdNotActiveRejection = "rejected(" + string(ledger.HoldNotActive) + ")"
)

// Labels returns the race labels of the transition c (pre, op, resp) and
// records a winner. Transitions must be fed in order.
func (r *Race) Labels(c spec.Case) []string {
	if c.Op.Type != spec.OpCommit && c.Op.Type != spec.OpExpire {
		return nil
	}
	var pre *spec.HoldRow
	for i := range c.Pre.Holds {
		if c.Pre.Holds[i].Key == c.Op.Key {
			pre = &c.Pre.Holds[i]
		}
	}
	if pre == nil {
		return nil
	}
	if r.winner == nil {
		r.winner, r.lost = map[string]string{}, map[string]bool{}
	}
	var label string
	switch {
	case pre.Status == string(ledger.Held) && c.Pre.Now >= pre.ExpiresAt && c.Resp.Outcome == string(ledger.OutcomeOK):
		r.winner[c.Op.Key] = c.Op.Type
		delete(r.lost, c.Op.Key)
		return []string{"race:" + c.Op.Type + ":ok"}
	case c.Resp.String() != holdNotActiveRejection || r.lost[c.Op.Key]:
		return nil
	case c.Op.Type == spec.OpExpire && pre.Status == string(ledger.Committed) && r.winner[c.Op.Key] == spec.OpCommit:
		label = RaceExpireAfterCommit
	case c.Op.Type == spec.OpCommit && pre.Status == string(ledger.Expired) && r.winner[c.Op.Key] == spec.OpExpire:
		label = RaceCommitAfterExpire
	default:
		return nil
	}
	r.lost[c.Op.Key] = true
	return []string{label}
}
