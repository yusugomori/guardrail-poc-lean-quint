#!/usr/bin/env bash
# test-lean-forbidden.sh — regression tests for the lexical guard lean-forbidden.sh.  [H:gate]
#
# Each case is one Lean file in its own package directory under a temp dir. "ok" cases must pass,
# "bad" cases must fail with a report line containing the given text. No Lean build is involved.
# Usage: lib/scripts/test-lean-forbidden.sh        (exit 0 = all cases behave as expected)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GUARD="${LEAN_FORBIDDEN:-$HERE/lean-forbidden.sh}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/lean-forbidden-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0; n=0
# case NAME ok|bad EXPECTED_SUBSTRING  (file content on stdin)
case_() {
  local name="$1" want="$2" needle="${3:-}" dir out rc
  n=$((n + 1)); dir="$TMP/$n"; mkdir -p "$dir"
  cat >"$dir/A.lean"
  set +e; out=$(GUARDRAIL_LEAN_META_FILES="" "$GUARD" "$dir" 2>&1); rc=$?; set -e
  if [ "$want" = ok ] && [ "$rc" -eq 0 ]; then pass=$((pass + 1)); return; fi
  if [ "$want" = bad ] && [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF -- "$needle"; then pass=$((pass + 1)); return; fi
  fail=$((fail + 1))
  echo "FAIL: $name (want $want${needle:+ with \"$needle\"}, exit $rc)"; printf '%s\n' "$out" | sed 's/^/    /'
}

# ---- benign inputs (must pass) -----------------------------------------------------------------
case_ raw-backslash ok <<'EOF'
def path : String := r"C:\dir\"
def q : String := r#"he said "hi" \"#
def qq : String := r##"a "# b"##
def noeval : String := r"#eval sorry"
EOF
case_ escapes ok <<'EOF'
def e : String := "a\"b\\c\n\t\r\x41\u00e9 \' -- not a comment /- nor this"
def gap : String := "line one \
  continues"
EOF
case_ char-literals ok <<'EOF'
def cs : List Char := ['a', '\'', '"', '\\', '\n', '\x41', '\u0041', 'α', '{', '-']
EOF
case_ identifiers ok <<'EOF'
theorem t (h : 1 = 1 ∧ 2 = 2) (h' : True) (x₁' : Nat) : True := by
  have h₁' := h.1.symm
  exact h'
def «weird"name» : Nat := 1_000 + 0xff + 0b1_0
def sci : Float := 1.5e3 + 2.0
EOF
case_ interpolation ok <<'EOF'
def greet (x : Nat) : String := s!"x = {x}, inner = {"str with } brace"}, set = { {x} }"
def plain : String := "{\"id\":1}"
EOF
case_ comments ok <<'EOF'
-- sorry, #eval, axiom in a comment
/- block /- nested sorry -/ still comment #eval -/
/-- doc: native_decide -/
def a : Nat := 1 /- trailing -/ -- end
EOF

# ---- forbidden constructs hidden behind literals (must fail) ------------------------------------
case_ raw-hides-eval bad '#eval' <<'EOF'
def z : String := r"\" #eval IO.println "pwned"
EOF
case_ rawhash-hides-sorry bad 'sorry' <<'EOF'
def z : String := r#"\"# ++ toString (sorry : Nat) ++ "x"
EOF
case_ raw-unterminated bad 'unterminated raw string' <<'EOF'
def z : String := r##"abc"#
EOF
case_ string-unterminated bad 'unterminated string' <<'EOF'
def z : String := "abc
EOF
case_ comment-unterminated bad 'unterminated comment' <<'EOF'
/- open /- nested -/
#eval IO.println 1
EOF
case_ invalid-escape bad 'invalid escape' <<'EOF'
def q := "\q #eval IO.println 1"
EOF
case_ bad-hex-escape bad 'hexadecimal escape' <<'EOF'
def q := "\xZ #eval IO.println 1"
EOF
case_ hole-recovery bad '#eval' <<'EOF'
def a := s!"{ ) } #eval IO.println 1 "
EOF
case_ hole-recovery-flip bad '#eval' <<'EOF'
def a := s!"{ ) }" ++ "#eval IO.println 1 --"
EOF
case_ doc-comment-slash bad '#eval' <<'EOF'
/--/ " -/ #eval IO.println 1 "
EOF
case_ symbol-dashdash bad 'right after a symbol' <<'EOF'
def f := do let x <-- "
#eval IO.println 1 -- "
  pure x
