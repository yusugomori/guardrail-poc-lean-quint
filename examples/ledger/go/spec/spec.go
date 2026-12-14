// Package spec defines the canonical ledger State/Op/Resp/Case JSON shared
// by the Lean oracle input (DESIGN §5.1.1) and the Quint conformance
// comparison (§5.3.2), plus conversions from the implementation
// (ledger.Snapshot) and from Quint ITF states.
//
// This package is part of the trusted computing base (DESIGN §8): an
// encoding mistake here is not caught by proofs, only by the golden cases.
package spec

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"

	"example.com/guardrail/itf"
	"example.com/ledger/ledger"
)

// State is the canonical state: balances sorted by account, holds by key
// (byte order, strictly increasing). Slices are never nil (they encode as []).
type State struct {
	Now      int64        `json:"now"`
	FeePool  int64        `json:"feePool"`
	Balances []BalanceRow `json:"balances"`
	Holds    []HoldRow    `json:"holds"`
}

// BalanceRow is one available balance.
type BalanceRow struct {
	Account string `json:"account"`
	Balance int64  `json:"balance"`
}

// HoldRow is one hold.
type HoldRow struct {
	Key       string `json:"key"`
	Src       string `json:"src"`
	Dst       string `json:"dst"`
	Amount    int64  `json:"amount"`
	Fee       int64  `json:"fee"`
	ExpiresAt int64  `json:"expiresAt"`
	Status    string `json:"status"`
}

// Resp is an operation response. Reason is non-nil iff Outcome == "rejected".
type Resp struct {
	Outcome string  `json:"outcome"`
	Reason  *string `json:"reason"`
}

// Op is an operation. Reserve uses key/src/dst/amount; Commit/Cancel/Expire
// use key; Tick has no fields.
type Op struct {
	Type   string `json:"type"`
	Key    string `json:"key,omitempty"`
	Src    string `json:"src,omitempty"`
	Dst    string `json:"dst,omitempty"`
	Amount *int64 `json:"amount,omitempty"`
}

// Case is one oracle input line.
type Case struct {
	ID   string `json:"id"`
	Pre  State  `json:"pre"`
	Op   Op     `json:"op"`
	Resp Resp   `json:"resp"`
	Post State  `json:"post"`
}

// Op types.
const (
	OpReserve = "Reserve"
	OpCommit  = "Commit"
	OpCancel  = "Cancel"
	OpExpire  = "Expire"
	OpTick    = "Tick"
)

// OutcomeInit is the pseudo-outcome FromITF returns for Quint's initial
// lastResult (Init). It is not a valid oracle outcome.
const OutcomeInit = "init"

// Reserve builds a Reserve op.
func Reserve(key, src, dst string, amount int64) Op {
	return Op{Type: OpReserve, Key: key, Src: src, Dst: dst, Amount: &amount}
}

// KeyOp builds a Commit/Cancel/Expire op.
func KeyOp(typ, key string) Op { return Op{Type: typ, Key: key} }

// Tick builds a Tick op.
func Tick() Op { return Op{Type: OpTick} }

// OK, Replayed and Rejected build responses.
func OK() Resp       { return Resp{Outcome: string(ledger.OutcomeOK)} }
func Replayed() Resp { return Resp{Outcome: string(ledger.OutcomeReplayed)} }
func Rejected(r string) Resp {
	return Resp{Outcome: string(ledger.OutcomeRejected), Reason: &r}
}

// FromResult converts an implementation result.
func FromResult(r ledger.Result) Resp {
	resp := Resp{Outcome: string(r.Outcome)}
	if r.Reason != "" {
		s := string(r.Reason)
		resp.Reason = &s
	}
	return resp
}

// String renders a response as "ok", "replayed" or "rejected(Reason)".
func (r Resp) String() string {
	if r.Reason != nil {
		return r.Outcome + "(" + *r.Reason + ")"
	}
	return r.Outcome
}

