package httpapi

import (
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"example.com/ledger/ledger"
)

func do(t *testing.T, h http.Handler, method, path, body string) (int, Body, map[string]json.RawMessage) {
	t.Helper()
	code, b, raw, err := doErr(h, method, path, body)
	if err != nil {
		t.Fatalf("%s %s: %v", method, path, err)
	}
	return code, b, raw
}

// doNoT is do without a *testing.T; an undecodable body yields code -1.
func doNoT(h http.Handler, method, path, body string) (int, Body, map[string]json.RawMessage) {
	code, b, raw, err := doErr(h, method, path, body)
	if err != nil {
		return -1, b, raw
	}
	return code, b, raw
}

func doErr(h http.Handler, method, path, body string) (int, Body, map[string]json.RawMessage, error) {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var b Body
	var raw map[string]json.RawMessage
	if strings.HasPrefix(rec.Header().Get("Content-Type"), "application/json") {
		if err := json.Unmarshal(rec.Body.Bytes(), &b); err != nil {
			return rec.Code, b, raw, fmt.Errorf("body %q: %v", rec.Body.String(), err)
		}
		json.Unmarshal(rec.Body.Bytes(), &raw)
	}
	return rec.Code, b, raw, nil
}

func reason(b Body) string {
	if b.Reason == nil {
		return ""
	}
	return *b.Reason
}

