// Package oracle is a client for JSONL subprocess oracles (e.g. a Lean
// `lean_exe`) following the guardrail I/O contract:
//
//   - input: one JSON object per line (UTF-8, '\n'-separated), each optionally
//     carrying an "id" field;
//   - output: exactly one JSON line per input line, in input order:
//     {"id":..,"ok":true,"failures":[]} or {"id":null,"line":N,"ok":false,"error":".."};
//   - exit code 0 = all ok, 1 = at least one spec violation, 2 = at least one
//     decode/IO error (takes precedence over 1), 3 = usage error;
//   - `--constants` prints one JSON value and exits 0.
//
// The package knows nothing about the case schema.
package oracle

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"os/exec"
	"strings"
	"time"
)

// DefaultBatchSize is used when Client.BatchSize <= 0.
const DefaultBatchSize = 2000

// DefaultWaitDelay is used when Client.WaitDelay <= 0.
const DefaultWaitDelay = 2 * time.Second

// Client runs the oracle executable once per batch of cases.
type Client struct {
	Path      string   // executable
	Args      []string // extra arguments placed before any client-supplied flag
	BatchSize int      // cases per process invocation (default DefaultBatchSize)
	Dir       string   // working directory ("" = current)
	Env       []string // environment (nil = inherit)
	// WaitDelay bounds how long the client waits, after the context is done
	// or the oracle process has exited, for the process's output pipes to
	// close (they stay open if a child process inherited them, e.g. under a
	// wrapper script). Default DefaultWaitDelay. See exec.Cmd.WaitDelay.
	WaitDelay time.Duration
}

// Result is one output line of the oracle.
type Result struct {
	// ID is the output "id" if it is a JSON string, nil otherwise (null,
	// absent or a non-string id); RawID always holds the raw value ("null"
	// when absent). The client checks RawID against the input id.
	ID       *string         `json:"id"`
	RawID    json.RawMessage `json:"-"`
	Line     int             `json:"line,omitempty"`
	OK       bool            `json:"ok"`
	Failures []string        `json:"failures"`
	Error    string          `json:"error,omitempty"`
}

// ExitError reports an abnormal oracle exit (code 2, 3, or anything other than 0/1).
type ExitError struct {
	Code   int
	Stderr string
	// Errors holds the per-line decode/IO errors reported on stdout (exit 2).
	Errors []Result
}

func (e *ExitError) Error() string {
	var b strings.Builder
	switch e.Code {
	case 2:
		b.WriteString("oracle: decode/IO error (exit 2)")
	case 3:
		b.WriteString("oracle: usage error (exit 3)")
	default:
		fmt.Fprintf(&b, "oracle: unexpected exit code %d", e.Code)
	}
	for i, r := range e.Errors {
		if i == 5 {
			fmt.Fprintf(&b, "; ... (%d more)", len(e.Errors)-5)
			break
		}
		fmt.Fprintf(&b, "; line %d: %s", r.Line, r.Error)
	}
	if s := strings.TrimSpace(e.Stderr); s != "" {
		if len(s) > 2000 {
			s = s[:2000] + "..."
		}
		b.WriteString("; stderr: ")
		b.WriteString(s)
	}
	return b.String()
}

func (c *Client) batchSize() int {
	if c.BatchSize <= 0 {
		return DefaultBatchSize
	}
	return c.BatchSize
}

func (c *Client) command(ctx context.Context, extra ...string) *exec.Cmd {
	args := append(append([]string{}, c.Args...), extra...)
	cmd := exec.CommandContext(ctx, c.Path, args...) // Cancel (default): kill the process
	cmd.Dir = c.Dir
	cmd.Env = c.Env
	cmd.WaitDelay = c.waitDelay()
	return cmd
}

func (c *Client) waitDelay() time.Duration {
	if c.WaitDelay <= 0 {
		return DefaultWaitDelay
	}
	return c.WaitDelay
}