// Canonical returns a copy with rows sorted and nil slices replaced by empty ones.
func (s State) Canonical() State {
	out := State{Now: s.Now, FeePool: s.FeePool,
		Balances: append([]BalanceRow{}, s.Balances...),
		Holds:    append([]HoldRow{}, s.Holds...)}
	sort.Slice(out.Balances, func(i, j int) bool { return out.Balances[i].Account < out.Balances[j].Account })
	sort.Slice(out.Holds, func(i, j int) bool { return out.Holds[i].Key < out.Holds[j].Key })
	return out
}

// FromSnapshot converts an implementation snapshot to canonical form.
func FromSnapshot(s ledger.Snapshot) State {
	st := State{Now: s.Now, FeePool: s.FeePool, Balances: []BalanceRow{}, Holds: []HoldRow{}}
	for a, b := range s.Balances {
		st.Balances = append(st.Balances, BalanceRow{Account: a, Balance: b})
	}
	for k, h := range s.Holds {
		st.Holds = append(st.Holds, HoldRow{Key: k, Src: h.Src, Dst: h.Dst, Amount: h.Amount,
			Fee: h.Fee, ExpiresAt: h.ExpiresAt, Status: string(h.Status)})
	}
	return st.Canonical()
}

// ToSnapshot converts a canonical state to an implementation snapshot
// (for ledger.Restore). Duplicate accounts or keys are errors.
func ToSnapshot(s State) (ledger.Snapshot, error) {
	snap := ledger.Snapshot{Now: s.Now, FeePool: s.FeePool,
		Balances: make(map[string]int64, len(s.Balances)), Holds: make(map[string]ledger.Hold, len(s.Holds))}
	for _, b := range s.Balances {
		if _, dup := snap.Balances[b.Account]; dup {
			return ledger.Snapshot{}, fmt.Errorf("spec: duplicate account %q", b.Account)
		}
		snap.Balances[b.Account] = b.Balance
	}
	for _, h := range s.Holds {
		if _, dup := snap.Holds[h.Key]; dup {
			return ledger.Snapshot{}, fmt.Errorf("spec: duplicate hold key %q", h.Key)
		}
		snap.Holds[h.Key] = ledger.Hold{Key: h.Key, Src: h.Src, Dst: h.Dst, Amount: h.Amount,
			Fee: h.Fee, ExpiresAt: h.ExpiresAt, Status: ledger.Status(h.Status)}
	}
	return snap, nil
}

// ITFVars are the compared state variables of the Quint model (DESIGN §5.2.1).
var ITFVars = []string{"balances", "holds", "feePool", "now", "lastResult"}

// Ignored ITF variable prefixes: ghost variables (invariants only) and
// quint's mbt metadata.
const (
	ghostPrefix = "ghost"
	mbtPrefix   = "mbt::"
)

// holdFields are the fields of the Quint Hold record, exactly.
var holdFields = []string{"src", "dst", "amount", "fee", "expiresAt", "status"}

// CheckITFVars rejects drift between the model and this mapping: every
// variable must be one of ITFVars, or start with "ghost" or "mbt::". A new
// model variable that is not a ghost would otherwise be silently ignored by
// the comparison.
func CheckITFVars(s itf.State) error {
	var unknown []string
	for name := range s.Vars {
		if slices.Contains(ITFVars, name) || strings.HasPrefix(name, ghostPrefix) || strings.HasPrefix(name, mbtPrefix) {
			continue
		}
		unknown = append(unknown, name)
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return fmt.Errorf("spec: ITF state %d has unknown variable(s) %s (not compared; allowed: %s, ghost*, mbt::*)",
			s.Index, strings.Join(unknown, ", "), strings.Join(ITFVars, ", "))
	}
	return nil
}

