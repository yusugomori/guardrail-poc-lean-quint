package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"example.com/ledger/httpapi"
	"example.com/ledger/ledger"
)

func TestParseAccounts(t *testing.T) {
	m, err := parseAccounts("alice=100, bob=0,")
	if err != nil || m["alice"] != 100 || m["bob"] != 0 || len(m) != 2 {
		t.Errorf("got %v %v", m, err)
	}
	if m, err := parseAccounts("a=1000000000000000"); err != nil || m["a"] != MaxTotalSupply {
		t.Errorf("max supply: %v %v", m, err)
	}
	for _, bad := range []string{"alice", "alice=-1", "=3", "a=1,a=2", "a=x", "Alice=1", "a b=1",
		"a=1000000000000001", "a=600000000000000,b=400000000000001", "a=9223372036854775807,b=1", "a=99999999999999999999"} {
		if _, err := parseAccounts(bad); err == nil {
			t.Errorf("%q: want error", bad)
		}
	}
}

func TestParseFlags(t *testing.T) {
	addr, cfg, err := parseFlags([]string{"-addr", "127.0.0.1:0", "-accounts", "x=5", "-sweep", "250ms"}, io.Discard)
	if err != nil || addr != "127.0.0.1:0" || cfg.Sweep != 250*time.Millisecond || cfg.Accounts["x"] != 5 {
		t.Errorf("got %q %+v %v", addr, cfg, err)
	}
	_, cfg, err = parseFlags(nil, io.Discard)
	if err != nil || cfg.Sweep != time.Second || cfg.Accounts["alice"] != 100 {
		t.Errorf("defaults: %+v %v", cfg, err)
	}
	for _, bad := range [][]string{{"-sweep", "0"}, {"-sweep", "-1s"}, {"-accounts", "a=-1"}, {"-nope"}, {"extra"}} {
		if _, _, err := parseFlags(bad, io.Discard); err == nil {
			t.Errorf("%q: want error", bad)
		}
	}
}

func TestSweeperExpires(t *testing.T) {
	clk := &ledger.ManualClock{}
	svc := ledger.New(map[string]int64{"a": 100, "b": 0}, clk)
	svc.Reserve("k", "a", "b", 10)
	clk.Advance(ledger.HoldTTL)
	ctx, cancel := context.WithCancel(context.Background())
	var mu sync.Mutex
	var logs []string
	done := make(chan struct{})
	go func() {
		sweep(ctx, svc, time.Millisecond, func(f string, a ...any) { mu.Lock(); logs = append(logs, f); mu.Unlock() })
		close(done)
	}()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if h, _ := svc.Get("k"); h.Status == ledger.Expired {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("sweeper did not expire the hold")
		}
		time.Sleep(time.Millisecond)
	}
	cancel()
	<-done
	if b, _ := svc.Balance("a"); b != 100 {
		t.Errorf("a = %d", b)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(logs) != 1 {
		t.Errorf("logs = %v", logs)
	}
}

// server is a running run(). done is closed when run returns (so any number
// of receivers see it); err holds run's result and may be read after done.
type server struct {
	base string
	ln   net.Listener
	done chan struct{}
	err  error
	stop context.CancelFunc
}

// wait waits (at most d) for run to return and reports its error.
func (s *server) wait(t *testing.T, d time.Duration) error {
	t.Helper()
	select {
	case <-s.done:
		return s.err
	case <-time.After(d):
		t.Fatalf("run did not return within %v", d)
		return nil
	}
}

func start(t *testing.T, cfg config) *server {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Listener = ln
	ctx, stop := context.WithCancel(context.Background())
	s := &server{base: "http://" + ln.Addr().String(), ln: ln, done: make(chan struct{}), stop: stop}
	go func() {
		s.err = run(ctx, cfg)
		close(s.done)
	}()
	t.Cleanup(func() {
		stop()
		select {
		case <-s.done:
		case <-time.After(15 * time.Second):
			t.Error("run did not return")
		}
	})
	return s
}

func call(t *testing.T, method, url, body string) (int, httpapi.Body) {
	t.Helper()
	req, _ := http.NewRequest(method, url, strings.NewReader(body))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var b httpapi.Body
	if err := json.NewDecoder(resp.Body).Decode(&b); err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	return resp.StatusCode, b
}