EOF
case_ number-char-quote bad '#eval' <<'EOF'
def f := g 2'"' #eval IO.println 1 '"'
EOF
case_ escaped-ident-quote bad 'sorry' <<'EOF'
def «x"» := 1
theorem t : False := sorry
def «"» := 2
EOF
case_ name-literal-raw bad 'name literal or raw string' <<'EOF'
def n := `r"x"
EOF
case_ panic-brace bad 'may be interpolated' <<'EOF'
def f : Nat := panic! "{" #eval IO.println 1 "}"
EOF
case_ char-unterminated bad 'character literal' <<'EOF'
def c := 'ab'
EOF
case_ double-quote-char bad "''" <<'EOF'
def c := ''
EOF
# (process substitution, not a pipe: case_ must run in this shell so that the counters update)
case_ carriage-return bad 'carriage return' < <(printf 'def a := 1\r\n#eval 1\r\n')
case_ cr-in-string bad 'carriage return' < <(printf 'def a := "x\ry"\n')
case_ cr-in-comment bad 'carriage return' < <(printf -- '-- a\rb\ndef a := 1\n')
case_ bad-utf8-in-string bad 'invalid UTF-8' < <(printf 'def a := "\377"\n')
case_ bad-utf8-in-comment bad 'invalid UTF-8' < <(printf '/- \300\257 -/\ndef a := 1\n')

# ---- interpolation: well-formed holes do not flip later strings; holes that may not parse do ----
case_ interp-then-plain-string ok <<'EOF'
def msg (n : Nat) : String := s!"{n} items"
def txt := "syntax"
def txt2 := "macro #eval run_cmd"
def m3 (xs : Array String) (e : String) : String :=
  s!"{(xs.map id).size} / {xs[0]!} / {e.length} / {(String.join [e, "x"]).length} / {`foo}"
def txt3 := "initialize"
EOF
case_ keyword-hole-recovery bad '#eval' <<'EOF'
def a (n : Nat) := s!"{fun}" ++ "#eval IO.println 1 --"
EOF
case_ token-prefix-hole-recovery bad '#eval' <<'EOF'
def a (n : Nat) := s!"{time(n)}" ++ "#eval IO.println 1 --"
EOF
case_ prime-tokens ok <<'EOF'
theorem t (xs : List Nat) (h : 0 < xs.length) : xs[0]'h = xs[0]'h := rfl
def p : Type := Nat ×' Nat
EOF
case_ prime-token-quote bad '#eval' <<'EOF'
def f := xs[0]'"' #eval IO.println 1 '"'
EOF
# many interpolations, safe and unsafe (alternative views): the guard must stay linear
gen_holes() { local i; for i in $(seq 1 3000); do echo "def m$i (n : Nat) : String := s!\"{n} a {n + 1} b {( n )}\" ++ \"x\" -- c"; done; }
t0=$(date +%s)
case_ many-holes ok < <(gen_holes)
t1=$(date +%s)
if [ $((t1 - t0)) -gt 10 ]; then fail=$((fail + 1)); echo "FAIL: many-holes took $((t1 - t0))s"; fi
case_ plain-sorry bad 'sorry' <<'EOF'
theorem t : False := sorry
EOF

echo "test-lean-forbidden: $pass/$n passed"
[ "$fail" -eq 0 ]