// FromITF converts a Quint ITF state of module `ledger` (DESIGN §5.2.1):
// balances, holds, feePool, now and lastResult. Variables named ghost* and
// mbt::* are ignored; any other variable is an error (CheckITFVars), and so
// is a hold record whose fields are not exactly src, dst, amount, fee,
// expiresAt, status. lastResult Init maps to Resp{Outcome: OutcomeInit}.
func FromITF(s itf.State) (State, Resp, error) {
	var st State
	if err := CheckITFVars(s); err != nil {
		return st, Resp{}, err
	}
	get := func(name string) (itf.Value, error) {
		v, ok := s.Vars[name]
		if !ok {
			return nil, fmt.Errorf("spec: ITF state %d has no variable %q", s.Index, name)
		}
		return v, nil
	}
	wrap := func(name string, err error) error {
		return fmt.Errorf("spec: ITF state %d, %s: %w", s.Index, name, err)
	}

	v, err := get("now")
	if err != nil {
		return st, Resp{}, err
	}
	if st.Now, err = itf.Int64(v); err != nil {
		return st, Resp{}, wrap("now", err)
	}
	if v, err = get("feePool"); err != nil {
		return st, Resp{}, err
	}
	if st.FeePool, err = itf.Int64(v); err != nil {
		return st, Resp{}, wrap("feePool", err)
	}

	if v, err = get("balances"); err != nil {
		return st, Resp{}, err
	}
	bals, err := itf.StrMap(v)
	if err != nil {
		return st, Resp{}, wrap("balances", err)
	}
	st.Balances = make([]BalanceRow, 0, len(bals))
	for a, bv := range bals {
		b, err := itf.Int64(bv)
		if err != nil {
			return st, Resp{}, wrap("balances["+a+"]", err)
		}
		st.Balances = append(st.Balances, BalanceRow{Account: a, Balance: b})
	}

	if v, err = get("holds"); err != nil {
		return st, Resp{}, err
	}
	holds, err := itf.StrMap(v)
	if err != nil {
		return st, Resp{}, wrap("holds", err)
	}
	st.Holds = make([]HoldRow, 0, len(holds))
	for k, hv := range holds {
		h, err := holdFromITF(k, hv)
		if err != nil {
			return st, Resp{}, wrap("holds["+k+"]", err)
		}
		st.Holds = append(st.Holds, h)
	}

	if v, err = get("lastResult"); err != nil {
		return st, Resp{}, err
	}
	resp, err := RespFromITF(v)
	if err != nil {
		return st, Resp{}, wrap("lastResult", err)
	}
	return st.Canonical(), resp, nil
}

func holdFromITF(key string, v itf.Value) (HoldRow, error) {
	rec, err := itf.AsRecord(v)
	if err != nil {
		return HoldRow{}, err
	}
	var extra []string
	for name := range rec {
		if !slices.Contains(holdFields, name) {
			extra = append(extra, name)
		}
	}
	if len(extra) > 0 || len(rec) != len(holdFields) {
		sort.Strings(extra)
		return HoldRow{}, fmt.Errorf("hold record must have exactly the fields %s; unknown: %v, got %d field(s)",
			strings.Join(holdFields, ", "), extra, len(rec))
	}
	h := HoldRow{Key: key}
	str := func(name string, dst *string) error {
		fv, err := rec.Field(name)
		if err != nil {
			return err
		}
		*dst, err = itf.Str(fv)
		return err
	}
	num := func(name string, dst *int64) error {
		fv, err := rec.Field(name)
		if err != nil {
			return err
		}
		*dst, err = itf.Int64(fv)
		return err
	}
	for _, e := range []error{str("src", &h.Src), str("dst", &h.Dst), num("amount", &h.Amount),
		num("fee", &h.Fee), num("expiresAt", &h.ExpiresAt)} {
		if e != nil {
			return HoldRow{}, e
		}
	}
	sv, err := rec.Field("status")
	if err != nil {
		return HoldRow{}, err
	}
	tag, val, ok := itf.AsVariant(sv)
	if !ok || !itf.IsUnit(val) || !ledger.Status(tag).Valid() {
		return HoldRow{}, fmt.Errorf("bad status %s", itf.Describe(sv))
	}
	h.Status = tag
	return h, nil
}

