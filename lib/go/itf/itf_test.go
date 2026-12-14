package itf

import (
	"math/big"
	"reflect"
	"strings"
	"testing"
)

func mustParse(t *testing.T, path string) *Trace {
	t.Helper()
	tr, err := ParseFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return tr
}

func TestHandwrittenAllShapes(t *testing.T) {
	tr := mustParse(t, "testdata/handwritten.itf.json")
	if tr.Path != "testdata/handwritten.itf.json" {
		t.Errorf("Path = %q", tr.Path)
	}
	if tr.Status() != "ok" {
		t.Errorf("Status = %q", tr.Status())
	}
	wantVars := []string{"m", "s", "t", "l", "r", "res", "big", "plain", "flag", "inf", VarActionTaken, VarNondetPicks}
	if !reflect.DeepEqual(tr.Vars, wantVars) {
		t.Errorf("Vars = %v, want %v (duplicates removed)", tr.Vars, wantVars)
	}
	if !reflect.DeepEqual(tr.Params, []string{"N"}) || tr.Loop == nil || *tr.Loop != 1 {
		t.Errorf("params/loop = %v/%v", tr.Params, tr.Loop)
	}
	if len(tr.States) != 2 || tr.States[0].Index != 0 || tr.States[1].Index != 1 {
		t.Fatalf("states = %+v", tr.States)
	}
	s0, s1 := tr.States[0], tr.States[1]

	// #map with string keys
	m, err := StrMap(s0.Vars["m"])
	if err != nil {
		t.Fatal(err)
	}
	if a, _ := Int64(m["alice"]); a != 100 {
		t.Errorf("alice = %d", a)
	}
	if b, _ := Int64(m["bob"]); b != -5 {
		t.Errorf("bob = %d (negative #bigint)", b)
	}
	// #map with non-string keys: StrMap fails, AsMap works
	if _, err := StrMap(s1.Vars["m"]); err == nil {
		t.Error("StrMap with tuple key: want error")
	}
	m1, err := AsMap(s1.Vars["m"])
	if err != nil || len(m1) != 1 {
		t.Fatalf("AsMap = %v, %v", m1, err)
	}
	if k, err := AsTuple(m1[0].Key); err != nil || len(k) != 2 || k[0] != "a" {
		t.Errorf("tuple key = %v, %v", k, err)
	}
	if v, err := AsSet(m1[0].Val); err != nil || len(v) != 0 {
		t.Errorf("empty set value = %v, %v", v, err)
	}

	// #set
	set, err := AsSet(s0.Vars["s"])
	if err != nil || len(set) != 2 {
		t.Fatalf("set = %v, %v", set, err)
	}
	if n, _ := Int64(set[1]); n != 2 {
		t.Errorf("set[1] = %d", n)
	}
	// #tup
	tup, err := AsTuple(s0.Vars["t"])
	if err != nil || len(tup) != 3 {
		t.Fatalf("tup = %v, %v", tup, err)
	}
	if s, _ := Str(tup[1]); s != "x" {
		t.Errorf("tup[1] = %q", s)
	}
	if b, _ := Bool(tup[2]); !b {
		t.Error("tup[2] should be true")
	}
	if !IsUnit(s1.Vars["t"]) {
		t.Error("empty tuple should be unit")
	}
	// list
	l, err := AsList(s0.Vars["l"])
	if err != nil || len(l) != 2 {
		t.Fatalf("list = %v, %v", l, err)
	}
	// record with nested variant
	r, err := AsRecord(s0.Vars["r"])
	if err != nil {
		t.Fatal(err)
	}
	if src, _ := Str(r["src"]); src != "alice" {
		t.Errorf("src = %q", src)
	}
	st, err := r.Field("status")
	if err != nil {
		t.Fatal(err)
	}
	if tag, val, ok := AsVariant(st); !ok || tag != "Held" || !IsUnit(val) {
		t.Errorf("status variant = %q %v %v", tag, val, ok)
	}
	if _, err := r.Field("nope"); err == nil || !strings.Contains(err.Error(), "nope") {
		t.Errorf("missing field error = %v", err)
	}
	// nested variant Rejected(InsufficientFunds)
	tag, val, ok := AsVariant(s0.Vars["res"])
	if !ok || tag != "Rejected" {
		t.Fatalf("res = %q %v", tag, ok)
	}
	if inner, iv, ok := AsVariant(val); !ok || inner != "InsufficientFunds" || !IsUnit(iv) {
		t.Errorf("inner = %q", inner)
	}
	// a plain record is not a variant
	if _, _, ok := AsVariant(s0.Vars["r"]); ok {
		t.Error("record with 3 fields should not be a variant")
	}
	// big integers
	bi, err := BigInt(s0.Vars["big"])
	if err != nil {
		t.Fatal(err)
	}
	want, _ := new(big.Int).SetString("123456789012345678901234567890", 10)
	if bi.Cmp(want) != 0 {
		t.Errorf("big = %s", bi)
	}
	if _, err := Int64(s0.Vars["big"]); err == nil {
		t.Error("Int64 of huge bigint: want overflow error")
	}
	// plain JSON numbers are accepted as integers
	if n, err := Int64(s0.Vars["plain"]); err != nil || n != 17 {
		t.Errorf("plain = %d, %v", n, err)
	}
	if n, err := Int64(s1.Vars["plain"]); err != nil || n != -3 {
		t.Errorf("plain = %d, %v", n, err)
	}
	if b, err := Bool(s1.Vars["flag"]); err != nil || !b {
		t.Errorf("flag = %v %v", b, err)
	}
	if u, ok := s0.Vars["inf"].(Unserializable); !ok || u != "Int" {
		t.Errorf("inf = %#v", s0.Vars["inf"])
	}

	// mbt metadata
	if s0.ActionTaken() != "init" || s1.ActionTaken() != "reserve" {
		t.Errorf("actions = %q %q", s0.ActionTaken(), s1.ActionTaken())
	}
	if p := s0.NondetPicks(); len(p) != 0 {
		t.Errorf("init picks = %v, want none (all None)", p)
	}
	p := s1.NondetPicks()
	if len(p) != 2 {
		t.Fatalf("picks = %v", p)
	}
	if k, _ := Str(p["key"]); k != "k1" {
		t.Errorf("key pick = %q", k)
	}
	if a, _ := Int64(p["amount"]); a != -1 {
		t.Errorf("amount pick = %d", a)
	}
}

