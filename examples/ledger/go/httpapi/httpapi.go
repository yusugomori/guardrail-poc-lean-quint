// Package httpapi is a thin HTTP layer over ledger.Service (DESIGN §5.3.4).
// It is not checked by the oracle; TestStatusMapping covers the mapping.
//
//	POST /v1/transfers               {key,src,dst,amount} -> 201 ok / 200 replayed
//	POST /v1/transfers/{key}/commit                       -> 200 ok|replayed
//	POST /v1/transfers/{key}/cancel                       -> 200 ok|replayed
//	GET  /v1/transfers/{key}                              -> 200 / 404 UnknownKey
//	GET  /v1/accounts/{id}                                -> 200 / 404 UnknownAccount
//
// Rejections: UnknownAccount/UnknownKey -> 404; InvalidAmount/SameAccount/
// InsufficientFunds -> 422; KeyConflict/HoldNotActive/NotYetExpired -> 409;
// malformed requests -> 400 (reason null). An internal failure (a panic in
// the ledger, e.g. a Clock that breaks its contract and leaves
// [0, ledger.MaxTime]) is answered with 500 and the fixed body
// InternalErrorBody; it is an HTTP-level failure, not a ledger outcome. Bodies are always
// {"outcome","reason","hold"} (GET /v1/accounts adds "account").
// Expire is not exposed; cmd/ledgerd runs a sweeper instead.
//
// Malformed (400) means: invalid JSON, a body longer than MaxBodyBytes, a
// field name other than exactly "key", "src", "dst", "amount" (case
// matters), a duplicated field, trailing data, a missing field, a non-string
// key/src/dst; a key not matching [A-Za-z0-9_-]{1,64} or an account id
// (src, dst, {id}) not matching [a-z0-9_-]{1,32} (DESIGN §4.3); an amount
// that is not a JSON integer literal -?(0|[1-9][0-9]*) — so 1.5, 1.0 and 1e1
// are all 400 (an exponent is never accepted, even when the value is
// integral); and a request path that is not clean (e.g.
// /v1/transfers//commit, which net/http would otherwise redirect).
// An integer amount outside int64 is not malformed: like any amount outside
// [1, MAX_AMOUNT] it is InvalidAmount (422) — or KeyConflict (409) if the
// key exists, per the §4.4 order — and is passed to the ledger clamped to
// the int64 range, which does not change the outcome.
package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"net/http"
	"path"
	"regexp"

	"example.com/ledger/ledger"
)

var (
	keyRE     = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
	accountRE = regexp.MustCompile(`^[a-z0-9_-]{1,32}$`)
	intRE     = regexp.MustCompile(`^-?(0|[1-9][0-9]*)$`)
)

// ValidKey reports whether k is a well-formed idempotency key (DESIGN §4.3).
func ValidKey(k string) bool { return keyRE.MatchString(k) }

// ValidAccountID reports whether a is a well-formed account id (DESIGN §4.3).
func ValidAccountID(a string) bool { return accountRE.MatchString(a) }

// ParseAmount parses a JSON integer literal. ok is false for anything else
// (fractions, exponents, strings, null). Values outside int64 are clamped to
// math.MinInt64/MaxInt64: they are outside [1, MAX_AMOUNT] either way and
// can never equal an existing hold's amount.
func ParseAmount(raw json.RawMessage) (amount int64, ok bool) {
	lit := string(raw)
	if !intRE.MatchString(lit) {
		return 0, false
	}
	n, ok := new(big.Int).SetString(lit, 10)
	if !ok {
		return 0, false
	}
	switch {
	case n.IsInt64():
		return n.Int64(), true
	case n.Sign() > 0:
		return math.MaxInt64, true
	default:
		return math.MinInt64, true
	}
}

// HoldJSON is the wire form of a hold.
type HoldJSON struct {
	Key       string `json:"key"`
	Src       string `json:"src"`
	Dst       string `json:"dst"`
	Amount    int64  `json:"amount"`
	Fee       int64  `json:"fee"`
	ExpiresAt int64  `json:"expiresAt"`
	Status    string `json:"status"`
}

// AccountJSON is the wire form of an account balance.
type AccountJSON struct {
	ID      string `json:"id"`
	Balance int64  `json:"balance"`
}

// Body is every response body.
type Body struct {
	Outcome string       `json:"outcome"`
	Reason  *string      `json:"reason"`
	Hold    *HoldJSON    `json:"hold"`
	Account *AccountJSON `json:"account,omitempty"`
}

// TransferRequest is the POST /v1/transfers body. Amount is kept raw and
// parsed with ParseAmount.
type TransferRequest struct {
	Key    string          `json:"key"`
	Src    string          `json:"src"`
	Dst    string          `json:"dst"`
	Amount json.RawMessage `json:"amount"`
}

// InternalErrorBody is the fixed body of a 500 response. Its "outcome" is
// an HTTP-level marker, not a ledger.Outcome.
const InternalErrorBody = `{"outcome":"error","reason":null,"hold":null}` + "\n"

// MaxBodyBytes is the largest accepted request body (64 KiB). A longer body
// is rejected as malformed (400) before anything is decoded, so trailing
// data can never hide beyond the limit.
const MaxBodyBytes = 1 << 16

