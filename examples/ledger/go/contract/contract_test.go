// Package contract checks the Go side against the human-owned contract
// files in examples/ledger/contract (DESIGN §4.1, §5.1.4).
package contract

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"example.com/guardrail/oracle"
	gpbt "example.com/guardrail/pbt"
	"example.com/ledger/internal/harness"
	"example.com/ledger/ledger"
	"example.com/ledger/spec"
)

func goConstants() []byte {
	b, _ := json.Marshal(map[string]int64{
		"FEE_BPS": ledger.FeeBps, "FEE_DENOM": ledger.FeeDenom, "FEE_CAP": ledger.FeeCap,
		"MAX_AMOUNT": ledger.MaxAmount, "HOLD_TTL": ledger.HoldTTL,
	})
	return b
}

// DESIGN §4.1 verbatim.
const designConstants = `{"FEE_BPS":300,"FEE_DENOM":10000,"FEE_CAP":5,"MAX_AMOUNT":1000000,"HOLD_TTL":3}`

// TestConstants: Go constants == DESIGN §4.1 == constants.json == the
// `pure val`s of ledger.qnt == `ledger-oracle --constants`.
func TestConstants(t *testing.T) {
	if same, _ := oracle.SameJSON(goConstants(), []byte(designConstants)); !same {
		t.Errorf("Go constants %s differ from DESIGN §4.1 %s", goConstants(), designConstants)
	}
	t.Run("contract", func(t *testing.T) {
		p := gpbt.RequireFile(t, filepath.Join(harness.ContractDir(t), "constants.json"), "contract constants.json", false)
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		same, err := oracle.SameJSON(goConstants(), b)
		if err != nil {
			t.Fatalf("%s: %v", p, err)
		}
		if !same {
			t.Errorf("Go constants %s != %s %s", goConstants(), p, bytes.TrimSpace(b))
		}
	})
	t.Run("quint", func(t *testing.T) {
		p := gpbt.RequireFile(t, filepath.Join(harness.Root(t), "examples", "ledger", "quint", "ledger.qnt"), "Quint model ledger.qnt", false)
		q, err := quintConstants(harness.Context(t), harness.Quint(t), p, "ledger")
		if err != nil {
			t.Fatalf("%s: %v", p, err)
		}
		b, _ := json.Marshal(q)
		if same, _ := oracle.SameJSON(goConstants(), b); !same {
			t.Errorf("Go constants %s != %s %s", goConstants(), p, b)
		}
	})
	t.Run("oracle", func(t *testing.T) {
		cl := harness.Oracle(t)
		raw, err := cl.Constants(harness.Context(t))
		if err != nil {
			t.Fatal(err)
		}
		if same, _ := oracle.SameJSON(goConstants(), raw); !same {
			t.Errorf("Go constants %s != ledger-oracle --constants %s", goConstants(), raw)
		}
	})
}

// constantNames are the DESIGN §4.1 constants, as named in constants.json
// and in the Quint model.
var constantNames = []string{"FEE_BPS", "FEE_DENOM", "FEE_CAP", "MAX_AMOUNT", "HOLD_TTL"}

// quintModule is the part of `quint parse --out` JSON that quintConstants
// reads: the declarations of each module and the parse errors.
type quintModule struct {
	Name         string `json:"name"`
	Declarations []struct {
		Kind      string `json:"kind"`
		Name      string `json:"name"`
		Qualifier string `json:"qualifier"`
		Expr      *struct {
			Kind  string      `json:"kind"`
			Value json.Number `json:"value"`
		} `json:"expr"`
	} `json:"declarations"`
}