func TestTypeErrors(t *testing.T) {
	tr := mustParse(t, "testdata/handwritten.itf.json")
	s := tr.States[0]
	if _, err := Int64(s.Vars["l"]); err == nil {
		t.Error("Int64(list): want error")
	}
	if _, err := Str(s.Vars["big"]); err == nil || !strings.Contains(err.Error(), "int") {
		t.Errorf("Str(int) error = %v", err)
	}
	if _, err := AsRecord(s.Vars["s"]); err == nil {
		t.Error("AsRecord(set): want error")
	}
	if _, err := AsMap(s.Vars["r"]); err == nil {
		t.Error("AsMap(record): want error")
	}
	if _, err := AsSet(s.Vars["t"]); err == nil {
		t.Error("AsSet(tuple): want error")
	}
}

func TestParseErrors(t *testing.T) {
	cases := map[string]string{
		"not json":       `{`,
		"no states":      `{"vars":[]}`,
		"bad bigint":     `{"states":[{"x":{"#bigint":"12a"}}]}`,
		"bigint number":  `{"states":[{"x":{"#bigint":12}}]}`,
		"float":          `{"states":[{"x":1.5}]}`,
		"null":           `{"states":[{"x":null}]}`,
		"bad map pair":   `{"states":[{"x":{"#map":[["a"]]}}]}`,
		"unknown hash":   `{"states":[{"x":{"#foo":1,"y":2}}]}`,
		"set not array":  `{"states":[{"x":{"#set":1}}]}`,
		"nested invalid": `{"states":[{"x":{"a":[{"#tup":[null]}]}}]}`,
	}
	for name, in := range cases {
		if _, err := Parse([]byte(in)); err == nil {
			t.Errorf("%s: want error", name)
		}
	}
	if _, err := ParseFile("testdata/does-not-exist.json"); err == nil {
		t.Error("missing file: want error")
	}
}