// runErr classifies the error of cmd.Run: a done context wins (the process
// was killed because of it), then a pipe held open past WaitDelay, then a
// start failure. It returns the exit code for *exec.ExitError.
func (c *Client) runErr(ctx context.Context, err error, what string) (int, error) {
	if err == nil {
		return 0, nil
	}
	if cerr := ctx.Err(); cerr != nil {
		return -1, fmt.Errorf("oracle: %s %s: %w", c.Path, what, cerr)
	}
	if errors.Is(err, exec.ErrWaitDelay) {
		return -1, fmt.Errorf("oracle: %s %s: output still open %v after the process exited (a child process inherited stdout/stderr?): %w", c.Path, what, c.waitDelay(), err)
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode(), nil
	}
	return -1, fmt.Errorf("oracle: run %s %s: %w", c.Path, what, err)
}

// Check sends cases (each marshalled to a single JSON line; json.RawMessage is
// passed through after compaction) to the oracle in batches and returns one
// Result per case, in order. Line numbers are rewritten to be 1-based over
// the whole input.
//
// Exit codes 0 and 1 are normal. Exit 2/3 (or any other code), a line-count
// mismatch, an id mismatch (the output id must equal the input id as JSON,
// whatever its type; null when the input has none), unparsable output, an
// inconsistent line ("ok":true with failures, "ok":false without failures,
// "error" under exit 0/1, missing "ok"), or an exit code inconsistent with
// the results (0 with a failing case, 1 with none) is returned as an error;
// results decoded so far are returned alongside the error. If ctx is done
// the error wraps ctx.Err().
func (c *Client) Check(ctx context.Context, cases []any) ([]Result, error) {
	lines := make([][]byte, len(cases))
	ids := make([]json.RawMessage, len(cases))
	for i, cs := range cases {
		b, err := json.Marshal(cs)
		if err != nil {
			return nil, fmt.Errorf("oracle: marshal case %d: %w", i, err)
		}
		var buf bytes.Buffer
		if err := json.Compact(&buf, b); err != nil {
			return nil, fmt.Errorf("oracle: case %d: %w", i, err)
		}
		lines[i] = buf.Bytes()
		ids[i] = json.RawMessage("null")
		var probe struct {
			ID json.RawMessage `json:"id"`
		}
		if json.Unmarshal(lines[i], &probe) == nil && probe.ID != nil {
			ids[i] = probe.ID
		}
	}
	out := make([]Result, 0, len(cases))
	bs := c.batchSize()
	for start := 0; start < len(lines); start += bs {
		end := min(start+bs, len(lines))
		res, err := c.runBatch(ctx, lines[start:end], ids[start:end], start)
		out = append(out, res...)
		if err != nil {
			return out, err
		}
	}
	return out, nil
}

func (c *Client) runBatch(ctx context.Context, lines [][]byte, ids []json.RawMessage, offset int) ([]Result, error) {
	var in bytes.Buffer
	for _, l := range lines {
		in.Write(l)
		in.WriteByte('\n')
	}
	var stdout, stderr bytes.Buffer
	cmd := c.command(ctx)
	cmd.Stdin = &in
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	code, err := c.runErr(ctx, cmd.Run(), fmt.Sprintf("(batch at case %d)", offset))
	if err != nil {
		return nil, err
	}
	results, parseErr := parseResults(stdout.Bytes())
	for i := range results {
		if results[i].Line > 0 {
			results[i].Line += offset
		}
	}
	batchErr := func(format string, a ...any) error {
		msg := fmt.Sprintf(format, a...)
		if s := strings.TrimSpace(stderr.String()); s != "" {
			msg += "; stderr: " + s
		}
		return fmt.Errorf("oracle: batch at case %d (exit %d): %s", offset, code, msg)
	}
	if code != 0 && code != 1 {
		var errs []Result
		for _, r := range results {
			if r.Error != "" {
				errs = append(errs, r)
			}
		}
		return results, &ExitError{Code: code, Stderr: stderr.String(), Errors: errs}
	}
	if parseErr != nil {
		return results, batchErr("%v", parseErr)
	}
	if len(results) != len(lines) {
		return results, batchErr("line-count mismatch: sent %d cases, got %d result lines", len(lines), len(results))
	}
	anyFail := false
	for i, r := range results {
		if same, err := SameJSON(r.RawID, ids[i]); err != nil || !same {
			return results, batchErr("result %d: id %s, want %s", offset+i, r.RawID, ids[i])
		}
		if r.Error != "" {
			return results, batchErr("result %d: error %q but exit code %d", offset+i, r.Error, code)
		}
		if r.OK && len(r.Failures) > 0 {
			return results, batchErr("result %d: inconsistent line: ok=true with failures %v", offset+i, r.Failures)
		}
		if !r.OK && len(r.Failures) == 0 {
			return results, batchErr("result %d: inconsistent line: ok=false without failures or error", offset+i)
		}
		if !r.OK {
			anyFail = true
		}
	}
	if code == 0 && anyFail {
		return results, batchErr("exit 0 but some cases failed")
	}
	if code == 1 && !anyFail {
		return results, batchErr("exit 1 but all cases ok")
	}
	return results, nil
}