// run wires the server and the sweeper: a hold reserved over HTTP is expired
// by the sweeper once the clock passes its deadline, with no Expire endpoint.
func TestRunStartsSweeper(t *testing.T) {
	clk := &ledger.ManualClock{T: 1_700_000_000}
	s := start(t, config{Accounts: map[string]int64{"alice": 100, "bob": 50}, Sweep: time.Millisecond, Clock: clk})
	code, b := call(t, "POST", s.base+"/v1/transfers", `{"key":"k1","src":"alice","dst":"bob","amount":10}`)
	if code != 201 || b.Hold == nil || b.Hold.ExpiresAt != 1_700_000_000+ledger.HoldTTL {
		t.Fatalf("reserve: %d %+v", code, b.Hold)
	}
	// not yet due: the sweeper must leave it alone
	time.Sleep(50 * time.Millisecond)
	if _, b := call(t, "GET", s.base+"/v1/transfers/k1", ""); b.Hold.Status != "Held" {
		t.Fatalf("expired before the deadline: %+v", b.Hold)
	}
	clk.Advance(ledger.HoldTTL)
	deadline := time.Now().Add(5 * time.Second)
	for {
		_, b := call(t, "GET", s.base+"/v1/transfers/k1", "")
		if b.Hold.Status == "Expired" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("sweeper did not expire k1: %+v", b.Hold)
		}
		time.Sleep(2 * time.Millisecond)
	}
	if _, b := call(t, "GET", s.base+"/v1/accounts/alice", ""); b.Account.Balance != 100 {
		t.Errorf("alice = %+v", b.Account)
	}
	s.stop()
	if err := s.wait(t, 15*time.Second); err != nil {
		t.Errorf("run: %v", err)
	}
}

// gate holds requests with ?slow=1 in the handler until release is called
// (idempotent; tests register it with t.Cleanup right after start, so it
// runs before start's cleanup waits for run, on every exit path).
type gate struct {
	entered chan struct{} // closed when the first slow request arrives
	release func()
	wrap    func(http.Handler) http.Handler
}

func newGate() *gate {
	g := &gate{entered: make(chan struct{})}
	rel := make(chan struct{})
	var enterOnce, releaseOnce sync.Once
	g.release = func() { releaseOnce.Do(func() { close(rel) }) }
	g.wrap = func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Query().Get("slow") != "" {
				enterOnce.Do(func() { close(g.entered) })
				<-rel
			}
			h.ServeHTTP(w, r)
		})
	}
	return g
}

type postResult struct {
	code int
	err  error
}

// postAsync POSTs a transfer in the background; the channel yields the
// status code or the client-side error.
func postAsync(url string) <-chan postResult {
	got := make(chan postResult, 1)
	go func() {
		resp, err := http.Post(url, "application/json", strings.NewReader(`{"key":"k1","src":"alice","dst":"bob","amount":10}`))
		if err != nil {
			got <- postResult{err: err}
			return
		}
		resp.Body.Close()
		got <- postResult{code: resp.StatusCode}
	}()
	return got
}

// awaitEntered waits until the slow request is inside the handler, failing
// (without blocking) if the request fails first, run returns, or 5s pass.
func awaitEntered(t *testing.T, g *gate, got <-chan postResult, s *server) {
	t.Helper()
	select {
	case <-g.entered:
	case r := <-got:
		t.Fatalf("request finished before reaching the handler: %d %v", r.code, r.err)
	case <-s.done:
		t.Fatalf("run returned (%v) before the request arrived", s.err)
	case <-time.After(5 * time.Second):
		t.Fatal("request did not reach the handler")
	}
}

