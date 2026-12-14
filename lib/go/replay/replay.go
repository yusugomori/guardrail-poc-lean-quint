// Package replay is a generic driver that replays ITF traces (e.g. from
// `quint run --mbt`) against an implementation through an Adapter and
// compares, after every step, an abstraction of the implementation state with
// an abstraction of the model state.
//
// The package knows nothing about any particular application: the Adapter
// maps model actions to implementation calls and both sides to a common
// abstract type A.
package replay

import (
	"fmt"
	"iter"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"

	"example.com/guardrail/itf"
)

// Step is one transition of a trace: Pre --Action(Picks)--> Post.
type Step struct {
	Index  int // index of Post in the trace (1-based for transitions; 0 for init)
	Action string
	Picks  map[string]itf.Value
	Pre    itf.State
	Post   itf.State
}

// Adapter connects a trace to an implementation.
type Adapter[A any] interface {
	// Init creates a fresh implementation from the initial model state.
	Init(s0 itf.State) error
	// Apply performs the step's action on the implementation.
	Apply(step Step) error
	// Observe returns the abstract implementation state (may include the last response).
	Observe() (A, error)
	// Abstract maps a model state to the abstract type.
	Abstract(s itf.State) (A, error)
}

// Options customise Trace and Dir.
type Options[A any] struct {
	// Diff returns "" when model and impl agree, otherwise a description of the
	// difference. Default: reflect.DeepEqual, rendering both with %#v.
	Diff func(model, impl A) string
	// OnStep, if set, is called for every step (including init, with
	// Action "init" and Index 0) after the implementation was observed and
	// before the comparison. A non-nil error aborts the replay.
	OnStep func(s Step, model, impl A) error
	// Require holds trace-level preconditions checked before replaying
	// (e.g. #meta.status == "ok", state 0 produced by "init").
	Require Require
	// Coverage, if non-nil, records every transition (Index >= 1) that
	// replayed without a mismatch, labelled by Label (if set). The caller
	// inspects it after Trace/Dir (e.g. with Coverage.Require).
	Coverage *Coverage
	// Label returns the coverage labels of a transition (e.g.
	// "Commit:ok"), given the abstract model post-state. Only used with Coverage.
	Label func(s Step, model A) []string
	// NewLabel, if set, is called once at the start of every trace and
	// returns that trace's labeller: for labels that depend on earlier
	// transitions of the same trace (e.g. which operation won a race on a
	// key). Labellers of different traces share no state, so Trace may run
	// concurrently on several traces with the same Options. Only used with
	// Coverage; setting both Label and NewLabel is an error.
	NewLabel func() func(s Step, model A) []string
}

// Require holds trace-level preconditions. The zero value checks nothing.
type Require struct {
	// Status, if non-empty, is the required "#meta.status" (e.g. "ok"; Quint
	// writes "violation" for traces that end in an invariant violation).
	Status string
	// InitAction, if non-empty, is the required mbt::actionTaken of state 0
	// (e.g. "init"). A missing action is an error.
	InitAction string
}

// Check returns an error if tr does not meet r.
func (r Require) Check(tr *itf.Trace) error {
	if tr == nil || len(tr.States) == 0 {
		return fmt.Errorf("trace has no states")
	}
	if r.Status != "" && tr.Status() != r.Status {
		return fmt.Errorf("trace #meta.status is %q, want %q", tr.Status(), r.Status)
	}
	if r.InitAction != "" {
		if a := tr.States[0].ActionTaken(); a != r.InitAction {
			return fmt.Errorf("state 0: action %q, want %q", a, r.InitAction)
		}
	}
	return nil
}

// Transitions yields the transitions of tr in order: Step{Index: i,
// Pre: States[i-1], Post: States[i], Action and Picks of States[i]} for
// i = 1..len(States)-1. Use it to build per-transition checks (e.g. oracle
// cases) without hand-rolling the pre/post pairing.
func Transitions(tr *itf.Trace) iter.Seq[Step] {
	return func(yield func(Step) bool) {
		if tr == nil {
			return
		}
		for i := 1; i < len(tr.States); i++ {
			post := tr.States[i]
			if !yield(Step{Index: i, Action: post.ActionTaken(), Picks: post.NondetPicks(), Pre: tr.States[i-1], Post: post}) {
				return
			}
		}
	}
}

// Mismatch describes where a replay diverged.
type Mismatch struct {
	File   string
	Index  int
	Action string
	Picks  map[string]itf.Value
	Diff   string // non-empty for state/response mismatches
	Err    error  // non-nil when an adapter call failed
}

func (m *Mismatch) Error() string {
	var b strings.Builder
	file := m.File
	if file == "" {
		file = "<trace>"
	}
	fmt.Fprintf(&b, "%s: state %d (action %q", file, m.Index, m.Action)
	if len(m.Picks) > 0 {
		b.WriteString(", picks ")
		b.WriteString(FormatPicks(m.Picks))
	}
	b.WriteString("): ")
	if m.Err != nil {
		b.WriteString(m.Err.Error())
	}
	if m.Diff != "" {
		if m.Err != nil {
			b.WriteString("; ")
		}
		b.WriteString("model/impl mismatch:\n")
		b.WriteString(m.Diff)
	}
	return b.String()
}

func (m *Mismatch) Unwrap() error { return m.Err }

