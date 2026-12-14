// Package conformance replays Quint ITF traces against the implementation
// ((B) in DESIGN §2) and checks every Quint transition with the Lean oracle
// ((C)).
package conformance

import (
	"fmt"

	"example.com/guardrail/itf"
	"example.com/guardrail/replay"
	"example.com/ledger/internal/harness"
	"example.com/ledger/ledger"
	"example.com/ledger/spec"
)

// Obs is the abstract state compared after every step: the canonical state
// and the response of the last operation.
type Obs struct {
	State spec.State
	Resp  spec.Resp
}

// OpFromStep maps a Quint step to an oracle/implementation op (DESIGN §5.3.3).
// retryReserve reads src/dst/amount of holds[key] from the pre-state.
func OpFromStep(action string, picks map[string]itf.Value, pre itf.State) (spec.Op, error) {
	key := func() (string, error) {
		v, ok := picks["key"]
		if !ok {
			return "", fmt.Errorf("action %s: no nondet pick \"key\"", action)
		}
		return itf.Str(v)
	}
	switch action {
	case "reserve":
		k, err := key()
		if err != nil {
			return spec.Op{}, err
		}
		var src, dst string
		var amt int64
		for name, dstp := range map[string]*string{"src": &src, "dst": &dst} {
			v, ok := picks[name]
			if !ok {
				return spec.Op{}, fmt.Errorf("reserve: no nondet pick %q", name)
			}
			if *dstp, err = itf.Str(v); err != nil {
				return spec.Op{}, err
			}
		}
		v, ok := picks["amount"]
		if !ok {
			return spec.Op{}, fmt.Errorf("reserve: no nondet pick \"amount\"")
		}
		if amt, err = itf.Int64(v); err != nil {
			return spec.Op{}, err
		}
		return spec.Reserve(k, src, dst, amt), nil
	case "retryReserve":
		k, err := key()
		if err != nil {
			return spec.Op{}, err
		}
		st, _, err := spec.FromITF(pre)
		if err != nil {
			return spec.Op{}, err
		}
		for _, h := range st.Holds {
			if h.Key == k {
				return spec.Reserve(k, h.Src, h.Dst, h.Amount), nil
			}
		}
		return spec.Op{}, fmt.Errorf("retryReserve: key %q not in pre-state holds", k)
	case "commit", "cancel", "expire":
		k, err := key()
		if err != nil {
			return spec.Op{}, err
		}
		typ := map[string]string{"commit": spec.OpCommit, "cancel": spec.OpCancel, "expire": spec.OpExpire}[action]
		return spec.KeyOp(typ, k), nil
	case "tick":
		return spec.Tick(), nil
	}
	return spec.Op{}, fmt.Errorf("unknown action %q", action)
}

// Adapter drives a ledger.Service from a Quint trace.
type Adapter struct {
	svc  *ledger.Service
	clk  *ledger.ManualClock
	last spec.Resp
}

var _ replay.Adapter[Obs] = (*Adapter)(nil)

// Init: ledger.NewChecked(balances(state0), ManualClock{now(state0)}).
// An initial state outside the ledger's input contract (negative now or
// balance, total above ledger.MaxTotalSupply, now beyond ledger.MaxTime) is
// returned as an error, which replay reports as a mismatch at step 0.
func (a *Adapter) Init(s0 itf.State) error {
	st, _, err := spec.FromITF(s0)
	if err != nil {
		return err
	}
	bals := map[string]int64{}
	for _, b := range st.Balances {
		bals[b.Account] = b.Balance
	}
	clk, err := ledger.NewManualClock(st.Now)
	if err != nil {
		return fmt.Errorf("init: %w", err)
	}
	svc, err := ledger.NewChecked(bals, clk)
	if err != nil {
		return fmt.Errorf("init: %w", err)
	}
	a.clk, a.svc = clk, svc
	a.last = spec.Resp{Outcome: spec.OutcomeInit}
	return nil
}