// RespFromITF converts a Quint `Result` value: Ok -> ok, Replayed ->
// replayed, Rejected(R) -> rejected R, Init -> OutcomeInit.
func RespFromITF(v itf.Value) (Resp, error) {
	tag, val, ok := itf.AsVariant(v)
	if !ok {
		return Resp{}, fmt.Errorf("want Result variant, got %s", itf.Describe(v))
	}
	// Variants without an argument must carry exactly the unit value: a
	// payload would be model drift, not something to drop silently.
	switch tag {
	case "Init", "Ok", "Replayed":
		if !itf.IsUnit(val) {
			return Resp{}, fmt.Errorf("Result %s carries payload %s (want unit)", tag, itf.Describe(val))
		}
	}
	switch tag {
	case "Init":
		return Resp{Outcome: OutcomeInit}, nil
	case "Ok":
		return OK(), nil
	case "Replayed":
		return Replayed(), nil
	case "Rejected":
		r, rv, ok := itf.AsVariant(val)
		if !ok || !itf.IsUnit(rv) || !validReason(r) {
			return Resp{}, fmt.Errorf("bad rejection reason %s", itf.Describe(val))
		}
		return Rejected(r), nil
	}
	return Resp{}, fmt.Errorf("unknown Result tag %q", tag)
}

func validReason(r string) bool {
	for _, x := range ledger.Reasons {
		if string(x) == r {
			return true
		}
	}
	return false
}

// MarshalLine encodes v as compact single-line JSON.
func MarshalLine(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return fmt.Sprintf("<marshal error: %v>", err)
	}
	var buf bytes.Buffer
	if json.Compact(&buf, b) != nil {
		return string(b)
	}
	return buf.String()
}

// Diff describes the differences between two states field by field ("" if equal).
func Diff(want, got State, wantName, gotName string) string {
	var b bytes.Buffer
	if want.Now != got.Now {
		fmt.Fprintf(&b, "  now: %s %d, %s %d\n", wantName, want.Now, gotName, got.Now)
	}
	if want.FeePool != got.FeePool {
		fmt.Fprintf(&b, "  feePool: %s %d, %s %d\n", wantName, want.FeePool, gotName, got.FeePool)
	}
	wb, gb := map[string]int64{}, map[string]int64{}
	for _, r := range want.Balances {
		wb[r.Account] = r.Balance
	}
	for _, r := range got.Balances {
		gb[r.Account] = r.Balance
	}
	for _, a := range unionKeys(wb, gb) {
		w, wok := wb[a]
		g, gok := gb[a]
		if wok != gok || w != g {
			fmt.Fprintf(&b, "  balances[%s]: %s %s, %s %s\n", a, wantName, optInt(w, wok), gotName, optInt(g, gok))
		}
	}
	wh, gh := map[string]HoldRow{}, map[string]HoldRow{}
	for _, h := range want.Holds {
		wh[h.Key] = h
	}
	for _, h := range got.Holds {
		gh[h.Key] = h
	}
	for _, k := range unionKeys(wh, gh) {
		w, wok := wh[k]
		g, gok := gh[k]
		if wok != gok || w != g {
			fmt.Fprintf(&b, "  holds[%s]: %s %s, %s %s\n", k, wantName, optHold(w, wok), gotName, optHold(g, gok))
		}
	}
	return b.String()
}

func unionKeys[V any](a, b map[string]V) []string {
	seen := map[string]bool{}
	var ks []string
	for k := range a {
		seen[k] = true
		ks = append(ks, k)
	}
	for k := range b {
		if !seen[k] {
			ks = append(ks, k)
		}
	}
	sort.Strings(ks)
	return ks
}

func optInt(v int64, ok bool) string {
	if !ok {
		return "<absent>"
	}
	return fmt.Sprint(v)
}

func optHold(h HoldRow, ok bool) string {
	if !ok {
		return "<absent>"
	}
	return MarshalLine(h)
}
