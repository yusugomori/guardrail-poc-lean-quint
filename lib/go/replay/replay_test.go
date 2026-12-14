package replay

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"example.com/guardrail/itf"
)

// A synthetic model: a counter n with actions init, inc(k), dec(k), reset.
const counterTrace = `{
 "#meta":{"status":"ok"},
 "vars":["n","last","mbt::actionTaken","mbt::nondetPicks","mbt::actionTaken","mbt::nondetPicks"],
 "states":[
  {"#meta":{"index":0},"n":{"#bigint":"5"},"last":"init","mbt::actionTaken":"init",
   "mbt::nondetPicks":{"k":{"tag":"None","value":{"#tup":[]}}}},
  {"#meta":{"index":1},"n":{"#bigint":"8"},"last":"ok","mbt::actionTaken":"inc",
   "mbt::nondetPicks":{"k":{"tag":"Some","value":{"#bigint":"3"}}}},
  {"#meta":{"index":2},"n":{"#bigint":"6"},"last":"ok","mbt::actionTaken":"dec",
   "mbt::nondetPicks":{"k":{"tag":"Some","value":{"#bigint":"2"}}}},
  {"#meta":{"index":3},"n":{"#bigint":"6"},"last":"rejected","mbt::actionTaken":"dec",
   "mbt::nondetPicks":{"k":{"tag":"Some","value":{"#bigint":"7"}}}},
  {"#meta":{"index":4},"n":{"#bigint":"0"},"last":"ok","mbt::actionTaken":"reset",
   "mbt::nondetPicks":{"k":{"tag":"None","value":{"#tup":[]}}}}
 ]}`

type abs struct {
	N    int64
	Last string
}

type counter struct {
	n     int64
	last  string
	bugAt int // inc behaves wrongly when n == bugAt (if > 0)
	fail  string
}

func (c *counter) Init(s0 itf.State) error {
	n, err := itf.Int64(s0.Vars["n"])
	if err != nil {
		return err
	}
	c.n, c.last = n, "init"
	return nil
}

func (c *counter) Apply(st Step) error {
	if st.Action == c.fail {
		return errors.New("boom")
	}
	switch st.Action {
	case "inc", "dec":
		k, err := itf.Int64(st.Picks["k"])
		if err != nil {
			return err
		}
		if st.Action == "dec" {
			if k > c.n {
				c.last = "rejected"
				return nil
			}
			k = -k
		} else if c.bugAt > 0 && c.n == int64(c.bugAt) {
			k++ // bug
		}
		c.n += k
		c.last = "ok"
	case "reset":
		c.n, c.last = 0, "ok"
	default:
		return fmt.Errorf("unknown action %q", st.Action)
	}
	return nil
}

func (c *counter) Observe() (abs, error) { return abs{c.n, c.last}, nil }

func (c *counter) Abstract(s itf.State) (abs, error) {
	n, err := itf.Int64(s.Vars["n"])
	if err != nil {
		return abs{}, err
	}
	last, err := itf.Str(s.Vars["last"])
	return abs{n, last}, err
}

func parse(t *testing.T) *itf.Trace {
	t.Helper()
	tr, err := itf.Parse([]byte(counterTrace))
	if err != nil {
		t.Fatal(err)
	}
	tr.Path = "counter.itf.json"
	return tr
}

