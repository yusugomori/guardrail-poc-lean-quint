// Package pbt holds small, application-independent helpers for
// property-based tests in the guardrail setup: seed management, case IDs,
// the GUARDRAIL_* environment conventions (strict vs. skip when generated
// artifacts are missing), repository-root discovery and failure dumps.
package pbt

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// Environment variable names.
const (
	EnvSeed   = "GUARDRAIL_SEED"
	EnvN      = "GUARDRAIL_PBT_N"
	EnvStrict = "GUARDRAIL_STRICT"
	EnvRoot   = "GUARDRAIL_REPO_ROOT"
)

// Seed returns the PBT seed: GUARDRAIL_SEED if set (decimal or 0x-hex),
// otherwise derived from the current time. The seed is always logged, and
// logged again with a reproduction hint if the test fails.
func Seed(t testing.TB) uint64 {
	t.Helper()
	var seed uint64
	if s := strings.TrimSpace(os.Getenv(EnvSeed)); s != "" {
		v, err := strconv.ParseUint(s, 0, 64)
		if err != nil {
			t.Fatalf("pbt: invalid %s=%q: %v", EnvSeed, s, err)
		}
		seed = v
	} else {
		seed = uint64(time.Now().UnixNano())
	}
	t.Logf("%s=%d", EnvSeed, seed)
	t.Cleanup(func() {
		if t.Failed() {
			t.Logf("FAILED with %s=%d (reproduce: %s=%d go test -run '^%s$' ...)", EnvSeed, seed, EnvSeed, seed, t.Name())
		}
	})
	return seed
}

// Rand returns a deterministic PRNG for seed.
func Rand(seed uint64) *rand.Rand {
	return rand.New(rand.NewPCG(seed, seed^0x9e3779b97f4a7c15))
}

// CaseID formats a case identifier: "<prefix>:seed=<seed>:n=<n>".
func CaseID(prefix string, seed uint64, n int) string {
	return fmt.Sprintf("%s:seed=%d:n=%d", prefix, seed, n)
}

// N returns GUARDRAIL_PBT_N if set to a positive integer, otherwise def.
func N(t testing.TB, def int) int {
	t.Helper()
	s := strings.TrimSpace(os.Getenv(EnvN))
	if s == "" {
		return def
	}
	n, err := strconv.Atoi(s)
	if err != nil || n <= 0 {
		t.Fatalf("pbt: invalid %s=%q", EnvN, s)
	}
	return n
}

// Strict reports whether GUARDRAIL_STRICT is set to a strict value: "1" or
// "true" (any case). "", "0" and "false" mean not strict; any other
// non-empty value is also treated as strict (fail closed).
func Strict() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(EnvStrict))) {
	case "", "0", "false":
		return false
	}
	return true
}

// Context returns a context for calls to external tools (oracles, model
// checkers) from a test: it is cancelled when the test finishes, times out
// after at most d, and, when the test binary has a -timeout deadline, ends
// 10% (at least 1s) before it, so that a hung tool is reported as a test
// failure rather than as a panic of the whole binary.
func Context(t testing.TB, d time.Duration) context.Context {
	t.Helper()
	deadline := time.Now().Add(d)
	if dt, ok := t.(interface{ Deadline() (time.Time, bool) }); ok {
		if td, ok := dt.Deadline(); ok {
			margin := max(time.Until(td)/10, time.Second)
			if early := td.Add(-margin); early.Before(deadline) {
				deadline = early
			}
		}
	}
	ctx, cancel := context.WithDeadline(t.Context(), deadline)
	t.Cleanup(cancel)
	return ctx
}

// Missing reports a missing generated artifact: t.Fatalf under
// GUARDRAIL_STRICT=1, t.Skipf otherwise. Remember: skip is not pass.
func Missing(t testing.TB, format string, args ...any) {
	t.Helper()
	msg := fmt.Sprintf(format, args...)
	if Strict() {
		t.Fatalf("missing artifact (%s=1): %s", EnvStrict, msg)
	}
	t.Skipf("skipping (set %s=1 to fail instead): %s", EnvStrict, msg)
}

// RequireFile calls Missing unless path exists (and, if exec is true, is an
// executable regular file). It returns path for convenience.
func RequireFile(t testing.TB, path, what string, exec bool) string {
	t.Helper()
	fi, err := os.Stat(path)
	switch {
	case err != nil:
		Missing(t, "%s not found at %s", what, path)
	case fi.IsDir():
		Missing(t, "%s at %s is a directory", what, path)
	case exec && fi.Mode().Perm()&0o111 == 0:
		Missing(t, "%s at %s is not executable", what, path)
	}
	return path
}

// RequireGlob calls Missing unless pattern matches at least one file; it returns the matches.
func RequireGlob(t testing.TB, pattern, what string) []string {
	t.Helper()
	m, err := filepath.Glob(pattern)
	if err != nil {
		t.Fatalf("pbt: bad glob %q: %v", pattern, err)
	}
	if len(m) == 0 {
		Missing(t, "no %s matching %s", what, pattern)
	}
	return m
}

// RepoRoot returns GUARDRAIL_REPO_ROOT if set, otherwise the nearest
// ancestor of the working directory containing go.work or .git.
func RepoRoot() (string, error) {
	if r := os.Getenv(EnvRoot); r != "" {
		return filepath.Abs(r)
	}
	wd, err := os.Getwd()
	if err != nil {
		return "", err
	}
	return FindRoot(wd, "go.work", ".git")
}

// FindRoot walks up from start to the first directory containing any of markers.
func FindRoot(start string, markers ...string) (string, error) {
	d, err := filepath.Abs(start)
	if err != nil {
		return "", err
	}
	for {
		for _, m := range markers {
			if _, err := os.Stat(filepath.Join(d, m)); err == nil {
				return d, nil
			}
		}
		p := filepath.Dir(d)
		if p == d {
			return "", fmt.Errorf("pbt: no %s found above %s", strings.Join(markers, " or "), start)
		}
		d = p
	}
}

// EnvOr returns the environment variable name if set, else def.
func EnvOr(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

var (
	truncMu   sync.Mutex
	truncated = map[string]bool{}
)

// AppendJSONL appends records (one JSON line each) to path, creating parent
// directories. The first call for a given path in a process truncates the
// file, so a file reflects only the current `go test` process.
func AppendJSONL(path string, records ...any) error {
	if len(records) == 0 {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	truncMu.Lock()
	defer truncMu.Unlock()
	flag := os.O_CREATE | os.O_WRONLY | os.O_APPEND
	if !truncated[path] {
		flag |= os.O_TRUNC
		truncated[path] = true
	}
	f, err := os.OpenFile(path, flag, 0o644)
	if err != nil {
		return err
	}
	var errs []error
	for _, r := range records {
		b, err := json.Marshal(r)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if _, err := f.Write(append(b, '\n')); err != nil {
			errs = append(errs, err)
		}
	}
	errs = append(errs, f.Close())
	return errors.Join(errs...)
}