// TestStatusMapping covers every row of DESIGN §5.3.4, and checks that
// every returned hold is exactly the hold now stored under the key.
func TestStatusMapping(t *testing.T) {
	clk := &ledger.ManualClock{}
	svc := ledger.New(map[string]int64{"alice": 100, "bob": 50}, clk)
	h := New(svc)
	long := strings.Repeat("K", 64)
	steps := []struct {
		name, method, path, body string
		code                     int
		outcome, reason          string
		hold                     string // key of the hold the body must carry ("" = none)
		status                   string // its expected status
	}{
		{"reserve ok", "POST", "/v1/transfers", `{"key":"k1","src":"alice","dst":"bob","amount":10}`, 201, "ok", "", "k1", "Held"},
		{"reserve replayed", "POST", "/v1/transfers", `{"key":"k1","src":"alice","dst":"bob","amount":10}`, 200, "replayed", "", "k1", "Held"},
		{"key conflict", "POST", "/v1/transfers", `{"key":"k1","src":"alice","dst":"bob","amount":11}`, 409, "rejected", "KeyConflict", "", ""},
		{"invalid amount", "POST", "/v1/transfers", `{"key":"k2","src":"alice","dst":"bob","amount":0}`, 422, "rejected", "InvalidAmount", "", ""},
		{"unknown account", "POST", "/v1/transfers", `{"key":"k2","src":"alice","dst":"zed","amount":1}`, 404, "rejected", "UnknownAccount", "", ""},
		{"same account", "POST", "/v1/transfers", `{"key":"k2","src":"alice","dst":"alice","amount":1}`, 422, "rejected", "SameAccount", "", ""},
		{"insufficient", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":50}`, 422, "rejected", "InsufficientFunds", "", ""},
		{"bad json", "POST", "/v1/transfers", `{"key":`, 400, "rejected", "", "", ""},
		{"unknown field", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":1,"x":1}`, 400, "rejected", "", "", ""},
		{"fractional amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":1.5}`, 400, "rejected", "", "", ""},
		{"exponent amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":1e1}`, 400, "rejected", "", "", ""},
		{"integral fraction", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":1.0}`, 400, "rejected", "", "", ""},
		{"string amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":"1"}`, 400, "rejected", "", "", ""},
		{"null amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":null}`, 400, "rejected", "", "", ""},
		{"missing amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice"}`, 400, "rejected", "", "", ""},
		{"huge amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":99999999999999999999}`, 422, "rejected", "InvalidAmount", "", ""},
		{"huge negative amount", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":-99999999999999999999}`, 422, "rejected", "InvalidAmount", "", ""},
		{"minus zero", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":-0}`, 422, "rejected", "InvalidAmount", "", ""},
		{"huge amount on existing key", "POST", "/v1/transfers", `{"key":"k1","src":"alice","dst":"bob","amount":9223372036854775808}`, 409, "rejected", "KeyConflict", "", ""},
		{"empty key", "POST", "/v1/transfers", `{"key":"","src":"alice","dst":"bob","amount":1}`, 400, "rejected", "", "", ""},
		{"bad key chars", "POST", "/v1/transfers", `{"key":"k 2","src":"alice","dst":"bob","amount":1}`, 400, "rejected", "", "", ""},
		{"key too long", "POST", "/v1/transfers", `{"key":"` + long + `x","src":"alice","dst":"bob","amount":1}`, 400, "rejected", "", "", ""},
		{"bad src format", "POST", "/v1/transfers", `{"key":"k2","src":"Alice","dst":"bob","amount":1}`, 400, "rejected", "", "", ""},
		{"empty dst", "POST", "/v1/transfers", `{"key":"k2","src":"alice","dst":"","amount":1}`, 400, "rejected", "", "", ""},
		{"trailing garbage", "POST", "/v1/transfers", `{"key":"k2","src":"bob","dst":"alice","amount":1} {}`, 400, "rejected", "", "", ""},
		{"max-length key", "POST", "/v1/transfers", `{"key":"` + long + `","src":"bob","dst":"alice","amount":1}`, 201, "ok", "", long, "Held"},
		{"get hold", "GET", "/v1/transfers/k1", "", 200, "ok", "", "k1", "Held"},
		{"get unknown hold", "GET", "/v1/transfers/nope", "", 404, "rejected", "UnknownKey", "", ""},
		{"get bad key", "GET", "/v1/transfers/k%2A", "", 400, "rejected", "", "", ""},
		{"commit unknown", "POST", "/v1/transfers/nope/commit", "", 404, "rejected", "UnknownKey", "", ""},
		{"commit blank key", "POST", "/v1/transfers/%20/commit", "", 400, "rejected", "", "", ""},
		{"commit empty segment", "POST", "/v1/transfers//commit", "", 400, "rejected", "", "", ""},
		{"commit dot segment", "POST", "/v1/transfers/./k1/commit", "", 400, "rejected", "", "", ""},
		{"commit slash key", "POST", "/v1/transfers/%2F/commit", "", 400, "rejected", "", "", ""},
		{"commit ok", "POST", "/v1/transfers/k1/commit", "", 200, "ok", "", "k1", "Committed"},
		{"commit replayed", "POST", "/v1/transfers/k1/commit", "", 200, "replayed", "", "k1", "Committed"},
		{"cancel after commit", "POST", "/v1/transfers/k1/cancel", "", 409, "rejected", "HoldNotActive", "", ""},
		{"reserve k3", "POST", "/v1/transfers", `{"key":"k3","src":"bob","dst":"alice","amount":5}`, 201, "ok", "", "k3", "Held"},
		{"cancel ok", "POST", "/v1/transfers/k3/cancel", "", 200, "ok", "", "k3", "Cancelled"},
		{"cancel replayed", "POST", "/v1/transfers/k3/cancel", "", 200, "replayed", "", "k3", "Cancelled"},
		{"reserve replay after cancel", "POST", "/v1/transfers", `{"key":"k3","src":"bob","dst":"alice","amount":5}`, 200, "replayed", "", "k3", "Cancelled"},
		{"commit after cancel", "POST", "/v1/transfers/k3/commit", "", 409, "rejected", "HoldNotActive", "", ""},
		{"cancel unknown", "POST", "/v1/transfers/zz/cancel", "", 404, "rejected", "UnknownKey", "", ""},
		{"account", "GET", "/v1/accounts/bob", "", 200, "ok", "", "", ""},
		{"unknown account get", "GET", "/v1/accounts/zed", "", 404, "rejected", "UnknownAccount", "", ""},
		{"bad account id", "GET", "/v1/accounts/Bob", "", 400, "rejected", "", "", ""},
		{"trailing slash", "GET", "/v1/accounts/bob/", "", 400, "rejected", "", "", ""},
	}
	for _, s := range steps {
		code, b, raw := do(t, h, s.method, s.path, s.body)
		if code != s.code || b.Outcome != s.outcome || reason(b) != s.reason || (b.Hold != nil) != (s.hold != "") {
			t.Errorf("%s: got %d %s/%s hold=%v, want %d %s/%s hold=%v", s.name, code, b.Outcome, reason(b), b.Hold != nil, s.code, s.outcome, s.reason, s.hold != "")
		}
		for _, k := range []string{"outcome", "reason", "hold"} {
			if _, ok := raw[k]; !ok {
				t.Errorf("%s: body lacks %q", s.name, k)
			}
		}
		if s.hold != "" && b.Hold != nil {
			stored, ok := svc.Get(s.hold)
			if !ok || *b.Hold != *holdJSON(stored) || b.Hold.Key != s.hold || b.Hold.Status != s.status {
				t.Errorf("%s: body hold %+v, stored %+v (found %v), want key %s status %s", s.name, *b.Hold, stored, ok, s.hold, s.status)
			}
		}
	}
	_, b, _ := do(t, h, "GET", "/v1/accounts/bob", "")
	if b.Account == nil || b.Account.Balance != 58 || b.Account.ID != "bob" {
		t.Errorf("account = %+v", b.Account)
	}
	_, b, _ = do(t, h, "GET", "/v1/transfers/k1", "")
	if *b.Hold != (HoldJSON{Key: "k1", Src: "alice", Dst: "bob", Amount: 10, Fee: 1, ExpiresAt: 3, Status: "Committed"}) {
		t.Errorf("hold = %+v", b.Hold)
	}
	// Expire is not exposed over HTTP.
	if code, _, _ := do(t, h, "POST", "/v1/transfers/k1/expire", ""); code != 404 && code != 405 {
		t.Errorf("expire endpoint should not exist, got %d", code)
	}
}

func TestParseAmount(t *testing.T) {
	for lit, want := range map[string]int64{"0": 0, "1": 1, "-1": -1, "1000000": 1000000, "-0": 0,
		"9223372036854775807": math.MaxInt64, "9223372036854775808": math.MaxInt64, "1" + strings.Repeat("0", 40): math.MaxInt64,
		"-9223372036854775808": math.MinInt64, "-9223372036854775809": math.MinInt64} {
		if got, ok := ParseAmount(json.RawMessage(lit)); !ok || got != want {
			t.Errorf("ParseAmount(%s) = %d, %v; want %d", lit, got, ok, want)
		}
	}
	for _, lit := range []string{"", "1.0", "1e1", "1E1", "01", "+1", `"1"`, "null", "true", " 1", "-", "0x1"} {
		if _, ok := ParseAmount(json.RawMessage(lit)); ok {
			t.Errorf("ParseAmount(%q) should fail", lit)
		}
	}
}

func TestFormats(t *testing.T) {
	for k, want := range map[string]bool{"k1": true, "K_-9": true, strings.Repeat("a", 64): true, strings.Repeat("a", 65): false,
		"": false, "k 1": false, "k/1": false, "é": false} {
		if ValidKey(k) != want {
			t.Errorf("ValidKey(%q) != %v", k, want)
		}
	}
	for a, want := range map[string]bool{"alice": true, "a_1-b": true, strings.Repeat("a", 32): true, strings.Repeat("a", 33): false,
		"": false, "Alice": false, "a b": false} {
		if ValidAccountID(a) != want {
			t.Errorf("ValidAccountID(%q) != %v", a, want)
		}
	}
}

// HoldNotActive/NotYetExpired → 409 and the remaining reasons through StatusFor.
func TestStatusForAllReasons(t *testing.T) {
	want := map[ledger.Reason]int{
		ledger.UnknownAccount: 404, ledger.UnknownKey: 404,
		ledger.InvalidAmount: 422, ledger.SameAccount: 422, ledger.InsufficientFunds: 422,
		ledger.KeyConflict: 409, ledger.HoldNotActive: 409, ledger.NotYetExpired: 409,
	}
	for _, r := range ledger.Reasons {
		if got := StatusFor(ledger.Result{Outcome: ledger.OutcomeRejected, Reason: r}, true); got != want[r] {
			t.Errorf("%s -> %d, want %d", r, got, want[r])
		}
	}
	if len(want) != len(ledger.Reasons) {
		t.Error("reason list changed")
	}
	if StatusFor(ledger.Result{Outcome: ledger.OutcomeOK}, true) != 201 || StatusFor(ledger.Result{Outcome: ledger.OutcomeOK}, false) != 200 ||
		StatusFor(ledger.Result{Outcome: ledger.OutcomeReplayed}, true) != 200 {
		t.Error("ok/replayed mapping")
	}
}
