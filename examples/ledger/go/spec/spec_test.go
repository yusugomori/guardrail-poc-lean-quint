package spec

import (
	"encoding/json"
	"strings"
	"testing"

	"example.com/guardrail/itf"
	"example.com/guardrail/oracle"
	"example.com/ledger/ledger"
)

// The §5.1.1 example, verbatim apart from "post".
const exampleCase = `{"id":"pbt:seed=42:n=17",
 "pre":{"now":0,"feePool":0,
        "balances":[{"account":"alice","balance":100},{"account":"bob","balance":50}],
        "holds":[{"key":"k1","src":"alice","dst":"bob","amount":10,"fee":1,"expiresAt":3,"status":"Held"}]},
 "op":{"type":"Reserve","key":"k2","src":"alice","dst":"bob","amount":40},
 "resp":{"outcome":"ok","reason":null},
 "post":{"now":0,"feePool":0,"balances":[],"holds":[]}}`

func TestJSONTagsMatchContract(t *testing.T) {
	var c Case
	dec := json.NewDecoder(strings.NewReader(exampleCase))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		t.Fatal(err)
	}
	if c.Op.Amount == nil || *c.Op.Amount != 40 || c.Op.Key != "k2" || c.Pre.Holds[0].ExpiresAt != 3 {
		t.Errorf("decoded = %+v", c)
	}
	out, _ := json.Marshal(c)
	same, err := oracle.SameJSON(out, []byte(exampleCase))
	if err != nil || !same {
		t.Errorf("round trip differs:\n%s", out)
	}
}

func TestOpEncoding(t *testing.T) {
	for _, c := range []struct {
		op   Op
		want string
	}{
		{Reserve("k", "a", "b", -1), `{"type":"Reserve","key":"k","src":"a","dst":"b","amount":-1}`},
		{Reserve("k", "a", "b", 0), `{"type":"Reserve","key":"k","src":"a","dst":"b","amount":0}`},
		{KeyOp(OpCommit, "k1"), `{"type":"Commit","key":"k1"}`},
		{KeyOp(OpExpire, "k1"), `{"type":"Expire","key":"k1"}`},
		{Tick(), `{"type":"Tick"}`},
	} {
		if got := MarshalLine(c.op); got != c.want {
			t.Errorf("got %s, want %s", got, c.want)
		}
	}
	if got := MarshalLine(OK()); got != `{"outcome":"ok","reason":null}` {
		t.Errorf("ok resp = %s", got)
	}
	if got := MarshalLine(Rejected("UnknownKey")); got != `{"outcome":"rejected","reason":"UnknownKey"}` {
		t.Errorf("rejected resp = %s", got)
	}
	if got := MarshalLine(State{}.Canonical()); got != `{"now":0,"feePool":0,"balances":[],"holds":[]}` {
		t.Errorf("empty state = %s", got)
	}
}

func TestSnapshotRoundTrip(t *testing.T) {
	snap := ledger.Snapshot{Now: 5, FeePool: 3,
		Balances: map[string]int64{"bob": 1, "alice": 2, "Zed": 0},
		Holds: map[string]ledger.Hold{
			"k2": {Key: "k2", Src: "alice", Dst: "bob", Amount: 4, Fee: 1, ExpiresAt: 8, Status: ledger.Held},
			"K1": {Key: "K1", Src: "bob", Dst: "alice", Amount: 134, Fee: 5, ExpiresAt: 2, Status: ledger.Expired},
		}}
	st := FromSnapshot(snap)
	// byte order: uppercase before lowercase
	if st.Balances[0].Account != "Zed" || st.Balances[1].Account != "alice" || st.Holds[0].Key != "K1" {
		t.Errorf("not canonical: %+v", st)
	}
	back, err := ToSnapshot(st)
	if err != nil {
		t.Fatal(err)
	}
	if FromSnapshot(back).Holds[1] != st.Holds[1] || back.Holds["K1"].Status != ledger.Expired || back.Now != 5 {
		t.Errorf("round trip: %+v", back)
	}
	dup := st
	dup.Balances = append(dup.Balances, BalanceRow{Account: "bob"})
	if _, err := ToSnapshot(dup); err == nil {
		t.Error("duplicate account: want error")
	}
}

func TestFromResult(t *testing.T) {
	if r := FromResult(ledger.Result{Outcome: ledger.OutcomeRejected, Reason: ledger.SameAccount}); r.String() != "rejected(SameAccount)" {
		t.Errorf("got %s", r)
	}
	if r := FromResult(ledger.Result{Outcome: ledger.OutcomeReplayed}); r.Reason != nil || r.Outcome != "replayed" {
		t.Errorf("got %+v", r)
	}
}