func TestTraceOK(t *testing.T) {
	var seen []string
	err := Trace(parse(t), Adapter[abs](&counter{}), Options[abs]{
		OnStep: func(s Step, model, impl abs) error {
			seen = append(seen, fmt.Sprintf("%d:%s:%d", s.Index, s.Action, model.N))
			if s.Index > 0 && s.Pre.Index != s.Index-1 {
				t.Errorf("pre index %d for step %d", s.Pre.Index, s.Index)
			}
			return nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"0:init:5", "1:inc:8", "2:dec:6", "3:dec:6", "4:reset:0"}
	if !reflect.DeepEqual(seen, want) {
		t.Errorf("OnStep calls = %v, want %v", seen, want)
	}
}

func TestTraceMismatch(t *testing.T) {
	err := Trace(parse(t), Adapter[abs](&counter{bugAt: 5}), Options[abs]{})
	var m *Mismatch
	if !errors.As(err, &m) {
		t.Fatalf("want *Mismatch, got %v", err)
	}
	if m.File != "counter.itf.json" || m.Index != 1 || m.Action != "inc" || m.Diff == "" || m.Err != nil {
		t.Errorf("mismatch = %+v", m)
	}
	if k, _ := itf.Int64(m.Picks["k"]); k != 3 {
		t.Errorf("picks = %v", m.Picks)
	}
	msg := err.Error()
	for _, s := range []string{"counter.itf.json", "state 1", `"inc"`, "k=3", "N:8", "N:9"} {
		if !strings.Contains(msg, s) {
			t.Errorf("error message %q lacks %q", msg, s)
		}
	}
}

func TestTraceCustomDiff(t *testing.T) {
	err := Trace(parse(t), Adapter[abs](&counter{bugAt: 5}), Options[abs]{
		Diff: func(model, impl abs) string {
			if model.N != impl.N {
				return fmt.Sprintf("n: model %d impl %d", model.N, impl.N)
			}
			return ""
		},
	})
	if err == nil || !strings.Contains(err.Error(), "n: model 8 impl 9") {
		t.Fatalf("err = %v", err)
	}
}

func TestTraceApplyError(t *testing.T) {
	err := Trace(parse(t), Adapter[abs](&counter{fail: "dec"}), Options[abs]{})
	var m *Mismatch
	if !errors.As(err, &m) || m.Index != 2 || m.Err == nil || !strings.Contains(err.Error(), "boom") {
		t.Fatalf("err = %v", err)
	}
}

func TestTraceOnStepError(t *testing.T) {
	err := Trace(parse(t), Adapter[abs](&counter{}), Options[abs]{
		OnStep: func(s Step, _, _ abs) error {
			if s.Index == 3 {
				return errors.New("stop here")
			}
			return nil
		},
	})
	var m *Mismatch
	if !errors.As(err, &m) || m.Index != 3 || !strings.Contains(err.Error(), "stop here") {
		t.Fatalf("err = %v", err)
	}
}

type badInit struct{ counter }

func (b *badInit) Init(itf.State) error { return errors.New("no init") }

func TestTraceInitErrorAndEmpty(t *testing.T) {
	if err := Trace(parse(t), Adapter[abs](&badInit{}), Options[abs]{}); err == nil || !strings.Contains(err.Error(), "no init") {
		t.Errorf("err = %v", err)
	}
	if err := Trace(&itf.Trace{}, Adapter[abs](&counter{}), Options[abs]{}); err == nil {
		t.Error("empty trace: want error")
	}
	// init state itself is compared
	tr := parse(t)
	tr.States[0].Vars["last"] = "bogus"
	if err := Trace(tr, Adapter[abs](&counter{}), Options[abs]{}); err == nil || !strings.Contains(err.Error(), "state 0") {
		t.Errorf("err = %v", err)
	}
}

func TestFilesNaturalOrderAndDir(t *testing.T) {
	dir := t.TempDir()
	for _, n := range []string{"trace_10.itf.json", "trace_2.itf.json", "trace_1.itf.json", "notes.txt"} {
		if err := os.WriteFile(filepath.Join(dir, n), []byte(counterTrace), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	files, err := Files(dir)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, f := range files {
		names = append(names, filepath.Base(f))
	}
	want := []string{"trace_1.itf.json", "trace_2.itf.json", "trace_10.itf.json"}
	if !reflect.DeepEqual(names, want) {
		t.Errorf("files = %v, want %v", names, want)
	}
	n := 0
	Dir(t, dir, func() Adapter[abs] { n++; return &counter{} }, Options[abs]{})
	if n != 3 {
		t.Errorf("adapters created = %d", n)
	}
}

func TestNaturalLess(t *testing.T) {
	cases := []struct {
		a, b string
		want bool
	}{
		{"a2", "a10", true}, {"a10", "a2", false}, {"a", "b", true}, {"a1", "a1", false},
		{"a01", "a1", false}, {"a1", "a01", true}, {"x", "x1", true},
	}
	for _, c := range cases {
		if got := naturalLess(c.a, c.b); got != c.want {
			t.Errorf("naturalLess(%q,%q) = %v", c.a, c.b, got)
		}
	}
}

func TestTransitions(t *testing.T) {
	tr := parse(t)
	var got []string
	for st := range Transitions(tr) {
		k, _ := itf.Int64(st.Picks["k"])
		pre, _ := itf.Int64(st.Pre.Vars["n"])
		post, _ := itf.Int64(st.Post.Vars["n"])
		got = append(got, fmt.Sprintf("%d:%s(%d):%d->%d", st.Index, st.Action, k, pre, post))
	}
	want := []string{"1:inc(3):5->8", "2:dec(2):8->6", "3:dec(7):6->6", "4:reset(0):6->0"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("transitions = %v, want %v", got, want)
	}
	// early break
	n := 0
	for range Transitions(tr) {
		n++
		break
	}
	if n != 1 {
		t.Errorf("break: %d", n)
	}
	for range Transitions(nil) {
		t.Error("nil trace has no transitions")
	}
	one := &itf.Trace{States: tr.States[:1]}
	for range Transitions(one) {
		t.Error("init-only trace has no transitions")
	}
}

func TestRequire(t *testing.T) {
	req := Require{Status: "ok", InitAction: "init"}
	if err := req.Check(parse(t)); err != nil {
		t.Fatal(err)
	}
	tr := parse(t)
	tr.Meta["status"] = "violation"
	if err := req.Check(tr); err == nil || !strings.Contains(err.Error(), `"violation"`) {
		t.Errorf("violation: %v", err)
	}
	err := Trace(tr, Adapter[abs](&counter{}), Options[abs]{Require: req})
	var m *Mismatch
	if !errors.As(err, &m) || m.Index != 0 {
		t.Errorf("Trace with violation status: %v", err)
	}
	tr = parse(t)
	delete(tr.Meta, "status")
	if err := req.Check(tr); err == nil {
		t.Error("missing status: want error")
	}
	if err := (Require{InitAction: "init"}).Check(tr); err != nil {
		t.Errorf("status not required: %v", err)
	}
	tr = parse(t)
	tr.States[0].Vars["mbt::actionTaken"] = "inc"
	if err := req.Check(tr); err == nil || !strings.Contains(err.Error(), `"inc"`) {
		t.Errorf("bad init action: %v", err)
	}
	delete(tr.States[0].Vars, "mbt::actionTaken")
	if err := req.Check(tr); err == nil {
		t.Error("missing init action: want error")
	}
	if err := (Require{}).Check(tr); err != nil {
		t.Errorf("zero Require: %v", err)
	}
	if err := (Require{}).Check(&itf.Trace{}); err == nil {
		t.Error("empty trace: want error")
	}
}

func TestCoverage(t *testing.T) {
	cov := NewCoverage()
	err := Trace(parse(t), Adapter[abs](&counter{}), Options[abs]{
		Coverage: cov,
		Label: func(s Step, model abs) []string {
			return []string{s.Action + ":" + model.Last, s.Action + ":" + model.Last}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if cov.Transitions() != 4 || cov.Count("dec:ok") != 1 || cov.Count("dec:rejected") != 1 || cov.Count("inc:ok") != 1 || cov.Count("init:init") != 0 {
		t.Errorf("coverage = %s", cov)
	}
	if err := cov.Check(4, "inc:ok", "dec:rejected", "reset:ok"); err != nil {
		t.Error(err)
	}
	err = cov.Check(5, "inc:ok", "inc:rejected", "reset:rejected")
	if err == nil {
		t.Fatal("want error")
	}
	for _, s := range []string{"4 transitions, want >= 5", "never covered: inc:rejected, reset:rejected", "dec:ok=1"} {
		if !strings.Contains(err.Error(), s) {
			t.Errorf("error %q lacks %q", err, s)
		}
	}
	if m := cov.Missing("inc:ok", "x"); !reflect.DeepEqual(m, []string{"x"}) {
		t.Errorf("missing = %v", m)
	}
	if c := cov.Counts(); len(c) != 4 {
		t.Errorf("counts = %v", c)
	}
	// without a labeller only transitions are counted; a mismatching step is not recorded
	cov = NewCoverage()
	_ = Trace(parse(t), Adapter[abs](&counter{bugAt: 5}), Options[abs]{Coverage: cov})
	if cov.Transitions() != 0 || len(cov.Counts()) != 0 {
		t.Errorf("coverage = %s", cov)
	}
	// the zero value works
	var z Coverage
	z.Record("a")
	if z.Count("a") != 1 {
		t.Error("zero value")
	}
}

// A directory with only an init-only trace replays "successfully"; coverage
// is what makes that fail.
func TestCoverageCatchesInitOnlyTraces(t *testing.T) {
	dir := t.TempDir()
	tr := `{"#meta":{"status":"ok"},"vars":["n","last"],"states":[
  {"#meta":{"index":0},"n":{"#bigint":"5"},"last":"init","mbt::actionTaken":"init"}]}`
	if err := os.WriteFile(filepath.Join(dir, "trace_0.itf.json"), []byte(tr), 0o644); err != nil {
		t.Fatal(err)
	}
	cov := NewCoverage()
	Dir(t, dir, func() Adapter[abs] { return &counter{} }, Options[abs]{Coverage: cov, Require: Require{Status: "ok", InitAction: "init"}})
	if err := cov.Check(1); err == nil || !strings.Contains(err.Error(), "0 transitions") {
		t.Errorf("init-only coverage: %v", err)
	}
}

// NewLabel gives every trace a fresh labeller: a label that depends on
// earlier transitions of the same trace (here: "a dec after an inc") does not
// leak into the next trace.
func TestNewLabelPerTrace(t *testing.T) {
	calls := 0
	o := Options[abs]{
		Coverage: NewCoverage(),
		NewLabel: func() func(Step, abs) []string {
			calls++
			sawInc := false
			return func(s Step, _ abs) []string {
				if s.Action == "inc" {
					sawInc = true
				}
				if s.Action == "dec" && sawInc {
					return []string{"dec-after-inc"}
				}
				return []string{s.Action}
			}
		},
	}
	if err := Trace(parse(t), Adapter[abs](&counter{}), o); err != nil {
		t.Fatal(err)
	}
	// second trace: no inc, so its dec must not be labelled dec-after-inc
	noInc, err := itf.Parse([]byte(`{"#meta":{"status":"ok"},"vars":["n","last"],"states":[
  {"#meta":{"index":0},"n":{"#bigint":"5"},"last":"init","mbt::actionTaken":"init"},
  {"#meta":{"index":1},"n":{"#bigint":"3"},"last":"ok","mbt::actionTaken":"dec",
   "mbt::nondetPicks":{"k":{"tag":"Some","value":{"#bigint":"2"}}}}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if err := Trace(noInc, Adapter[abs](&counter{}), o); err != nil {
		t.Fatal(err)
	}
	if calls != 2 || o.Coverage.Count("dec-after-inc") != 2 || o.Coverage.Count("dec") != 1 || o.Coverage.Transitions() != 5 {
		t.Errorf("calls %d, coverage %s", calls, o.Coverage)
	}
	// without Coverage the labeller is not built
	calls = 0
	o.Coverage = nil
	if err := Trace(parse(t), Adapter[abs](&counter{}), o); err != nil || calls != 0 {
		t.Errorf("no coverage: calls %d, err %v", calls, err)
	}
	// Label and NewLabel together are ambiguous
	o.Coverage, o.Label = NewCoverage(), func(Step, abs) []string { return nil }
	if err := Trace(parse(t), Adapter[abs](&counter{}), o); err == nil || !strings.Contains(err.Error(), "both Label and NewLabel") {
		t.Errorf("Label+NewLabel: err = %v", err)
	}
}
