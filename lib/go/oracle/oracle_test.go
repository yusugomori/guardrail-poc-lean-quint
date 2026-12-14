package oracle

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// The test binary doubles as a fake oracle: when FAKE_ORACLE_MODE is set,
// TestMain runs fakeOracle instead of the tests.
func TestMain(m *testing.M) {
	if mode := os.Getenv("FAKE_ORACLE_MODE"); mode != "" {
		os.Exit(fakeOracle(mode, os.Args[1:]))
	}
	os.Exit(m.Run())
}

func fakeOracle(mode string, args []string) int {
	for _, a := range args {
		if a == "--constants" {
			if mode == "constants-fail" {
				fmt.Fprintln(os.Stderr, "no constants")
				return 3
			}
			fmt.Println(`{"B": 2, "A":1}`)
			return 0
		}
		if strings.HasPrefix(a, "-") {
			fmt.Fprintln(os.Stderr, "usage: fake-oracle")
			return 3
		}
	}
	switch mode {
	case "sleep":
		time.Sleep(10 * time.Second)
		return 0
	case "child", "child-hang":
		// a grandchild inherits stdout and keeps it open (like a wrapper
		// script whose helper outlives it)
		ch := exec.Command(os.Args[0])
		ch.Env = append(os.Environ(), "FAKE_ORACLE_MODE=sleep")
		ch.Stdout = os.Stdout
		if err := ch.Start(); err != nil {
			return 4
		}
		if mode == "child-hang" {
			time.Sleep(10 * time.Second)
		}
	}
	if mode == "usage" {
		fmt.Fprintln(os.Stderr, "usage: fake-oracle [--constants]")
		return 3
	}
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	code, lineNo, count := 0, 0, 0
	for sc.Scan() {
		lineNo++
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		count++
		var c struct {
			ID  json.RawMessage `json:"id"`
			Bad bool            `json:"bad"`
		}
		if err := json.Unmarshal([]byte(line), &c); err != nil {
			fmt.Fprintf(w, `{"id":null,"line":%d,"ok":false,"error":"decode: %s"}`+"\n", lineNo, "bad json")
			code = 2
			continue
		}
		id := "null"
		if c.ID != nil {
			id = string(c.ID)
		}
		switch mode {
		case "stringify-id":
			b, _ := json.Marshal(id)
			id = string(b)
		case "okfail":
			fmt.Fprintf(w, `{"id":%s,"ok":true,"failures":["post.balances"]}`+"\n", id)
			continue
		case "failempty":
			fmt.Fprintf(w, `{"id":%s,"ok":false,"failures":[]}`+"\n", id)
			code = 1
			continue
		case "nook":
			fmt.Fprintf(w, `{"id":%s,"failures":[]}`+"\n", id)
			continue
		case "short":
			if count == 2 {
				continue // drop a line
			}
		case "badid":
			id = `"wrong"`
		case "garbage":
			fmt.Fprintln(w, "this is not json")
			continue
		}
		if c.Bad || mode == "lie0" {
			fmt.Fprintf(w, `{"id":%s,"ok":false,"failures":["post.balances","resp.outcome"]}`+"\n", id)
			if code == 0 {
				code = 1
			}
		} else {
			fmt.Fprintf(w, `{"id":%s,"ok":true,"failures":[]}`+"\n", id)
		}
	}
	if log := os.Getenv("FAKE_ORACLE_LOG"); log != "" {
		f, err := os.OpenFile(log, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
		if err == nil {
			fmt.Fprintf(f, "%d\n", count)
			f.Close()
		}
	}
	switch mode {
	case "lie0":
		return 0
	case "lie1":
		return 1
	}
	return code
}

func fake(t *testing.T, mode string) *Client {
	t.Helper()
	t.Setenv("FAKE_ORACLE_MODE", mode)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return &Client{Path: exe}
}

type tc struct {
	ID  string `json:"id"`
	Bad bool   `json:"bad,omitempty"`
	X   int    `json:"x"`
}

func cases(n int, bad ...int) []any {
	out := make([]any, n)
	isBad := map[int]bool{}
	for _, b := range bad {
		isBad[b] = true
	}
	for i := range out {
		out[i] = tc{ID: fmt.Sprintf("c%d", i), Bad: isBad[i], X: i}
	}
	return out
}

func TestExit0AllOK(t *testing.T) {
	c := fake(t, "spec")
	res, err := c.Check(context.Background(), cases(5))
	if err != nil {
		t.Fatal(err)
	}
	if len(res) != 5 {
		t.Fatalf("got %d results", len(res))
	}
	for i, r := range res {
		if !r.OK || r.ID == nil || *r.ID != fmt.Sprintf("c%d", i) || len(r.Failures) != 0 {
			t.Errorf("result %d = %+v", i, r)
		}
	}
}

func TestExit1Failures(t *testing.T) {
	c := fake(t, "spec")
	res, err := c.Check(context.Background(), cases(4, 2))
	if err != nil {
		t.Fatalf("exit 1 must not be an error: %v", err)
	}
	if res[2].OK || len(res[2].Failures) != 2 || res[2].Failures[0] != "post.balances" {
		t.Errorf("result 2 = %+v", res[2])
	}
	if !res[0].OK || !res[3].OK {
		t.Errorf("others should be ok: %+v", res)
	}
}

func TestExit2DecodeError(t *testing.T) {
	c := fake(t, "spec")
	in := []any{tc{ID: "a"}, json.RawMessage(`{"id": "b", "x": `), tc{ID: "c"}}
	// RawMessage with invalid JSON cannot even be marshalled: client error.
	if _, err := c.Check(context.Background(), in); err == nil {
		t.Fatal("invalid raw JSON: want marshal error")
	}
	// A syntactically valid line that the oracle rejects: use a JSON string
	// (decodes fine on our side, not an object on the oracle's side).
	in = []any{tc{ID: "a"}, "not an object", tc{ID: "c", Bad: true}}
	res, err := c.Check(context.Background(), in)
	var ee *ExitError
	if !errors.As(err, &ee) || ee.Code != 2 {
		t.Fatalf("want ExitError code 2, got %v", err)
	}
	if len(ee.Errors) != 1 || ee.Errors[0].Line != 2 || !strings.Contains(ee.Errors[0].Error, "decode") {
		t.Errorf("errors = %+v", ee.Errors)
	}
	if len(res) != 3 {
		t.Errorf("results should still be returned: %+v", res)
	}
	if !strings.Contains(err.Error(), "line 2") {
		t.Errorf("message = %q", err.Error())
	}
}

func TestExit3Usage(t *testing.T) {
	c := fake(t, "usage")
	_, err := c.Check(context.Background(), cases(2))
	var ee *ExitError
	if !errors.As(err, &ee) || ee.Code != 3 || !strings.Contains(ee.Stderr, "usage") {
		t.Fatalf("want usage error, got %v", err)
	}
	c = fake(t, "spec")
	c.Args = []string{"--bogus"}
	if _, err := c.Check(context.Background(), cases(1)); !errors.As(err, &ee) || ee.Code != 3 {
		t.Fatalf("bogus flag: got %v", err)
	}
}

func TestBatching(t *testing.T) {
	c := fake(t, "spec")
	log := t.TempDir() + "/batches.log"
	t.Setenv("FAKE_ORACLE_LOG", log)
	c.BatchSize = 3
	res, err := c.Check(context.Background(), cases(8, 4, 7))
	if err != nil {
		t.Fatal(err)
	}
	if len(res) != 8 {
		t.Fatalf("got %d results", len(res))
	}
	for i, r := range res {
		if *r.ID != fmt.Sprintf("c%d", i) || r.OK == (i == 4 || i == 7) {
			t.Errorf("result %d = %+v", i, r)
		}
	}
	b, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Fields(string(b)); strings.Join(got, ",") != "3,3,2" {
		t.Errorf("batches = %v, want 3,3,2", got)
	}
	// line numbers in decode errors are global
	in := cases(5)
	in[4] = "oops"
	_, err = c.Check(context.Background(), in)
	var ee *ExitError
	if !errors.As(err, &ee) || len(ee.Errors) != 1 || ee.Errors[0].Line != 5 {
		t.Fatalf("want global line 5, got %v", err)
	}
}

func TestDefaultBatchSize(t *testing.T) {
	c := fake(t, "spec")
	log := t.TempDir() + "/batches.log"
	t.Setenv("FAKE_ORACLE_LOG", log)
	if _, err := c.Check(context.Background(), cases(DefaultBatchSize+1)); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(log)
	if got := strings.Join(strings.Fields(string(b)), ","); got != fmt.Sprintf("%d,1", DefaultBatchSize) {
		t.Errorf("batches = %s", got)
	}
}

func TestEmptyInput(t *testing.T) {
	c := fake(t, "spec")
	res, err := c.Check(context.Background(), nil)
	if err != nil || len(res) != 0 {
		t.Fatalf("res=%v err=%v", res, err)
	}
}

func TestProtocolViolations(t *testing.T) {
	for mode, want := range map[string]string{
		"short":   "line-count mismatch",
		"badid":   "id",
		"garbage": "not a result",
		"lie0":    "exit 0 but",
		"lie1":    "exit 1 but",
	} {
		t.Run(mode, func(t *testing.T) {
			c := fake(t, mode)
			_, err := c.Check(context.Background(), cases(3))
			if err == nil || !strings.Contains(err.Error(), want) {
				t.Errorf("err = %v, want containing %q", err, want)
			}
		})
	}
}

func TestMissingExecutable(t *testing.T) {
	c := &Client{Path: t.TempDir() + "/nope"}
	if _, err := c.Check(context.Background(), cases(1)); err == nil {
		t.Error("want error")
	}
	if _, err := c.Constants(context.Background()); err == nil {
		t.Error("want error")
	}
}

func TestConstants(t *testing.T) {
	c := fake(t, "spec")
	raw, err := c.Constants(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	same, err := SameJSON(raw, []byte(`{"A":1.0,"B":2}`))
	if err != nil || !same {
		t.Errorf("constants %s: same=%v err=%v", raw, same, err)
	}
	c = fake(t, "constants-fail")
	var ee *ExitError
	if _, err := c.Constants(context.Background()); !errors.As(err, &ee) || ee.Code != 3 {
		t.Errorf("err = %v", err)
	}
}

func TestSameJSON(t *testing.T) {
	for _, c := range []struct {
		a, b string
		want bool
	}{
		{`{"a":[1,2],"b":null}`, `{"b":null, "a":[1, 2]}`, true},
		{`{"a":1}`, `{"a":2}`, false},
		{`{"a":1}`, `{"a":1,"b":1}`, false},
		{`[1,2]`, `[2,1]`, false},
		{`1000000`, `1e6`, true},
		{`"x"`, `"x"`, true},
		{`true`, `"true"`, false},
	} {
		got, err := SameJSON([]byte(c.a), []byte(c.b))
		if err != nil || got != c.want {
			t.Errorf("SameJSON(%s,%s) = %v,%v", c.a, c.b, got, err)
		}
	}
	if _, err := SameJSON([]byte(`{`), []byte(`1`)); err == nil {
		t.Error("want error")
	}
}

func TestInconsistentLines(t *testing.T) {
	for mode, want := range map[string]string{
		"okfail":    "ok=true with failures",
		"failempty": "ok=false without failures",
		"nook":      `no "ok"`,
	} {
		t.Run(mode, func(t *testing.T) {
			_, err := fake(t, mode).Check(context.Background(), cases(2))
			if err == nil || !strings.Contains(err.Error(), want) {
				t.Errorf("err = %v, want containing %q", err, want)
			}
		})
	}
}

func TestNonStringIDs(t *testing.T) {
	in := []any{
		map[string]any{"id": 5},
		map[string]any{"id": "s"},
		map[string]any{"x": 1}, // no id: the oracle must answer null
		map[string]any{"id": map[string]any{"a": []int{1}}},
	}
	res, err := fake(t, "spec").Check(context.Background(), in)
	if err != nil {
		t.Fatal(err)
	}
	if res[0].ID != nil || string(res[0].RawID) != "5" || res[1].ID == nil || *res[1].ID != "s" ||
		res[2].ID != nil || string(res[2].RawID) != "null" || res[3].ID != nil || string(res[3].RawID) != `{"a":[1]}` {
		t.Errorf("results = %+v", res)
	}
	// 5 echoed as "5": mismatch; an absent id answered with "null" string: mismatch
	for _, c := range [][]any{in[:1], in[2:3], in[3:]} {
		if _, err := fake(t, "stringify-id").Check(context.Background(), c); err == nil || !strings.Contains(err.Error(), "id") {
			t.Errorf("%v: err = %v", c, err)
		}
	}
	// numeric id answered with a different number
	if _, err := fake(t, "badid").Check(context.Background(), in[:1]); err == nil {
		t.Error("badid on numeric id: want error")
	}
}

func TestContextCancel(t *testing.T) {
	for _, mode := range []string{"sleep", "child-hang"} {
		t.Run(mode, func(t *testing.T) {
			c := fake(t, mode)
			c.WaitDelay = 200 * time.Millisecond
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			defer cancel()
			start := time.Now()
			_, err := c.Check(ctx, cases(2))
			if !errors.Is(err, context.DeadlineExceeded) {
				t.Errorf("err = %v, want context.DeadlineExceeded", err)
			}
			if d := time.Since(start); d > 5*time.Second {
				t.Errorf("Check returned after %v", d)
			}
			start = time.Now()
			if _, err := c.Constants(ctx); !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 5*time.Second {
				t.Errorf("Constants: err = %v after %v", err, time.Since(start))
			}
		})
	}
}

// The oracle exits normally but a child keeps stdout open: bounded by WaitDelay, reported as an error.
func TestChildHoldsStdout(t *testing.T) {
	c := fake(t, "child")
	c.WaitDelay = 300 * time.Millisecond
	start := time.Now()
	_, err := c.Check(context.Background(), cases(2))
	if err == nil || !errors.Is(err, exec.ErrWaitDelay) {
		t.Errorf("err = %v, want exec.ErrWaitDelay", err)
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("Check returned after %v", d)
	}
}