func TestFromITFSpikeTrace(t *testing.T) {
	tr, err := itf.ParseFile("testdata/ledger_spike.itf.json")
	if err != nil {
		t.Fatal(err)
	}
	st, resp, err := FromITF(tr.States[0])
	if err != nil {
		t.Fatal(err)
	}
	want := `{"now":0,"feePool":0,"balances":[{"account":"alice","balance":100},{"account":"bob","balance":50},{"account":"carol","balance":0}],"holds":[]}`
	if got := MarshalLine(st); got != want {
		t.Errorf("state0 = %s", got)
	}
	if resp.Outcome != OutcomeInit {
		t.Errorf("resp0 = %+v", resp)
	}
	sawHold, sawRejected := false, false
	for _, s := range tr.States[1:] {
		st, resp, err := FromITF(s)
		if err != nil {
			t.Fatal(err)
		}
		if len(st.Holds) > 0 {
			sawHold = true
			h := st.Holds[0]
			if h.Status == "" || h.Fee < 1 || h.Src == "" {
				t.Errorf("hold = %+v", h)
			}
		}
		if resp.Reason != nil {
			sawRejected = true
		}
		if resp.Outcome != "ok" && resp.Outcome != "replayed" && resp.Outcome != "rejected" {
			t.Errorf("resp = %+v", resp)
		}
	}
	if !sawHold || !sawRejected {
		t.Error("fixture should exercise holds and rejections")
	}
}

func TestFromITFErrors(t *testing.T) {
	good := `"now":{"#bigint":"0"},"feePool":{"#bigint":"0"},"balances":{"#map":[["a",{"#bigint":"1"}]]}`
	for name, st := range map[string]string{
		"missing now":           `"feePool":{"#bigint":"0"},"balances":{"#map":[]},"holds":{"#map":[]},"lastResult":{"tag":"Ok","value":{"#tup":[]}}`,
		"bad status":            good + `,"holds":{"#map":[["k",{"src":"a","dst":"b","amount":{"#bigint":"1"},"fee":{"#bigint":"1"},"expiresAt":{"#bigint":"3"},"status":{"tag":"Gone","value":{"#tup":[]}}}]]},"lastResult":{"tag":"Ok","value":{"#tup":[]}}`,
		"missing fee":           good + `,"holds":{"#map":[["k",{"src":"a","dst":"b","amount":{"#bigint":"1"},"expiresAt":{"#bigint":"3"},"status":{"tag":"Held","value":{"#tup":[]}}}]]},"lastResult":{"tag":"Ok","value":{"#tup":[]}}`,
		"bad reason":            good + `,"holds":{"#map":[]},"lastResult":{"tag":"Rejected","value":{"tag":"Nope","value":{"#tup":[]}}}`,
		"bad result":            good + `,"holds":{"#map":[]},"lastResult":{"tag":"Maybe","value":{"#tup":[]}}`,
		"string result":         good + `,"holds":{"#map":[]},"lastResult":"ok"`,
		"Ok with payload":       good + `,"holds":{"#map":[]},"lastResult":{"tag":"Ok","value":{"#bigint":"1"}}`,
		"Replayed with payload": good + `,"holds":{"#map":[]},"lastResult":{"tag":"Replayed","value":{"#tup":[{"#bigint":"1"}]}}`,
		"Init with payload":     good + `,"holds":{"#map":[]},"lastResult":{"tag":"Init","value":"x"}`,
		"Ok with record":        good + `,"holds":{"#map":[]},"lastResult":{"tag":"Ok","value":{"tag":"Held","value":{"#tup":[]}}}`,
		"unknown var":           good + `,"holds":{"#map":[]},"lastResult":{"tag":"Ok","value":{"#tup":[]}},"pending":{"#bigint":"7"}`,
		"near-ghost var":        good + `,"holds":{"#map":[]},"lastResult":{"tag":"Ok","value":{"#tup":[]}},"Ghost":{"#bigint":"7"}`,
		"extra hold field":      good + `,"holds":{"#map":[["k",{"src":"a","dst":"b","amount":{"#bigint":"1"},"fee":{"#bigint":"1"},"expiresAt":{"#bigint":"3"},"status":{"tag":"Held","value":{"#tup":[]}},"memo":"x"}]]},"lastResult":{"tag":"Ok","value":{"#tup":[]}}`,
	} {
		tr, err := itf.Parse([]byte(`{"states":[{` + st + `}]}`))
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if _, _, err := FromITF(tr.States[0]); err == nil {
			t.Errorf("%s: want error", name)
		}
	}
	tr, _ := itf.Parse([]byte(`{"states":[{` + good + `,"holds":{"#map":[]},"lastResult":{"tag":"Rejected","value":{"tag":"NotYetExpired","value":{"#tup":[]}}},"ghostDebits":{"#map":[]},"ghostX":{"#bigint":"1"},"mbt::actionTaken":"init","mbt::other":{"#tup":[]}}]}`))
	if _, r, err := FromITF(tr.States[0]); err != nil || r.String() != "rejected(NotYetExpired)" {
		t.Errorf("got %v %v", r, err)
	}
}

func TestDiff(t *testing.T) {
	a := State{Now: 1, Balances: []BalanceRow{{"a", 1}, {"b", 2}}, Holds: []HoldRow{{Key: "k", Amount: 1}}}
	b := State{Now: 2, Balances: []BalanceRow{{"a", 1}, {"c", 2}}, Holds: []HoldRow{{Key: "k", Amount: 2}}}
	d := Diff(a, b, "model", "impl")
	for _, s := range []string{"now: model 1, impl 2", "balances[b]: model 2, impl <absent>", "balances[c]", "holds[k]"} {
		if !strings.Contains(d, s) {
			t.Errorf("diff lacks %q:\n%s", s, d)
		}
	}
	if Diff(a, a, "x", "y") != "" {
		t.Error("equal states should not differ")
	}
}
