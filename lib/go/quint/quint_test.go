package quint

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	"example.com/guardrail/itf"
	"example.com/guardrail/pbt"
)

// When FAKE_QUINT is set the test binary acts as a fake `quint` CLI.
func TestMain(m *testing.M) {
	if mode := os.Getenv("FAKE_QUINT"); mode != "" {
		os.Exit(fakeQuint(mode, os.Args[1:]))
	}
	os.Exit(m.Run())
}

func fakeQuint(mode string, args []string) int {
	if mode == "fail" {
		os.Stderr.WriteString("error: [QNT404] Name 'nope' not found\n")
		return 1
	}
	var out string
	n := 1
	for _, a := range args {
		if v, ok := strings.CutPrefix(a, "--out-itf="); ok {
			out = v
		}
		if v, ok := strings.CutPrefix(a, "--n-traces="); ok {
			n, _ = strconv.Atoi(v)
		}
	}
	if mode == "none" {
		return 0
	}
	for i := 0; i < n; i++ {
		f := strings.ReplaceAll(out, "{seq}", strconv.Itoa(i))
		if err := os.WriteFile(f, []byte(`{"vars":["n"],"states":[{"n":{"#bigint":"`+strconv.Itoa(i)+`"}}]}`), 0o644); err != nil {
			return 2
		}
	}
	return 0
}

func TestArgs(t *testing.T) {
	got, err := Args(RunOptions{Spec: "m.qnt", Main: "m", OutDir: "out", NTraces: 100, MaxSamples: 200,
		MaxSteps: 30, Seed: "42", Invariants: []string{"inv1", "inv2"}})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"run", "m.qnt", "--mbt", "--out-itf=out/trace_{seq}.itf.json", "--n-traces=100",
		"--max-samples=200", "--max-steps=30", "--seed=42", "--main=m", "--invariants", "inv1", "inv2"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("args =\n%q\nwant\n%q", got, want)
	}
	// defaults: max-samples follows n-traces (quint defaults it to 1 when --seed is given)
	got, _ = Args(RunOptions{Spec: "m.qnt", OutDir: "o", NTraces: 5, Seed: "1"})
	if !reflect.DeepEqual(got[4:6], []string{"--n-traces=5", "--max-samples=5"}) {
		t.Errorf("defaults: %q", got)
	}
	for _, bad := range []RunOptions{{OutDir: "o"}, {Spec: "s"}, {Spec: "s", OutDir: "o", NTraces: 10, MaxSamples: 5}} {
		if _, err := Args(bad); err == nil {
			t.Errorf("Args(%+v): want error", bad)
		}
	}
}

func fakeCmd(t *testing.T, mode string) []string {
	t.Setenv("FAKE_QUINT", mode)
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return []string{exe}
}

func TestRunMBTFake(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "traces")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	stale := filepath.Join(dir, "trace_99.itf.json")
	os.WriteFile(stale, []byte("{}"), 0o644)
	files, err := RunMBT(context.Background(), RunOptions{Spec: "x.qnt", OutDir: dir, NTraces: 12, Command: fakeCmd(t, "ok")})
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 12 || filepath.Base(files[2]) != "trace_2.itf.json" || filepath.Base(files[11]) != "trace_11.itf.json" {
		t.Errorf("files = %v", files)
	}
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Error("stale trace should have been removed")
	}
	// KeepExisting
	os.WriteFile(stale, []byte("{}"), 0o644)
	files, err = RunMBT(context.Background(), RunOptions{Spec: "x.qnt", OutDir: dir, NTraces: 2, KeepExisting: true, Command: fakeCmd(t, "ok")})
	if err != nil || len(files) != 13 || filepath.Base(files[12]) != "trace_99.itf.json" {
		t.Errorf("keep: %v %v", files, err)
	}
}

func TestRunMBTFailures(t *testing.T) {
	dir := t.TempDir()
	_, err := RunMBT(context.Background(), RunOptions{Spec: "x.qnt", OutDir: dir, Command: fakeCmd(t, "fail")})
	if err == nil || !strings.Contains(err.Error(), "QNT404") {
		t.Errorf("err = %v", err)
	}
	_, err = RunMBT(context.Background(), RunOptions{Spec: "x.qnt", OutDir: dir, Command: fakeCmd(t, "none")})
	if err == nil || !strings.Contains(err.Error(), "no traces") {
		t.Errorf("err = %v", err)
	}
}

// findQuintProject walks up from the working directory to a directory with
// node_modules/@informalsystems/quint.
func findQuintProject() string {
	d, _ := os.Getwd()
	for {
		if _, err := os.Stat(filepath.Join(d, "node_modules", "@informalsystems", "quint")); err == nil {
			return d
		}
		p := filepath.Dir(d)
		if p == d {
			return ""
		}
		d = p
	}
}

// Integration: runs the real quint on the design-spike model. The quint
// command is $QUINT if set (the Makefile exports it), otherwise `npx quint`
// inside the nearest directory with node_modules/@informalsystems/quint.
// If neither is available the test skips, or fails under GUARDRAIL_STRICT;
// if quint is available but broken, it always fails.
func TestRunMBTReal(t *testing.T) {
	if testing.Short() && !pbt.Strict() {
		t.Skip("short mode")
	}
	var command []string
	root := ""
	if q := os.Getenv("QUINT"); q != "" {
		command = []string{q}
	} else if root = findQuintProject(); root != "" {
		if _, err := exec.LookPath("npx"); err != nil {
			pbt.Missing(t, "npx not found (quint is installed under %s)", root)
		}
		command = []string{"npx", "quint"}
	} else {
		pbt.Missing(t, "quint not installed (no $QUINT, no node_modules/@informalsystems/quint above cwd)")
	}
	spec, _ := filepath.Abs("testdata/spike_ledger.qnt")
	out := t.TempDir()
	files, err := RunMBT(pbt.Context(t, 3*time.Minute), RunOptions{Spec: spec, OutDir: out, NTraces: 3, MaxSamples: 3,
		MaxSteps: 5, Seed: "7", Dir: root, Command: command})
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 3 {
		t.Fatalf("files = %v", files)
	}
	tr, err := itf.ParseFile(files[0])
	if err != nil {
		t.Fatal(err)
	}
	if tr.States[0].ActionTaken() != "init" || len(tr.States) < 2 {
		t.Errorf("unexpected trace: %d states, first action %q", len(tr.States), tr.States[0].ActionTaken())
	}
}