func parseResults(out []byte) ([]Result, error) {
	var results []Result
	sc := bufio.NewScanner(bytes.NewReader(out))
	sc.Buffer(make([]byte, 0, 64*1024), 64*1024*1024)
	n := 0
	for sc.Scan() {
		n++
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var aux struct {
			ID       json.RawMessage `json:"id"`
			Line     int             `json:"line"`
			OK       *bool           `json:"ok"`
			Failures []string        `json:"failures"`
			Error    string          `json:"error"`
		}
		if err := json.Unmarshal(line, &aux); err != nil {
			return results, fmt.Errorf("output line %d is not a result: %v: %.200q", n, err, line)
		}
		if aux.OK == nil {
			return results, fmt.Errorf("output line %d is not a result: no \"ok\": %.200q", n, line)
		}
		r := Result{RawID: json.RawMessage("null"), Line: aux.Line, OK: *aux.OK, Failures: aux.Failures, Error: aux.Error}
		if aux.ID != nil {
			var buf bytes.Buffer
			if json.Compact(&buf, aux.ID) == nil {
				r.RawID = buf.Bytes()
			}
			var s string
			if bytes.HasPrefix(r.RawID, []byte(`"`)) && json.Unmarshal(r.RawID, &s) == nil {
				r.ID = &s
			}
		}
		results = append(results, r)
	}
	if err := sc.Err(); err != nil {
		return results, err
	}
	return results, nil
}

// Constants runs `<Path> <Args...> --constants` and returns its single JSON value.
func (c *Client) Constants(ctx context.Context) (json.RawMessage, error) {
	var stdout, stderr bytes.Buffer
	cmd := c.command(ctx, "--constants")
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	code, err := c.runErr(ctx, cmd.Run(), "--constants")
	if err != nil {
		return nil, err
	}
	if code != 0 {
		return nil, &ExitError{Code: code, Stderr: stderr.String()}
	}
	out := bytes.TrimSpace(stdout.Bytes())
	if !json.Valid(out) {
		return nil, fmt.Errorf("oracle: --constants output is not a single JSON value: %.200q", out)
	}
	return json.RawMessage(out), nil
}

// SameJSON reports whether two JSON documents are semantically equal
// (object key order and whitespace are ignored; numbers compared exactly).
func SameJSON(a, b []byte) (bool, error) {
	var x, y any
	da := json.NewDecoder(bytes.NewReader(a))
	da.UseNumber()
	if err := da.Decode(&x); err != nil {
		return false, err
	}
	db := json.NewDecoder(bytes.NewReader(b))
	db.UseNumber()
	if err := db.Decode(&y); err != nil {
		return false, err
	}
	return jsonEqual(x, y), nil
}

func jsonEqual(x, y any) bool {
	switch a := x.(type) {
	case map[string]any:
		b, ok := y.(map[string]any)
		if !ok || len(a) != len(b) {
			return false
		}
		for k, v := range a {
			w, ok := b[k]
			if !ok || !jsonEqual(v, w) {
				return false
			}
		}
		return true
	case []any:
		b, ok := y.([]any)
		if !ok || len(a) != len(b) {
			return false
		}
		for i := range a {
			if !jsonEqual(a[i], b[i]) {
				return false
			}
		}
		return true
	case json.Number:
		b, ok := y.(json.Number)
		if !ok {
			return false
		}
		ra, okA := new(big.Rat).SetString(a.String())
		rb, okB := new(big.Rat).SetString(b.String())
		return okA && okB && ra.Cmp(rb) == 0
	default:
		return x == y
	}
}