func TestIndexFallback(t *testing.T) {
	tr, err := Parse([]byte(`{"states":[{"n":{"#bigint":"1"}},{"n":{"#bigint":"2"}}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if tr.States[1].Index != 1 || tr.Status() != "" || tr.States[0].ActionTaken() != "" {
		t.Errorf("unexpected %+v", tr)
	}
	if len(tr.States[0].NondetPicks()) != 0 {
		t.Error("no picks expected")
	}
}

// Real `quint run --mbt` output from the design spike (Appendix A).
func TestSpikeLedgerTrace(t *testing.T) {
	tr := mustParse(t, "testdata/ledger_spike.itf.json")
	if tr.Status() != "ok" {
		t.Errorf("status = %q", tr.Status())
	}
	for _, v := range []string{"balances", "feePool", "holds", "lastResult", "now", VarActionTaken, VarNondetPicks} {
		n := 0
		for _, x := range tr.Vars {
			if x == v {
				n++
			}
		}
		if n != 1 {
			t.Errorf("var %q appears %d times after dedup", v, n)
		}
	}
	allowed := map[string]bool{"init": true, "reserve": true, "retryReserve": true, "commit": true, "cancel": true, "expire": true, "tick": true}
	sawHold := false
	for i, s := range tr.States {
		if s.Index != i {
			t.Errorf("state %d has index %d", i, s.Index)
		}
		a := s.ActionTaken()
		if !allowed[a] {
			t.Errorf("state %d: unexpected action %q", i, a)
		}
		if (i == 0) != (a == "init") {
			t.Errorf("state %d: action %q", i, a)
		}
		picks := s.NondetPicks()
		switch a {
		case "init", "tick":
			if len(picks) != 0 {
				t.Errorf("state %d (%s): picks %v", i, a, picks)
			}
		case "reserve":
			for _, k := range []string{"key", "src", "dst", "amount"} {
				if _, ok := picks[k]; !ok {
					t.Errorf("state %d: reserve without pick %q", i, k)
				}
			}
			if _, err := Int64(picks["amount"]); err != nil {
				t.Error(err)
			}
		case "commit", "cancel", "expire", "retryReserve":
			if len(picks) != 1 {
				t.Errorf("state %d (%s): picks %v", i, a, picks)
			}
			if _, err := Str(picks["key"]); err != nil {
				t.Error(err)
			}
		}
		bal, err := StrMap(s.Vars["balances"])
		if err != nil || len(bal) != 3 {
			t.Fatalf("state %d balances: %v %v", i, bal, err)
		}
		holds, err := StrMap(s.Vars["holds"])
		if err != nil {
			t.Fatal(err)
		}
		for k, hv := range holds {
			sawHold = true
			h, err := AsRecord(hv)
			if err != nil {
				t.Fatalf("hold %s: %v", k, err)
			}
			for _, f := range []string{"src", "dst", "amount", "fee", "expiresAt", "status"} {
				if _, err := h.Field(f); err != nil {
					t.Error(err)
				}
			}
			if tag, _, ok := AsVariant(h["status"]); !ok || tag == "" {
				t.Errorf("hold %s status %v", k, h["status"])
			}
		}
		if tag, _, ok := AsVariant(s.Vars["lastResult"]); !ok || (i == 0 && tag != "Init") {
			t.Errorf("state %d lastResult %q %v", i, tag, ok)
		}
	}
	if !sawHold {
		t.Error("fixture should contain at least one hold")
	}
}

func TestSpikeTypesTrace(t *testing.T) {
	tr := mustParse(t, "testdata/types_spike.itf.json")
	s2 := tr.States[2]
	set, err := AsSet(s2.Vars["s"])
	if err != nil || len(set) != 2 {
		t.Fatalf("set %v %v", set, err)
	}
	tup, err := AsTuple(s2.Vars["t"])
	if err != nil || len(tup) != 2 {
		t.Fatalf("tup %v %v", tup, err)
	}
	if tag, v, ok := AsVariant(s2.Vars["o"]); !ok || tag != "Just" {
		t.Errorf("o = %q %v", tag, v)
	} else if n, _ := Int64(v); n != 3 {
		t.Errorf("o value = %d", n)
	}
	if k, _ := Int64(s2.NondetPicks()["k"]); k != 3 {
		t.Errorf("pick k = %d", k)
	}
}

func TestSpikeWrapperAndViolation(t *testing.T) {
	tr := mustParse(t, "testdata/wrapper_spike.itf.json")
	// a wrapper action shows up under the wrapper's name (DESIGN §5.2.2)
	if got := tr.States[2].ActionTaken(); got != "doDec" {
		t.Errorf("action = %q", got)
	}
	p := tr.States[2].NondetPicks()
	if _, ok := p["k"]; ok || len(p) != 1 {
		t.Errorf("picks = %v (only j is Some)", p)
	}

	v := mustParse(t, "testdata/violation_spike.itf.json")
	if v.Status() != "violation" {
		t.Errorf("status = %q", v.Status())
	}
	if v.States[1].ActionTaken() != "" || len(v.States[1].NondetPicks()) != 0 {
		t.Errorf("unexpected metadata in %+v", v.States[1])
	}
	o := mustParse(t, "testdata/observed_spike.itf.json")
	if o.Status() != "observed" {
		t.Errorf("status = %q", o.Status())
	}
}

func TestDescribe(t *testing.T) {
	for _, v := range []Value{nil, big.NewInt(1), "s", true, List{}, Set{}, Tuple{}, Map{}, Record{"a": "b"},
		Record{"tag": "X", "value": Tuple{}}, Unserializable("Int"), 3.5} {
		if Describe(v) == "" {
			t.Errorf("Describe(%#v) empty", v)
		}
	}
}