// FormatPicks renders picks deterministically, e.g. {amount=40, key="k1"}.
func FormatPicks(p map[string]itf.Value) string {
	ks := make([]string, 0, len(p))
	for k := range p {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	parts := make([]string, len(ks))
	for i, k := range ks {
		parts[i] = k + "=" + formatValue(p[k])
	}
	return "{" + strings.Join(parts, ", ") + "}"
}

func formatValue(v itf.Value) string {
	switch x := v.(type) {
	case string:
		return strconv.Quote(x)
	case interface{ String() string }:
		return x.String()
	default:
		return itf.Describe(v)
	}
}

// DefaultDiff compares with reflect.DeepEqual and renders both sides with %#v.
func DefaultDiff[A any](model, impl A) string {
	if reflect.DeepEqual(model, impl) {
		return ""
	}
	return fmt.Sprintf("  model: %#v\n  impl:  %#v", model, impl)
}

// Trace replays tr through ad. It returns nil on success, a *Mismatch for
// divergences and adapter failures.
func Trace[A any](tr *itf.Trace, ad Adapter[A], o Options[A]) error {
	diff := o.Diff
	if diff == nil {
		diff = DefaultDiff[A]
	}
	file := ""
	if tr != nil {
		file = tr.Path
	}
	if tr == nil || len(tr.States) == 0 {
		return &Mismatch{File: file, Err: fmt.Errorf("trace has no states")}
	}
	if err := o.Require.Check(tr); err != nil {
		return &Mismatch{File: file, Index: 0, Action: tr.States[0].ActionTaken(), Err: err}
	}
	label := o.Label
	if o.NewLabel != nil {
		if o.Label != nil {
			return &Mismatch{File: file, Index: 0, Action: tr.States[0].ActionTaken(),
				Err: fmt.Errorf("replay.Options: both Label and NewLabel are set")}
		}
		if o.Coverage != nil {
			label = o.NewLabel()
		}
	}
	check := func(st Step) error {
		fail := func(err error) error {
			return &Mismatch{File: file, Index: st.Index, Action: st.Action, Picks: st.Picks, Err: err}
		}
		impl, err := ad.Observe()
		if err != nil {
			return fail(fmt.Errorf("observe: %w", err))
		}
		model, err := ad.Abstract(st.Post)
		if err != nil {
			return fail(fmt.Errorf("abstract model state: %w", err))
		}
		if o.OnStep != nil {
			if err := o.OnStep(st, model, impl); err != nil {
				return fail(fmt.Errorf("OnStep: %w", err))
			}
		}
		if d := diff(model, impl); d != "" {
			return &Mismatch{File: file, Index: st.Index, Action: st.Action, Picks: st.Picks, Diff: d}
		}
		if o.Coverage != nil && st.Index > 0 {
			var labels []string
			if label != nil {
				labels = label(st, model)
			}
			o.Coverage.Record(labels...)
		}
		return nil
	}

	s0 := tr.States[0]
	init := Step{Index: 0, Action: s0.ActionTaken(), Picks: s0.NondetPicks(), Pre: s0, Post: s0}
	if init.Action == "" {
		init.Action = "init"
	}
	if err := ad.Init(s0); err != nil {
		return &Mismatch{File: file, Index: 0, Action: init.Action, Err: fmt.Errorf("init: %w", err)}
	}
	if err := check(init); err != nil {
		return err
	}
	for st := range Transitions(tr) {
		if err := ad.Apply(st); err != nil {
			return &Mismatch{File: file, Index: st.Index, Action: st.Action, Picks: st.Picks, Err: fmt.Errorf("apply: %w", err)}
		}
		if err := check(st); err != nil {
			return err
		}
	}
	return nil
}

// Files returns the *.itf.json files of dir, sorted naturally (trace_2 before trace_10).
func Files(dir string) ([]string, error) {
	ents, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, e := range ents {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".itf.json") {
			out = append(out, filepath.Join(dir, e.Name()))
		}
	}
	sort.Slice(out, func(i, j int) bool { return naturalLess(filepath.Base(out[i]), filepath.Base(out[j])) })
	return out, nil
}

// naturalLess compares strings treating digit runs as numbers.
func naturalLess(a, b string) bool {
	for a != "" && b != "" {
		da, db := digitPrefix(a), digitPrefix(b)
		if da != "" && db != "" {
			na, _ := strconv.ParseUint(da, 10, 64)
			nb, _ := strconv.ParseUint(db, 10, 64)
			if na != nb {
				return na < nb
			}
			if len(da) != len(db) {
				return len(da) < len(db)
			}
			a, b = a[len(da):], b[len(db):]
			continue
		}
		if a[0] != b[0] {
			return a[0] < b[0]
		}
		a, b = a[1:], b[1:]
	}
	return len(a) < len(b)
}

func digitPrefix(s string) string {
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i++
	}
	return s[:i]
}

// Dir replays every *.itf.json file in dir, each in its own subtest named
// after the file. A fresh adapter is created per file. An empty or missing
// directory is a test failure (callers implement skip policies before calling Dir).
// Dir does not judge coverage: when o.Coverage is set, check it afterwards
// (a directory holding a single init-only trace replays "successfully").
func Dir[A any](t *testing.T, dir string, newAd func() Adapter[A], o Options[A]) {
	t.Helper()
	files, err := Files(dir)
	if err != nil {
		t.Fatalf("replay.Dir: %v", err)
	}
	if len(files) == 0 {
		t.Fatalf("replay.Dir: no *.itf.json files in %s", dir)
	}
	for _, f := range files {
		t.Run(filepath.Base(f), func(t *testing.T) {
			tr, err := itf.ParseFile(f)
			if err != nil {
				t.Fatal(err)
			}
			if err := Trace(tr, newAd(), o); err != nil {
				t.Error(err)
			}
		})
	}
}