// DecodeTransferRequest strictly decodes a POST /v1/transfers body: exactly
// one JSON object with exactly the fields key, src, dst (strings) and amount
// (a number literal, kept raw), each once, names matched exactly (no case
// folding), and nothing but whitespace after it. encoding/json's
// DisallowUnknownFields is not enough: it folds case ("AMOUNT") and lets a
// duplicated key silently override the earlier value.
func DecodeTransferRequest(body []byte) (TransferRequest, error) {
	var req TransferRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.UseNumber() // json.Number is the literal exactly as written
	if tok, err := dec.Token(); err != nil || tok != json.Delim('{') {
		return req, errors.New("body is not a JSON object")
	}
	seen := map[string]bool{}
	for dec.More() {
		tok, err := dec.Token()
		if err != nil {
			return req, err
		}
		name, _ := tok.(string)
		switch name {
		case "key", "src", "dst", "amount":
		default:
			return req, fmt.Errorf("unknown field %q", tok)
		}
		if seen[name] {
			return req, fmt.Errorf("duplicate field %q", name)
		}
		seen[name] = true
		val, err := dec.Token()
		if err != nil {
			return req, err
		}
		if name == "amount" {
			num, ok := val.(json.Number)
			if !ok {
				return req, errors.New("amount is not a number")
			}
			req.Amount = json.RawMessage(num)
			continue
		}
		str, ok := val.(string)
		if !ok {
			return req, fmt.Errorf("%s is not a string", name)
		}
		switch name {
		case "key":
			req.Key = str
		case "src":
			req.Src = str
		case "dst":
			req.Dst = str
		}
	}
	if tok, err := dec.Token(); err != nil || tok != json.Delim('}') {
		return req, errors.New("unterminated object")
	}
	if _, err := dec.Token(); err != io.EOF {
		return req, errors.New("trailing data after the object")
	}
	if len(seen) != 4 {
		return req, errors.New("missing field")
	}
	return req, nil
}

// StatusFor maps an operation result to an HTTP status code. created selects
// 201 for a successful creation (POST /v1/transfers).
func StatusFor(r ledger.Result, created bool) int {
	switch r.Outcome {
	case ledger.OutcomeOK:
		if created {
			return http.StatusCreated
		}
		return http.StatusOK
	case ledger.OutcomeReplayed:
		return http.StatusOK
	}
	switch r.Reason {
	case ledger.UnknownAccount, ledger.UnknownKey:
		return http.StatusNotFound
	case ledger.InvalidAmount, ledger.SameAccount, ledger.InsufficientFunds:
		return http.StatusUnprocessableEntity
	case ledger.KeyConflict, ledger.HoldNotActive, ledger.NotYetExpired:
		return http.StatusConflict
	}
	return http.StatusInternalServerError
}

func bodyFor(r ledger.Result) Body {
	b := Body{Outcome: string(r.Outcome)}
	if r.Reason != "" {
		s := string(r.Reason)
		b.Reason = &s
	}
	if r.Hold != nil {
		b.Hold = holdJSON(*r.Hold)
	}
	return b
}

func holdJSON(h ledger.Hold) *HoldJSON {
	return &HoldJSON{Key: h.Key, Src: h.Src, Dst: h.Dst, Amount: h.Amount, Fee: h.Fee, ExpiresAt: h.ExpiresAt, Status: string(h.Status)}
}

// New returns the HTTP handler for svc.
func New(svc *ledger.Service) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/transfers", func(w http.ResponseWriter, r *http.Request) {
		// MaxBytesReader fails the read (instead of truncating it, as
		// io.LimitReader would) once the body exceeds the limit.
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, MaxBodyBytes))
		if err != nil {
			badRequest(w)
			return
		}
		req, err := DecodeTransferRequest(body)
		if err != nil {
			badRequest(w)
			return
		}
		amount, ok := ParseAmount(req.Amount)
		if !ok || !ValidKey(req.Key) || !ValidAccountID(req.Src) || !ValidAccountID(req.Dst) {
			badRequest(w)
			return
		}
		res := svc.Reserve(req.Key, req.Src, req.Dst, amount)
		write(w, StatusFor(res, true), bodyFor(res))
	})
	keyed := func(op func(string) ledger.Result) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			key := r.PathValue("key")
			if !ValidKey(key) {
				badRequest(w)
				return
			}
			res := op(key)
			write(w, StatusFor(res, false), bodyFor(res))
		}
	}
	mux.HandleFunc("POST /v1/transfers/{key}/commit", keyed(svc.Commit))
	mux.HandleFunc("POST /v1/transfers/{key}/cancel", keyed(svc.Cancel))
	mux.HandleFunc("GET /v1/transfers/{key}", keyed(func(key string) ledger.Result {
		h, ok := svc.Get(key)
		if !ok {
			return ledger.Result{Outcome: ledger.OutcomeRejected, Reason: ledger.UnknownKey}
		}
		return ledger.Result{Outcome: ledger.OutcomeOK, Hold: &h}
	}))
	mux.HandleFunc("GET /v1/accounts/{id}", func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		if !ValidAccountID(id) {
			badRequest(w)
			return
		}
		bal, ok := svc.Balance(id)
		if !ok {
			res := ledger.Result{Outcome: ledger.OutcomeRejected, Reason: ledger.UnknownAccount}
			write(w, StatusFor(res, false), bodyFor(res))
			return
		}
		write(w, http.StatusOK, Body{Outcome: string(ledger.OutcomeOK), Account: &AccountJSON{ID: id, Balance: bal}})
	})
	// net/http's mux answers unclean paths (//, /./, /../, trailing /) with
	// a redirect; reject them instead.
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if v := recover(); v != nil {
				if v == http.ErrAbortHandler {
					panic(v)
				}
				// Every handler writes its response last, so nothing has
				// been written yet when the ledger panics.
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, InternalErrorBody)
			}
		}()
		if p := r.URL.EscapedPath(); p == "" || path.Clean(p) != p || path.Clean(r.URL.Path) != r.URL.Path {
			badRequest(w)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

func badRequest(w http.ResponseWriter) {
	write(w, http.StatusBadRequest, Body{Outcome: string(ledger.OutcomeRejected)})
}

func write(w http.ResponseWriter, status int, b Body) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(b) // the client may have gone away; nothing to do
}
