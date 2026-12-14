package httpapi

import (
	"math"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"example.com/ledger/ledger"
)

func newHandler() (*ledger.Service, *ledger.ManualClock, func(method, path, body string) (int, Body)) {
	clk := &ledger.ManualClock{}
	svc := ledger.New(map[string]int64{"alice": 100, "bob": 50}, clk)
	h := New(svc)
	return svc, clk, func(method, path, body string) (int, Body) {
		code, b, _ := doNoT(h, method, path, body)
		return code, b
	}
}

// Field names match exactly, duplicates are rejected, and the integer-literal
// rule still holds. None of these may change the state.
func TestStrictFields(t *testing.T) {
	svc, _, call := newHandler()
	before := svc.Snapshot()
	for _, body := range []string{
		`{"key":"k","src":"alice","dst":"bob","amount":1e1,"AMOUNT":1}`,
		`{"key":"k","src":"alice","dst":"bob","AMOUNT":1}`,
		`{"Key":"k","src":"alice","dst":"bob","amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1,"amount":2}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1,"amount":1}`,
		`{"key":"k","key":"k","src":"alice","dst":"bob","amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","dst":"bob","amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1,"amount":1e1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1e1,"amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1,}`,
		`{"key":"k" "src":"alice","dst":"bob","amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":[1]}`,
		`{"key":"k","src":"alice","dst":"bob","amount":{}}`,
		`{"key":1,"src":"alice","dst":"bob","amount":1}`,
		`{"key":"k","src":null,"dst":"bob","amount":1}`,
		`{"key":"k","src":"alice","dst":"bob","amount":1}x`,
		`{"key":"k","src":"alice","dst":"bob","amount":1}]`,
		`[{"key":"k","src":"alice","dst":"bob","amount":1}]`,
		`"x"`, ``, `{`,
	} {
		if code, b := call("POST", "/v1/transfers", body); code != 400 || b.Outcome != "rejected" || b.Reason != nil {
			t.Errorf("%s: got %d %+v, want 400", body, code, b)
		}
	}
	if after := svc.Snapshot(); !reflect.DeepEqual(before, after) {
		t.Errorf("state changed: %+v -> %+v", before, after)
	}
	// field order is free and whitespace is allowed
	if code, _ := call("POST", "/v1/transfers", " {\n\"amount\" : 1, \"dst\":\"bob\",\"src\":\"alice\",\"key\":\"k\"}\n\t "); code != 201 {
		t.Errorf("reordered fields: %d", code)
	}
}

// The 64 KiB limit is detected, not truncated: just below and at the limit
// are accepted, one byte over is 400 and leaves the state untouched — even
// when the excess byte is trailing garbage after a valid object.
func TestBodyLimit(t *testing.T) {
	obj := `{"key":"k%d","src":"alice","dst":"bob","amount":1}`
	pad := func(key string, n int) string { // body of exactly n bytes
		s := strings.Replace(obj, "%d", key, 1)
		return s + strings.Repeat(" ", n-len(s))
	}
	svc, _, call := newHandler()
	for i, n := range []int{MaxBodyBytes - 1, MaxBodyBytes} {
		if code, _ := call("POST", "/v1/transfers", pad(string(rune('a'+i)), n)); code != 201 {
			t.Errorf("%d bytes: %d, want 201", n, code)
		}
	}
	before := svc.Snapshot()
	for name, body := range map[string]string{
		"limit+1 whitespace":       pad("x", MaxBodyBytes+1),
		"limit+1 trailing garbage": pad("y", MaxBodyBytes) + "x",
		"far over":                 pad("z", 4*MaxBodyBytes),
	} {
		if code, b := call("POST", "/v1/transfers", body); code != 400 || b.Reason != nil {
			t.Errorf("%s: %d %+v, want 400", name, code, b)
		}
	}
	if after := svc.Snapshot(); !reflect.DeepEqual(before, after) {
		t.Errorf("state changed: %+v -> %+v", before, after)
	}
}

// lateClock passes ledger.NewChecked and then leaves [0, MaxTime],
// breaking the Clock contract.
type lateClock struct{ t atomic.Int64 }

func (c *lateClock) Now() int64 { return c.t.Load() }

// A ledger internal failure (a Reserve that would overflow expiresAt) maps
// to 500 with the fixed body, changes nothing, and the server keeps serving.
func TestInternalError(t *testing.T) {
	clk := &lateClock{}
	svc := ledger.New(map[string]int64{"alice": 100, "bob": 50}, clk)
	clk.t.Store(math.MaxInt64 - 2)
	h := New(svc)
	before := svc.Snapshot()
	req := httptest.NewRequest("POST", "/v1/transfers", strings.NewReader(`{"key":"k","src":"alice","dst":"bob","amount":1}`))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 500 || rec.Body.String() != InternalErrorBody || rec.Header().Get("Content-Type") != "application/json" {
		t.Errorf("got %d %q", rec.Code, rec.Body.String())
	}
	if after := svc.Snapshot(); !reflect.DeepEqual(before, after) {
		t.Errorf("state changed")
	}
	if code, b, _ := doNoT(h, "GET", "/v1/accounts/alice", ""); code != 200 || b.Account == nil || b.Account.Balance != 100 {
		t.Errorf("after the failure: %d %+v", code, b)
	}
}
