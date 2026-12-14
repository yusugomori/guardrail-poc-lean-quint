package pbt

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSeedFromEnv(t *testing.T) {
	t.Setenv(EnvSeed, "42")
	if s := Seed(t); s != 42 {
		t.Errorf("seed = %d", s)
	}
	t.Setenv(EnvSeed, "0x10")
	if s := Seed(t); s != 16 {
		t.Errorf("seed = %d", s)
	}
}

func TestSeedFromTime(t *testing.T) {
	t.Setenv(EnvSeed, "")
	a := Seed(t)
	if a == 0 {
		t.Error("time-derived seed should be non-zero")
	}
}

func TestRandDeterministic(t *testing.T) {
	a, b := Rand(7), Rand(7)
	for i := 0; i < 10; i++ {
		if a.Uint64() != b.Uint64() {
			t.Fatal("same seed should give same sequence")
		}
	}
	if Rand(7).Uint64() == Rand(8).Uint64() {
		t.Error("different seeds should (very likely) differ")
	}
}

func TestCaseID(t *testing.T) {
	if got := CaseID("pbt", 42, 17); got != "pbt:seed=42:n=17" {
		t.Errorf("CaseID = %q", got)
	}
}

func TestN(t *testing.T) {
	t.Setenv(EnvN, "")
	if N(t, 5000) != 5000 {
		t.Error("default")
	}
	t.Setenv(EnvN, "12")
	if N(t, 5000) != 12 {
		t.Error("env")
	}
}

func TestStrictAndMissing(t *testing.T) {
	t.Setenv(EnvStrict, "")
	if Strict() {
		t.Error("not strict")
	}
	skipped := false
	t.Run("skips", func(t *testing.T) {
		defer func() { skipped = t.Skipped() }()
		RequireFile(t, filepath.Join(t.TempDir(), "nope"), "thing", false)
		t.Error("should not reach")
	})
	if !skipped {
		t.Error("RequireFile should skip when not strict")
	}
	for v, want := range map[string]bool{"": false, "0": false, "false": false, " FALSE ": false,
		"1": true, "true": true, "TRUE": true, " 1 ": true, "yes": true} {
		t.Setenv(EnvStrict, v)
		if Strict() != want {
			t.Errorf("%s=%q: Strict() = %v", EnvStrict, v, !want)
		}
	}
	t.Setenv(EnvStrict, "1")
	// Strict mode must Fatal; exercise it with a recording TB.
	rec := &recTB{TB: t}
	func() {
		defer func() { recover() }()
		Missing(rec, "x %d", 1)
	}()
	if !rec.fatal || !strings.Contains(rec.msg, "x 1") {
		t.Errorf("strict Missing: fatal=%v msg=%q", rec.fatal, rec.msg)
	}
}

type recTB struct {
	testing.TB
	fatal bool
	msg   string
}

func (r *recTB) Helper() {}
func (r *recTB) Fatalf(f string, a ...any) {
	r.fatal = true
	r.msg = fmtS(f, a...)
	panic("fatal")
}

func fmtS(f string, a ...any) string { return strings.TrimSpace(fmt.Sprintf(f, a...)) }

func TestRequireFileExec(t *testing.T) {
	t.Setenv(EnvStrict, "")
	dir := t.TempDir()
	p := filepath.Join(dir, "f")
	os.WriteFile(p, []byte("x"), 0o644)
	if got := RequireFile(t, p, "file", false); got != p {
		t.Errorf("got %q", got)
	}
	skipped := false
	t.Run("notexec", func(t *testing.T) {
		defer func() { skipped = t.Skipped() }()
		RequireFile(t, p, "exe", true)
	})
	if !skipped {
		t.Error("non-executable should skip")
	}
	os.Chmod(p, 0o755)
	RequireFile(t, p, "exe", true)
	if m := RequireGlob(t, filepath.Join(dir, "*"), "files"); len(m) != 1 {
		t.Errorf("glob = %v", m)
	}
}

func TestFindRoot(t *testing.T) {
	root := t.TempDir()
	deep := filepath.Join(root, "a", "b", "c")
	os.MkdirAll(deep, 0o755)
	os.WriteFile(filepath.Join(root, "go.work"), nil, 0o644)
	got, err := FindRoot(deep, "go.work", ".git")
	if err != nil {
		t.Fatal(err)
	}
	ge, _ := filepath.EvalSymlinks(got)
	re, _ := filepath.EvalSymlinks(root)
	if ge != re {
		t.Errorf("root = %q, want %q", got, root)
	}
	if _, err := FindRoot(deep, "definitely-not-a-marker-xyz"); err == nil {
		t.Error("want error")
	}
	t.Setenv(EnvRoot, root)
	if r, _ := RepoRoot(); r != root {
		t.Errorf("RepoRoot with env = %q", r)
	}
}

func TestAppendJSONL(t *testing.T) {
	p := filepath.Join(t.TempDir(), "sub", "f.jsonl")
	os.MkdirAll(filepath.Dir(p), 0o755)
	os.WriteFile(p, []byte("old\n"), 0o644)
	if err := AppendJSONL(p, map[string]int{"a": 1}); err != nil {
		t.Fatal(err)
	}
	if err := AppendJSONL(p, map[string]int{"b": 2}, map[string]int{"c": 3}); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(p)
	if string(b) != "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n" {
		t.Errorf("content = %q", b)
	}
	if err := AppendJSONL(p); err != nil {
		t.Error(err)
	}
	if err := AppendJSONL(p, func() {}); err == nil {
		t.Error("unmarshalable record: want error")
	}
}

func TestEnvOr(t *testing.T) {
	t.Setenv("PBT_TEST_X", "")
	if EnvOr("PBT_TEST_X", "d") != "d" {
		t.Error("default")
	}
	t.Setenv("PBT_TEST_X", "v")
	if EnvOr("PBT_TEST_X", "d") != "v" {
		t.Error("env")
	}
}

func TestContext(t *testing.T) {
	ctx := Context(t, time.Hour)
	dl, ok := ctx.Deadline()
	if !ok || time.Until(dl) > time.Hour {
		t.Errorf("deadline %v %v", dl, ok)
	}
	if td, ok := t.Deadline(); ok && !dl.Before(td) {
		t.Errorf("deadline %v not before test deadline %v", dl, td)
	}
	short := Context(t, 10*time.Millisecond)
	select {
	case <-short.Done():
	case <-time.After(5 * time.Second):
		t.Error("short context did not expire")
	}
	var inner context.Context
	t.Run("sub", func(t *testing.T) { inner = Context(t, time.Hour) })
	if inner.Err() == nil {
		t.Error("context should be cancelled when its test ends")
	}
}