// quintConstants reads the DESIGN §4.1 constants of module `module` in the
// Quint file path, as Quint itself parses it (`quint parse --out`; no
// regular expressions over the source, so comments, multi-line expressions
// and layout are Quint's business). Each constant must be declared exactly
// once in the module, as a `pure val` whose whole expression is an integer
// literal; a computed value (e.g. `300 * 2`, also across lines), a
// declaration hidden in a comment, a `const` parameter, a rename or a
// duplicate is an error.
func quintConstants(ctx context.Context, quint, path, module string) (map[string]int64, error) {
	tmp, err := os.MkdirTemp("", "quint-parse-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	out := filepath.Join(tmp, "parse.json")
	cmd := exec.CommandContext(ctx, quint, "parse", path, "--out", out)
	if b, err := cmd.CombinedOutput(); err != nil {
		return nil, fmt.Errorf("quint parse %s: %v\n%s", path, err, b)
	}
	b, err := os.ReadFile(out)
	if err != nil {
		return nil, fmt.Errorf("quint parse output: %v", err)
	}
	var parsed struct {
		Errors  []json.RawMessage `json:"errors"`
		Modules []quintModule     `json:"modules"`
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	if err := dec.Decode(&parsed); err != nil {
		return nil, fmt.Errorf("quint parse output: %v", err)
	}
	if len(parsed.Errors) > 0 {
		return nil, fmt.Errorf("quint parse: %d errors: %s", len(parsed.Errors), parsed.Errors[0])
	}
	var mod *quintModule
	for i := range parsed.Modules {
		if parsed.Modules[i].Name == module {
			if mod != nil {
				return nil, fmt.Errorf("module %s declared twice", module)
			}
			mod = &parsed.Modules[i]
		}
	}
	if mod == nil {
		return nil, fmt.Errorf("no module %s in %s", module, path)
	}
	consts := map[string]int64{}
	for _, name := range constantNames {
		n := 0
		for _, d := range mod.Declarations {
			if d.Name != name {
				continue
			}
			n++
			if d.Kind != "def" || d.Qualifier != "pureval" {
				return nil, fmt.Errorf("%s: declared as %s %s, want pure val", name, d.Kind, d.Qualifier)
			}
			if d.Expr == nil || d.Expr.Kind != "int" {
				kind := "<none>"
				if d.Expr != nil {
					kind = d.Expr.Kind
				}
				return nil, fmt.Errorf("%s: expression is a %s, want an integer literal", name, kind)
			}
			v, err := strconv.ParseInt(d.Expr.Value.String(), 10, 64)
			if err != nil {
				return nil, fmt.Errorf("%s: %v", name, err)
			}
			consts[name] = v
		}
		if n != 1 {
			return nil, fmt.Errorf("%s: %d declarations in module %s, want exactly 1", name, n, module)
		}
	}
	return consts, nil
}

func TestQuintConstantsParser(t *testing.T) {
	quint := harness.Quint(t)
	good := "module ledger {\n  pure val FEE_BPS = 300\n  pure val FEE_DENOM: int = 10000   // denominator\n" +
		"  pure val FEE_CAP = 5\n  pure val MAX_AMOUNT = 1000000\n  pure val HOLD_TTL = 3\n  pure val HOLD_TTL_X = 9\n}\n"
	dir := t.TempDir()
	run := func(name, src string) (map[string]int64, error) {
		p := filepath.Join(dir, strings.ReplaceAll(name, " ", "_")+".qnt")
		if err := os.WriteFile(p, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		return quintConstants(harness.Context(t), quint, p, "ledger")
	}
	q, err := run("good", good)
	if err != nil || q["FEE_BPS"] != 300 || q["FEE_DENOM"] != 10000 || q["FEE_CAP"] != 5 || q["MAX_AMOUNT"] != 1000000 || q["HOLD_TTL"] != 3 || len(q) != 5 {
		t.Fatalf("good: %v %v", q, err)
	}
	for name, src := range map[string]string{
		"missing":   strings.Replace(good, "  pure val FEE_CAP = 5\n", "", 1),
		"renamed":   strings.Replace(good, "FEE_CAP =", "FEE_CAPS =", 1),
		"duplicate": strings.Replace(good, "  pure val FEE_CAP = 5\n", "  pure val FEE_CAP = 5\n  pure val FEE_CAP = 5\n", 1),
		"computed":  strings.Replace(good, "FEE_CAP = 5", "FEE_CAP = 2 + 3", 1),
		// a multi-line expression: a line-based reader sees `= 300`
		"multi-line expression": strings.Replace(good, "FEE_BPS = 300", "FEE_BPS = 300\n  * 2", 1),
		"multi-line literal":    strings.Replace(good, "FEE_DENOM: int = 10000", "FEE_DENOM: int =\n    10000 * 2", 1),
		// the only declaration sits in a block comment
		"block comment": strings.Replace(good, "  pure val FEE_CAP = 5\n", "  /*\n  pure val FEE_CAP = 5\n  */\n", 1),
		"const":         strings.Replace(good, "pure val FEE_CAP = 5", "const FEE_CAP: int", 1),
		"not pure":      strings.Replace(good, "pure val HOLD_TTL = 3", "val HOLD_TTL = 3", 1),
		"def":           strings.Replace(good, "pure val HOLD_TTL = 3", "pure def HOLD_TTL = 3", 1),
		"overflow":      strings.Replace(good, "MAX_AMOUNT = 1000000", "MAX_AMOUNT = 99999999999999999999", 1),
		"other module":  strings.Replace(good, "module ledger", "module ledger2", 1),
		"syntax error":  strings.Replace(good, "FEE_CAP = 5", "FEE_CAP = = 5", 1),
	} {
		if src == good {
			t.Fatalf("%s: mutation did not apply", name)
		}
		if q, err := run(name, src); err == nil {
			t.Errorf("%s: want error, got %v", name, q)
		} else {
			t.Logf("%s: %v", name, strings.SplitN(err.Error(), "\n", 2)[0])
		}
	}
}

// requiredCase is the minimum contract for one golden case.
type requiredCase struct {
	ok          bool
	mustInclude []string
}

// requiredGoldenPath is the [H:gate] file that fixes the golden cases of
// DESIGN §5.1.4 (g1–g16): each id must be present in golden.jsonl and
// golden.expected.jsonl with this expected verdict, and every name of
// mustInclude must be listed (exactly) in the expected line's mustInclude and
// appear (as a prefix, §5.1.2) among the oracle's failures. The contract
// files may add cases but cannot drop, flip or weaken these.
func requiredGoldenPath(t testing.TB) string {
	return filepath.Join(harness.Root(t), ".guardrail", "golden-required.json")
}

// parseRequired decodes golden-required.json strictly: {"_comment"?,
// "cases": [{"id","ok","mustInclude"}...]} with at least one case, every
// field present, non-empty unique ids, non-empty unique names, and an empty
// mustInclude on ok=true cases.
func parseRequired(b []byte) (map[string]requiredCase, error) {
	var f struct {
		Comment string `json:"_comment"`
		Cases   []struct {
			ID          *string   `json:"id"`
			OK          *bool     `json:"ok"`
			MustInclude *[]string `json:"mustInclude"`
		} `json:"cases"`
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&f); err != nil {
		return nil, fmt.Errorf("decode: %v", err)
	}
	if dec.More() {
		return nil, fmt.Errorf("trailing data")
	}
	if len(f.Cases) == 0 {
		return nil, fmt.Errorf("no cases")
	}
	out := map[string]requiredCase{}
	for i, c := range f.Cases {
		if c.ID == nil || c.OK == nil || c.MustInclude == nil {
			return nil, fmt.Errorf("case %d: want \"id\", \"ok\" and \"mustInclude\"", i)
		}
		if *c.ID == "" {
			return nil, fmt.Errorf("case %d: empty id", i)
		}
		if _, dup := out[*c.ID]; dup {
			return nil, fmt.Errorf("case %d: duplicate id %s", i, *c.ID)
		}
		seen := map[string]bool{}
		for _, n := range *c.MustInclude {
			if n == "" || seen[n] {
				return nil, fmt.Errorf("%s: empty or repeated name in mustInclude %v", *c.ID, *c.MustInclude)
			}
			seen[n] = true
		}
		if *c.OK && len(*c.MustInclude) > 0 {
			return nil, fmt.Errorf("%s: mustInclude %v on an ok=true case", *c.ID, *c.MustInclude)
		}
		out[*c.ID] = requiredCase{ok: *c.OK, mustInclude: *c.MustInclude}
	}
	return out, nil
}

// loadRequired reads golden-required.json; a missing or malformed file fails
// the test (it is not a generated artifact, so no skip).
func loadRequired(t testing.TB) map[string]requiredCase {
	t.Helper()
	p := requiredGoldenPath(t)
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("golden minimum contract: %v", err)
	}
	req, err := parseRequired(b)
	if err != nil {
		t.Fatalf("%s: %v", p, err)
	}
	return req
}

// TestGoldenRequired: the [H:gate] minimum contract loads, and its parser
// rejects broken files.
func TestGoldenRequired(t *testing.T) {
	req := loadRequired(t)
	t.Logf("%d required golden cases", len(req))
	for name, src := range map[string]string{
		"empty file":          ``,
		"not json":            `{"cases": [`,
		"no cases":            `{"cases": []}`,
		"cases missing":       `{}`,
		"unknown field":       `{"cases": [{"id": "g1", "ok": true, "mustInclude": []}], "extra": 1}`,
		"unknown case field":  `{"cases": [{"id": "g1", "ok": true, "mustInclude": [], "note": "x"}]}`,
		"missing ok":          `{"cases": [{"id": "g1", "mustInclude": []}]}`,
		"missing mustInclude": `{"cases": [{"id": "g1", "ok": false}]}`,
		"missing id":          `{"cases": [{"ok": true, "mustInclude": []}]}`,
		"empty id":            `{"cases": [{"id": "", "ok": true, "mustInclude": []}]}`,
		"duplicate id":        `{"cases": [{"id": "g1", "ok": true, "mustInclude": []}, {"id": "g1", "ok": true, "mustInclude": []}]}`,
		"mustInclude on ok":   `{"cases": [{"id": "g1", "ok": true, "mustInclude": ["post.now"]}]}`,
		"repeated name":       `{"cases": [{"id": "g1", "ok": false, "mustInclude": ["post.now", "post.now"]}]}`,
		"empty name":          `{"cases": [{"id": "g1", "ok": false, "mustInclude": [""]}]}`,
		"trailing data":       `{"cases": [{"id": "g1", "ok": true, "mustInclude": []}]} {}`,
	} {
		if r, err := parseRequired([]byte(src)); err == nil {
			t.Errorf("%s: want error, got %v", name, r)
		}
	}
	r, err := parseRequired([]byte(`{"_comment": "x", "cases": [{"id": "g1", "ok": false, "mustInclude": ["a", "b"]}]}`))
	if err != nil || len(r) != 1 || r["g1"].ok || !slices.Equal(r["g1"].mustInclude, []string{"a", "b"}) {
		t.Errorf("good: %v %v", r, err)
	}
}

type goldenLine struct {
	raw json.RawMessage
	c   spec.Case
	pre json.RawMessage
}

func readLines(t *testing.T, path string) [][]byte {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var out [][]byte
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<24)
	for sc.Scan() {
		if l := bytes.TrimSpace(sc.Bytes()); len(l) > 0 {
			out = append(out, append([]byte{}, l...))
		}
	}
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	return out
}

// expectation is one line of golden.expected.jsonl: {"id","ok"} plus an
// optional "mustInclude": failure names that must all appear (exactly) among
// the oracle's failures for that case (only meaningful with ok=false).
type expectation struct {
	OK          bool
	MustInclude []string
}

func loadGolden(t *testing.T) ([]goldenLine, map[string]expectation, map[string]requiredCase) {
	t.Helper()
	dir := harness.ContractDir(t)
	gp := gpbt.RequireFile(t, filepath.Join(dir, "golden.jsonl"), "contract golden.jsonl", false)
	ep := gpbt.RequireFile(t, filepath.Join(dir, "golden.expected.jsonl"), "contract golden.expected.jsonl", false)
	var golden []goldenLine
	for i, l := range readLines(t, gp) {
		var g goldenLine
		g.raw = l
		if err := json.Unmarshal(l, &g.c); err != nil {
			t.Fatalf("golden.jsonl line %d: %v", i+1, err)
		}
		var parts struct {
			ID  *string         `json:"id"`
			Pre json.RawMessage `json:"pre"`
		}
		json.Unmarshal(l, &parts)
		if parts.ID == nil {
			t.Fatalf("golden.jsonl line %d: no string \"id\"", i+1)
		}
		g.pre = parts.Pre
		golden = append(golden, g)
	}
	var expLines []expectedLine
	for i, l := range readLines(t, ep) {
		var e struct {
			ID          *string  `json:"id"`
			OK          *bool    `json:"ok"`
			MustInclude []string `json:"mustInclude"`
		}
		if err := json.Unmarshal(l, &e); err != nil || e.ID == nil || e.OK == nil {
			t.Fatalf("golden.expected.jsonl line %d: want {\"id\",\"ok\"[,\"mustInclude\"]}: %s (%v)", i+1, l, err)
		}
		expLines = append(expLines, expectedLine{ID: *e.ID, expectation: expectation{OK: *e.OK, MustInclude: e.MustInclude}})
	}
	ids := make([]string, len(golden))
	for i, g := range golden {
		ids[i] = g.c.ID
	}
	expected, errs := checkGoldenIDs(ids, expLines)
	for _, err := range errs {
		t.Error(err)
	}
	required := loadRequired(t)
	for _, err := range checkRequiredGolden(required, expected) {
		t.Error(err)
	}
	return golden, expected, required
}

// expectedLine is one parsed line of golden.expected.jsonl.
type expectedLine struct {
	ID string
	expectation
}

// checkGoldenIDs checks the id sets of golden.jsonl (inputs) and
// golden.expected.jsonl (lines): no duplicates on either side and the same
// set of ids; mustInclude only on ok=false lines. It returns the
// expectations by id.
func checkGoldenIDs(inputs []string, lines []expectedLine) (map[string]expectation, []error) {
	var errs []error
	in := map[string]bool{}
	for i, id := range inputs {
		if in[id] {
			errs = append(errs, fmt.Errorf("golden.jsonl line %d: duplicate id %s", i+1, id))
		}
		in[id] = true
	}
	expected := map[string]expectation{}
	for i, e := range lines {
		if e.OK && len(e.MustInclude) > 0 {
			errs = append(errs, fmt.Errorf("golden.expected.jsonl line %d (%s): mustInclude %v on an ok=true case", i+1, e.ID, e.MustInclude))
		}
		if _, dup := expected[e.ID]; dup {
			errs = append(errs, fmt.Errorf("golden.expected.jsonl line %d: duplicate id %s", i+1, e.ID))
			continue
		}
		expected[e.ID] = e.expectation
	}
	for _, id := range sortedKeys(in) {
		if _, found := expected[id]; !found {
			errs = append(errs, fmt.Errorf("golden case %s has no line in golden.expected.jsonl", id))
		}
	}
	for _, id := range sortedKeys(expected) {
		if !in[id] {
			errs = append(errs, fmt.Errorf("golden.expected.jsonl has %s, which is not a case of golden.jsonl", id))
		}
	}
	return expected, errs
}

// checkRequiredGolden checks the expectations against the minimum contract.
func checkRequiredGolden(required map[string]requiredCase, expected map[string]expectation) []error {
	var errs []error
	for _, id := range sortedKeys(required) {
		d := required[id]
		e, found := expected[id]
		switch {
		case !found:
			errs = append(errs, fmt.Errorf("required golden case %s (DESIGN §5.1.4) missing", id))
		case e.OK != d.ok:
			errs = append(errs, fmt.Errorf("golden.expected.jsonl: %s ok=%v, required %v", id, e.OK, d.ok))
		default:
			if m := missingFailures(e.MustInclude, d.mustInclude); len(m) > 0 {
				errs = append(errs, fmt.Errorf("golden.expected.jsonl: %s mustInclude %v lacks %v (required)", id, e.MustInclude, m))
			}
		}
	}
	return errs
}

func sortedKeys[V any](m map[string]V) []string {
	ks := make([]string, 0, len(m))
	for k := range m {
		ks = append(ks, k)
	}
	slices.Sort(ks)
	return ks
}

func TestGoldenIDChecks(t *testing.T) {
	required := loadRequired(t)
	var ids []string
	var lines []expectedLine
	for _, id := range sortedKeys(required) {
		ids = append(ids, id)
		lines = append(lines, expectedLine{ID: id, expectation: expectation{OK: required[id].ok, MustInclude: required[id].mustInclude}})
	}
	exp, errs := checkGoldenIDs(ids, lines)
	if len(errs) != 0 || len(exp) != len(required) {
		t.Fatalf("design set: %v (%d)", errs, len(exp))
	}
	if errs := checkRequiredGolden(required, exp); len(errs) != 0 {
		t.Fatalf("design set: %v", errs)
	}
	// extra cases are allowed when both sides list them
	if _, errs := checkGoldenIDs(append(slices.Clone(ids), "g17-extra"), append(slices.Clone(lines), expectedLine{ID: "g17-extra"})); len(errs) != 0 {
		t.Errorf("extra case: %v", errs)
	}
	clone := func() map[string]expectation {
		m := map[string]expectation{}
		for k, v := range exp {
			m[k] = v
		}
		return m
	}
	for name, c := range map[string]struct {
		ids   []string
		lines []expectedLine
		want  string
	}{
		"duplicate input":    {append(slices.Clone(ids), ids[0]), lines, "golden.jsonl line 17: duplicate id"},
		"duplicate expected": {ids, append(slices.Clone(lines), lines[3]), "golden.expected.jsonl line 17: duplicate id"},
		"input only":         {append(slices.Clone(ids), "g17-extra"), lines, "g17-extra has no line in golden.expected.jsonl"},
		"expected only":      {ids, append(slices.Clone(lines), expectedLine{ID: "g17-extra"}), "g17-extra, which is not a case of golden.jsonl"},
		"mustInclude on ok":  {ids, append([]expectedLine{{ID: ids[0], expectation: expectation{OK: true, MustInclude: []string{"post.now"}}}}, lines[1:]...), "mustInclude [post.now] on an ok=true case"},
	} {
		_, errs := checkGoldenIDs(c.ids, c.lines)
		if !strings.Contains(fmt.Sprint(errs), c.want) {
			t.Errorf("%s: errors %v, want %q", name, errs, c.want)
		}
	}
	for name, c := range map[string]struct {
		mutate func(map[string]expectation)
		want   string
	}{
		"g12 missing": {func(m map[string]expectation) { delete(m, "g12-reserve-wrong-expiresAt") }, "required golden case g12-reserve-wrong-expiresAt (DESIGN §5.1.4) missing"},
		"g7 flipped":  {func(m map[string]expectation) { m["g7-tick-wrong-now"] = expectation{OK: true} }, "g7-tick-wrong-now ok=true"},
		"g16 mustInclude": {func(m map[string]expectation) {
			m["g16-untouched-account-changed"] = expectation{MustInclude: []string{"post.holds"}}
		}, "g16-untouched-account-changed mustInclude [post.holds] lacks [post.balances]"},
		"g5 one name": {func(m map[string]expectation) {
			m["g5-double-release"] = expectation{MustInclude: []string{"resp.outcome"}}
		}, "g5-double-release mustInclude [resp.outcome] lacks [post.unchanged]"},
		"g9 no mustInclude": {func(m map[string]expectation) { m["g9-pre-not-wf"] = expectation{} }, "g9-pre-not-wf mustInclude [] lacks [pre.wf]"},
	} {
		m := clone()
		c.mutate(m)
		if errs := checkRequiredGolden(required, m); !strings.Contains(fmt.Sprint(errs), c.want) {
			t.Errorf("%s: errors %v, want %q", name, errs, c.want)
		}
	}
}

// TestGolden: golden.jsonl through the oracle matches golden.expected.jsonl;
// the spec.State encoding reproduces every golden pre-state; the
// implementation reproduces resp/post of every case expected to pass.
func TestGolden(t *testing.T) {
	golden, expected, required := loadGolden(t)

	t.Run("encoding", func(t *testing.T) {
		for _, g := range golden {
			var st spec.State
			dec := json.NewDecoder(bytes.NewReader(g.pre))
			dec.DisallowUnknownFields()
			if err := dec.Decode(&st); err != nil {
				t.Errorf("%s: pre does not decode strictly into spec.State: %v", g.c.ID, err)
				continue
			}
			if same, _ := oracle.SameJSON([]byte(spec.MarshalLine(st)), g.pre); !same {
				t.Errorf("%s: spec.State JSON %s != golden pre %s", g.c.ID, spec.MarshalLine(st), g.pre)
			}
			// through the implementation: Restore + Snapshot + FromSnapshot
			snap, err := spec.ToSnapshot(st)
			if err != nil {
				t.Errorf("%s: %v", g.c.ID, err)
				continue
			}
			svc, err := ledger.Restore(snap, &ledger.ManualClock{T: st.Now})
			if err != nil {
				t.Errorf("%s: %v", g.c.ID, err)
				continue
			}
			got := spec.MarshalLine(spec.FromSnapshot(svc.Snapshot()))
			if same, _ := oracle.SameJSON([]byte(got), g.pre); !same {
				t.Errorf("%s: FromSnapshot(Restore(pre)) %s != golden pre %s", g.c.ID, got, g.pre)
			}
		}
	})

	t.Run("implementation", func(t *testing.T) {
		for _, g := range golden {
			if !expected[g.c.ID].OK {
				continue
			}
			resp, post, err := harness.Exec(g.c.Pre, g.c.Op)
			if err != nil {
				t.Errorf("%s: %v", g.c.ID, err)
				continue
			}
			if resp.String() != g.c.Resp.String() {
				t.Errorf("%s: resp golden %s, go %s", g.c.ID, g.c.Resp, resp)
			}
			if d := spec.Diff(g.c.Post.Canonical(), post, "golden", "go"); d != "" {
				t.Errorf("%s: post differs:\n%s", g.c.ID, d)
			}
		}
	})

	t.Run("oracle", func(t *testing.T) {
		cl := harness.Oracle(t)
		in := make([]any, len(golden))
		for i, g := range golden {
			in[i] = g.raw
		}
		res, err := cl.Check(harness.Context(t), in)
		if err != nil {
			t.Fatal(err)
		}
		if err := harness.CountError(len(expected), len(in), len(res)); err != nil {
			t.Fatal(err)
		}
		for i, r := range res {
			id := golden[i].c.ID
			if r.OK != expected[id].OK {
				t.Errorf("%s: oracle ok=%v (failures %v), expected %v", id, r.OK, r.Failures, expected[id].OK)
			}
			if missing := missingFailures(r.Failures, expected[id].MustInclude); len(missing) > 0 {
				t.Errorf("%s: failures %v lack mustInclude %v", id, r.Failures, missing)
			}
			for _, want := range required[id].mustInclude {
				hit := false
				for _, f := range r.Failures {
					if strings.HasPrefix(f, want) { // Lean may refine names but keeps the prefix (§5.1.2)
						hit = true
					}
				}
				if !hit {
					t.Errorf("%s: failures %v should include %q", id, r.Failures, want)
				}
			}
			if !r.OK && len(r.Failures) == 0 {
				t.Errorf("%s: failing result without failure names", id)
			}
		}
	})
}

// missingFailures returns the names of want that are not (exactly) in got.
func missingFailures(got, want []string) []string {
	var out []string
	for _, w := range want {
		if !slices.Contains(got, w) {
			out = append(out, w)
		}
	}
	return out
}

func TestMissingFailures(t *testing.T) {
	got := []string{"resp.outcome", "post.balances"}
	if m := missingFailures(got, []string{"resp.outcome"}); len(m) != 0 {
		t.Errorf("m = %v", m)
	}
	if m := missingFailures(got, []string{"post.holds", "resp.outcome", "post"}); !slices.Equal(m, []string{"post.holds", "post"}) {
		t.Errorf("m = %v", m)
	}
	if m := missingFailures(nil, nil); len(m) != 0 {
		t.Errorf("m = %v", m)
	}
}