// awaitClosed waits for the in-flight request to end with a client error
// (its connection closed by the server).
func awaitClosed(t *testing.T, got <-chan postResult, what string) {
	t.Helper()
	select {
	case r := <-got:
		if r.err == nil {
			t.Errorf("in-flight request got %d; want its connection closed %s", r.code, what)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("in-flight connection was left open %s", what)
	}
}

// Shutdown waits for in-flight requests before run returns.
func TestRunGracefulShutdown(t *testing.T) {
	g := newGate()
	s := start(t, config{Accounts: map[string]int64{"alice": 100, "bob": 50}, Sweep: time.Hour, Clock: &ledger.ManualClock{}, Wrap: g.wrap})
	t.Cleanup(g.release)
	got := postAsync(s.base + "/v1/transfers?slow=1")
	awaitEntered(t, g, got, s)
	s.stop()
	select {
	case <-s.done:
		t.Fatalf("run returned (%v) while a request was in flight", s.err)
	case r := <-got:
		t.Fatalf("in-flight request ended during shutdown: %d %v", r.code, r.err)
	case <-time.After(100 * time.Millisecond):
	}
	g.release()
	select {
	case r := <-got:
		if r.err != nil || r.code != 201 {
			t.Errorf("in-flight request: %d %v", r.code, r.err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("in-flight request did not complete after release")
	}
	if err := s.wait(t, 10*time.Second); err != nil {
		t.Errorf("run: %v", err)
	}
}

// A request still in flight when ShutdownTimeout runs out is closed
// forcibly: run returns (with an error) instead of leaving it open.
func TestRunShutdownTimeoutClosesConnections(t *testing.T) {
	g := newGate()
	s := start(t, config{Accounts: map[string]int64{"alice": 100, "bob": 50}, Sweep: time.Hour,
		Clock: &ledger.ManualClock{}, Wrap: g.wrap, ShutdownTimeout: 100 * time.Millisecond})
	t.Cleanup(g.release)
	got := postAsync(s.base + "/v1/transfers?slow=1")
	awaitEntered(t, g, got, s)
	s.stop()
	if err := s.wait(t, 5*time.Second); err == nil || !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("run: %v, want a shutdown timeout error", err)
	}
	awaitClosed(t, got, "after the shutdown timeout")
}

// When Serve fails on its own (here: the listener dies), run closes the
// connections still open and returns the serve error.
func TestRunServeFailureClosesConnections(t *testing.T) {
	g := newGate()
	s := start(t, config{Accounts: map[string]int64{"alice": 100, "bob": 50}, Sweep: time.Hour,
		Clock: &ledger.ManualClock{}, Wrap: g.wrap})
	t.Cleanup(g.release)
	got := postAsync(s.base + "/v1/transfers?slow=1")
	awaitEntered(t, g, got, s)
	s.ln.Close()
	if err := s.wait(t, 5*time.Second); err == nil {
		t.Error("run: want the serve error")
	}
	awaitClosed(t, got, "after Serve failed")
}

// A client that sends the headers but trickles (here: never finishes) the
// body is cut off by ReadTimeout, and nothing is reserved.
func TestRunReadTimeout(t *testing.T) {
	s := start(t, config{Accounts: map[string]int64{"alice": 100, "bob": 50}, Sweep: time.Hour,
		Clock: &ledger.ManualClock{}, ReadTimeout: 200 * time.Millisecond})
	conn, err := net.Dial("tcp", strings.TrimPrefix(s.base, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	body := `{"key":"k1","src":"alice","dst":"bob","amount":10}`
	fmt.Fprintf(conn, "POST /v1/transfers HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", len(body)+10, body)
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	start := time.Now()
	resp, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err == nil {
		resp.Body.Close()
		if resp.StatusCode != 400 {
			t.Errorf("status %d, want 400 (or a closed connection)", resp.StatusCode)
		}
	} else if ne, ok := err.(net.Error); ok && ne.Timeout() {
		t.Fatal("server did not time out the body read")
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Errorf("cut off after %v", d)
	}
	if code, b := call(t, "GET", s.base+"/v1/transfers/k1", ""); code != 404 {
		t.Errorf("k1 after a truncated body: %d %+v", code, b)
	}
}

// Accounts beyond the ledger's bound are refused by run itself, not only by
// the flag parser.
func TestRunRejectsOversizedSupply(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	// a short deadline: if validation regressed, run would serve until ctx ends
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	err = run(ctx, config{Listener: ln, Clock: &ledger.ManualClock{}, Sweep: time.Second,
		Accounts: map[string]int64{"a": 2, "b": math.MaxInt64}})
	if err == nil {
		t.Fatal("want error")
	}
	if _, err := net.Dial("tcp", ln.Addr().String()); err == nil {
		t.Error("listener left open")
	}
}

func TestRunRejectsBadConfig(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	if err := run(context.Background(), config{Listener: ln, Clock: &ledger.ManualClock{}, Sweep: 0}); err == nil {
		t.Error("sweep 0: want error, not a panic")
	}
	if err := run(context.Background(), config{Sweep: time.Second}); err == nil {
		t.Error("no listener/clock: want error")
	}
}
