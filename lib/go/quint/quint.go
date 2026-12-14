// Package quint wraps `npx quint run --mbt` to generate ITF traces for
// model-based testing.
package quint

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// RunOptions configures RunMBT.
type RunOptions struct {
	Spec       string   // path to the .qnt file
	Main       string   // main module ("" = derived from the file name by quint)
	OutDir     string   // traces are written to <OutDir>/trace_{seq}.itf.json
	NTraces    int      // --n-traces (default 1)
	MaxSamples int      // --max-samples (default NTraces; quint requires NTraces <= MaxSamples)
	MaxSteps   int      // --max-steps (0 = quint default)
	Seed       string   // --seed ("" = none; note quint's --max-samples defaults to 1 with a seed)
	Invariants []string // --invariants (empty = the module's own invariant definitions)

	// Command is the quint command line prefix (default ["npx", "quint"]).
	Command []string
	// Dir is the working directory (default: current). For npx this must be
	// inside the project that has quint installed.
	Dir string
	// KeepExisting disables the default removal of existing trace_*.itf.json
	// files from OutDir before running.
	KeepExisting bool
}

// TracePattern is the --out-itf file name pattern used by RunMBT.
const TracePattern = "trace_{seq}.itf.json"

// Args returns the quint arguments (without the command prefix) for o.
func Args(o RunOptions) ([]string, error) {
	if o.Spec == "" {
		return nil, fmt.Errorf("quint: Spec is required")
	}
	if o.OutDir == "" {
		return nil, fmt.Errorf("quint: OutDir is required")
	}
	n := o.NTraces
	if n <= 0 {
		n = 1
	}
	samples := o.MaxSamples
	if samples <= 0 {
		samples = n
	}
	if n > samples {
		return nil, fmt.Errorf("quint: NTraces (%d) must be <= MaxSamples (%d)", n, samples)
	}
	args := []string{"run", o.Spec, "--mbt",
		"--out-itf=" + filepath.Join(o.OutDir, TracePattern),
		"--n-traces=" + strconv.Itoa(n),
		"--max-samples=" + strconv.Itoa(samples),
	}
	if o.MaxSteps > 0 {
		args = append(args, "--max-steps="+strconv.Itoa(o.MaxSteps))
	}
	if o.Seed != "" {
		args = append(args, "--seed="+o.Seed)
	}
	if o.Main != "" {
		args = append(args, "--main="+o.Main)
	}
	if len(o.Invariants) > 0 {
		args = append(args, "--invariants")
		args = append(args, o.Invariants...)
	}
	return args, nil
}

// RunMBT runs quint and returns the generated trace files (sorted by sequence number).
func RunMBT(ctx context.Context, o RunOptions) ([]string, error) {
	args, err := Args(o)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(o.OutDir, 0o755); err != nil {
		return nil, err
	}
	if !o.KeepExisting {
		old, _ := filepath.Glob(filepath.Join(o.OutDir, "trace_*.itf.json"))
		for _, f := range old {
			if err := os.Remove(f); err != nil {
				return nil, err
			}
		}
	}
	command := o.Command
	if len(command) == 0 {
		command = []string{"npx", "quint"}
	}
	cmd := exec.CommandContext(ctx, command[0], append(append([]string{}, command[1:]...), args...)...)
	cmd.Dir = o.Dir
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("quint: %s %s: %w\n%s", strings.Join(command, " "), strings.Join(args, " "), err, tail(out.String(), 4000))
	}
	files, err := Traces(o.OutDir)
	if err != nil {
		return nil, err
	}
	if len(files) == 0 {
		return nil, fmt.Errorf("quint: no traces written to %s\n%s", o.OutDir, tail(out.String(), 4000))
	}
	return files, nil
}

// Traces lists <dir>/trace_N.itf.json sorted by N.
func Traces(dir string) ([]string, error) {
	files, err := filepath.Glob(filepath.Join(dir, "trace_*.itf.json"))
	if err != nil {
		return nil, err
	}
	seq := func(f string) int {
		s := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(f), "trace_"), ".itf.json")
		n, err := strconv.Atoi(s)
		if err != nil {
			return -1
		}
		return n
	}
	sort.Slice(files, func(i, j int) bool {
		a, b := seq(files[i]), seq(files[j])
		if a != b {
			return a < b
		}
		return files[i] < files[j]
	})
	return files, nil
}

func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return "..." + s[len(s)-n:]
}