// Apply performs the step's action on the service.
func (a *Adapter) Apply(s replay.Step) error {
	op, err := OpFromStep(s.Action, s.Picks, s.Pre)
	if err != nil {
		return err
	}
	a.last, err = harness.Apply(a.svc, a.clk, op)
	return err
}

// Observe returns the implementation's canonical state and last response.
func (a *Adapter) Observe() (Obs, error) {
	return Obs{State: spec.FromSnapshot(a.svc.Snapshot()), Resp: a.last}, nil
}

// Abstract maps a Quint state (ghost variables ignored).
func (a *Adapter) Abstract(s itf.State) (Obs, error) {
	st, resp, err := spec.FromITF(s)
	return Obs{State: st, Resp: resp}, err
}

// Labeler computes the coverage labels of one trace's transitions, in
// order. The race labels depend on earlier transitions (harness.Race), so
// (B) and (C) use one Labeler per trace.
type Labeler struct{ race harness.Race }

// NewLabel is the replay.Options.NewLabel of (B): a fresh Labeler per trace,
// labelling each transition from the model's pre-state, the op and the
// model's response/post-state.
func NewLabel() func(s replay.Step, model Obs) []string {
	l := &Labeler{}
	return func(s replay.Step, model Obs) []string {
		pre, _, err := spec.FromITF(s.Pre)
		if err != nil {
			return []string{"error:pre"}
		}
		op, err := OpFromStep(s.Action, s.Picks, s.Pre)
		if err != nil {
			return []string{"error:op"}
		}
		return l.Labels(s.Action, spec.Case{Pre: pre, Op: op, Resp: model.Resp, Post: model.State})
	}
}

// Labels are the coverage labels of the next transition of the trace:
//
//   - "action:<quint action>" (reserve, retryReserve, commit, ...);
//   - "<Op>:<resp>", e.g. "Reserve:ok", "Expire:rejected(NotYetExpired)";
//   - the Commit-vs-Expire race (DESIGN §4.4, harness.Race): "race:Commit:ok"
//     (Commit of a Held hold at or past its deadline, where Expire was also
//     enabled), "race:Expire:ok" (Expire of a Held hold at/after its
//     deadline), "race:Expire-after-Commit" and "race:Commit-after-Expire"
//     (the loser gets HoldNotActive on a key whose winner settled it at or
//     after the deadline earlier in the same trace; a settlement before the
//     deadline is no race);
//   - shapes: "shape:feeCap" (Reserve ok with fee = FEE_CAP),
//     "shape:feeCapBinds" (Reserve ok with amount >= 167, where the cap
//     changes the fee), "shape:exactBalance" (Reserve ok leaving src at 0).
func (l *Labeler) Labels(action string, c spec.Case) []string {
	ls := []string{"action:" + action, c.Op.Type + ":" + c.Resp.String()}
	ls = append(ls, l.race.Labels(c)...)
	if c.Op.Type != spec.OpReserve || c.Resp.Outcome != string(ledger.OutcomeOK) || c.Op.Amount == nil {
		return ls
	}
	for _, h := range c.Post.Holds {
		if h.Key == c.Op.Key && h.Fee == ledger.FeeCap {
			ls = append(ls, "shape:feeCap")
		}
	}
	if *c.Op.Amount >= feeCapBindsFrom {
		ls = append(ls, "shape:feeCapBinds")
	}
	for _, b := range c.Post.Balances {
		if b.Account == c.Op.Src && b.Balance == 0 {
			ls = append(ls, "shape:exactBalance")
		}
	}
	return ls
}

// feeCapBindsFrom is the smallest amount whose uncapped fee exceeds FEE_CAP:
// ceil(167*300/10000) = 6 > 5 (for 134..166 the fee is 5 with or without the cap).
const feeCapBindsFrom = 167

// Diff reports response and state differences ("" if equal).
func Diff(model, impl Obs) string {
	d := ""
	if model.Resp.String() != impl.Resp.String() {
		d += fmt.Sprintf("  resp: quint %s, go %s\n", model.Resp, impl.Resp)
	}
	d += spec.Diff(model.State, impl.State, "quint", "go")
	return d
}
