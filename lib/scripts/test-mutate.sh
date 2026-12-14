#!/usr/bin/env bash
# test-mutate.sh — regression tests for mutate.sh on a tiny fake repository.  [H:gate]
#
# The fake repo has its own Makefile whose targets stand in for the real gates (no Lean / Go /
# Quint build is involved). Checked: the lexical guard runs first and stops the run; a red baseline
# stops the run before the remaining gates; MUTATE_WORK is a parent dir and is kept; baseline and
# mutants run in the same directory with the same seed; a timeout and a non-compiling mutant are
# INVALID (not killed); killed / survived are classified as before; `expect` (a kill needs a match,
# else INVALID wrong reason); inner timeouts are INVALID; multi-edit mutants (`edits`, `create`:
# created files are visible to the gate and removed afterwards; the legacy form still works);
# leftover processes of a gate are killed; SIGTERM to the runner stops the running gate;
# MUTATE_LEXICAL cannot be changed.
# Usage: lib/scripts/test-mutate.sh   (exit 0 = all as expected)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MUTATE="$HERE/mutate.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/mutate-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }

# fake repo: src.txt holds flags read by the gates
mkrepo() { # dir lexical_ok(0/1)
  local d="$1"
  mkdir -p "$d"
  printf 'value=good\nlexical=%s\n' "$2" >"$d/src.txt"
  cat >"$d/Makefile" <<'EOF'
SHELL := /bin/bash
GUARDRAIL_SEED ?= unset
lean-audit:
	@echo "$(CURDIR) $(GUARDRAIL_SEED)" >>$(TRACE)/lexical
	@grep -q '^lexical=1' src.txt || { echo "x.lean:1: forbidden `sorry`"; exit 1; }
gate-a:
	@echo "$(CURDIR) $(GUARDRAIL_SEED)" >>$(TRACE)/gate-a
	@grep -q '^value=good' src.txt || { echo "--- FAIL: TestValue"; exit 1; }
gate-b:
	@echo "$(CURDIR) $(GUARDRAIL_SEED)" >>$(TRACE)/gate-b
	@grep -q '^b=red' src.txt && { echo "b is red"; exit 1; } || true
gate-slow:
	@grep -q '^value=slow' src.txt && sleep 30 || true
gate-nocompile:
	@grep -q '^value=broken' src.txt && { echo "go-gate: build failed: example.com/x"; exit 1; } || true
gate-inner:
	@grep -q '^value=hang' src.txt && { echo "panic: test timed out after 10m0s"; exit 1; } || true
gate-new:
	@if [ -f extra/new.txt ]; then cat extra/new.txt; grep -q '^bad' extra/new.txt && { echo "--- FAIL: TestNewFile"; exit 1; }; fi; true
gate-orphan:
	@( sleep $(ORPHAN) >/dev/null 2>&1 & ) ; grep -q '^value=good' src.txt || { echo "--- FAIL: TestOrphan"; exit 1; }
gate-hang:
	@touch $(TRACE)/hang-started; grep -q '^value=hang' src.txt && sleep $(ORPHAN) || true
EOF
}
run() { # repo mutants.json -> rc; output in $TMP/out
  local repo="$1" m="$2" rc
  set +e
  ( cd "$repo" && MUTATE_ROOT="$repo" MUTATE_OUT="$repo/out" MUTATE_WORK="$TMP/work" MUTATE_TIMEOUT=6 \
      MUTATE_MAKE="make TRACE=$TMP/trace ORPHAN=$ORPHAN" "$MUTATE" "$m" ) >"$TMP/out" 2>&1
  rc=$?
  set -e
  return $rc
}
ORPHAN=$((31000 + $$ % 900))   # a recognisable `sleep N` for the process checks
alive() { pgrep -f "sleep $ORPHAN\$" >/dev/null 2>&1; }
mut() { printf '{"id":"%s","file":"src.txt","find":"%s","replace":"%s","gate":"%s"}' "$1" "$2" "$3" "$4"; }

mkdir -p "$TMP/work" "$TMP/trace"
echo keep >"$TMP/work/sentinel"

# 1. normal run: killed + survived, same dir and seed for baseline and mutants, work dir kept
R1="$TMP/r1"; mkrepo "$R1" 1
printf '[%s,%s]' "$(mut kill value=good value=bad gate-a)" "$(mut surv lexical=1 'lexical=1\\nx=1' gate-a)" >"$R1/m.json"
rm -f "$TMP"/trace/*
if run "$R1" "$R1/m.json"; then bad "run 1 should fail (a survivor)"; else ok; fi
grep -Eq '^kill +gate-a +killed .*TestValue' "$R1/out/report.txt" && ok || bad "kill not reported as killed"
grep -Eq '^surv +gate-a +SURVIVED' "$R1/out/report.txt" && ok || bad "surv not reported as SURVIVED"
[ -f "$TMP/work/sentinel" ] && ok || bad "MUTATE_WORK content was deleted"
[ "$(ls "$TMP/work" | grep -c guardrail-mutate)" -eq 0 ] && ok || bad "the run's own work dir was not removed"
[ "$(sort -u "$TMP/trace/gate-a" | wc -l | tr -d ' ')" -eq 1 ] && ok || bad "baseline and mutants ran in different dirs/seeds: $(sort -u "$TMP/trace/gate-a")"
grep -q ' 42$' "$TMP/trace/gate-a" && ok || bad "seed is not 42: $(head -1 "$TMP/trace/gate-a")"
head -1 "$TMP/trace/lexical" >/dev/null 2>&1 && ok || bad "lexical guard did not run"

# 2. lexical guard red: stop before any baseline gate runs
R2="$TMP/r2"; mkrepo "$R2" 0
printf '[%s]' "$(mut kill value=good value=bad gate-a)" >"$R2/m.json"
rm -f "$TMP"/trace/*
if run "$R2" "$R2/m.json"; then bad "run 2 should fail"; else ok; fi
[ ! -e "$TMP/trace/gate-a" ] && ok || bad "a gate ran after the lexical guard failed"
grep -q 'lexical guard rejects' "$R2/out/report.txt" && ok || bad "lexical failure not in report"

# 3. red baseline: stop at the first red gate (gate-a sorts before gate-b... make gate-b red first)
R3="$TMP/r3"; mkrepo "$R3" 1; echo 'b=red' >>"$R3/src.txt"
printf '[%s,%s]' "$(mut m1 value=good value=bad gate-b)" "$(mut m2 value=good value=bad gate-slow)" >"$R3/m.json"
rm -f "$TMP"/trace/*
if run "$R3" "$R3/m.json"; then bad "run 3 should fail"; else ok; fi
grep -q 'remaining gates not run' "$TMP/out" && ok || bad "red baseline did not stop the run"
grep -q 'baseline  make gate-slow' "$R3/out/report.txt" && bad "gate after the red baseline still ran" || ok

# 4. timeout and non-compiling mutants are INVALID (MUTATE_TIMEOUT=6 leaves room for a loaded machine)
R4="$TMP/r4"; mkrepo "$R4" 1
printf '[%s,%s]' "$(mut slow value=good value=slow gate-slow)" "$(mut broken value=good value=broken gate-nocompile)" >"$R4/m.json"
if run "$R4" "$R4/m.json"; then bad "run 4 should fail (invalid mutants)"; else ok; fi
grep -Eq '^slow +gate-slow +INVALID .*timeout' "$R4/out/report.txt" && ok || bad "timeout not INVALID"
grep -Eq '^broken +gate-nocompile +INVALID .*does not compile' "$R4/out/report.txt" && ok || bad "build failure not INVALID"
grep -q '2 invalid' "$R4/out/report.txt" && ok || bad "summary does not count invalid"

# 5. expect: a kill needs a match; a failure for another reason is INVALID; inner timeout INVALID
R5="$TMP/r5"; mkrepo "$R5" 1
mx() { printf '{"id":"%s","file":"src.txt","find":"%s","replace":"%s","gate":"%s","expect":"%s"}' "$1" "$2" "$3" "$4" "$5"; }
printf '[%s,%s,%s]' "$(mx right value=good value=bad gate-a 'FAIL: TestValue$')" \
  "$(mx wrong value=good value=bad gate-a 'TestSomethingElse')" "$(mut hang value=good value=hang gate-inner)" >"$R5/m.json"
if run "$R5" "$R5/m.json"; then bad "run 5 should fail"; else ok; fi
grep -Eq '^right +gate-a +killed' "$R5/out/report.txt" && ok || bad "expect match not killed"
grep -Eq '^wrong +gate-a +INVALID .*wrong reason' "$R5/out/report.txt" && ok || bad "expect mismatch not INVALID"
grep -Eq '^hang +gate-inner +INVALID .*inner timeout' "$R5/out/report.txt" && ok || bad "inner timeout not INVALID"
printf '[%s]' "$(mx badre value=good value=bad gate-a '(')" >"$R5/m2.json"
run "$R5" "$R5/m2.json" && bad "invalid expect regex accepted" || { [ $? -eq 2 ] && ok || bad "invalid expect regex: want exit 2"; }

# 6. multi-edit mutants: create + edits on two files; created files removed; legacy form unchanged
R6="$TMP/r6"; mkrepo "$R6" 1; printf 'x=1\n' >"$R6/other.txt"
cat >"$R6/m.json" <<'EOF'
[{"id":"multi","gate":"gate-new","expect":"TestNewFile",
  "edits":[{"file":"extra/new.txt","create":"bad line\n"},
           {"file":"extra/new.txt","find":"line","replace":"line edited"},
           {"file":"other.txt","find":"x=1","replace":"x=2"}]},
 {"id":"after","gate":"gate-new","gating":false,"edits":[{"file":"src.txt","find":"value=good","replace":"value=other"}]},
 {"id":"legacy","file":"src.txt","find":"value=good","replace":"value=bad","gate":"gate-a","expect":"TestValue"}]
EOF
if run "$R6" "$R6/m.json"; then ok; else bad "run 6 should pass"; fi
grep -Eq '^multi +gate-new +killed' "$R6/out/report.txt" && ok || bad "multi-edit mutant not killed"
grep -q '^bad line edited' "$R6/out/logs/multi.log" && ok || bad "edits were not applied in order to the created file"
grep -q 'bad line' "$R6/out/logs/after.log" && bad "created file leaked into the next mutant" || ok
grep -Eq '^legacy +gate-a +killed' "$R6/out/report.txt" && ok || bad "legacy single-edit form broken"
[ ! -e "$R6/extra" ] && grep -q '^x=1$' "$R6/other.txt" && ok || bad "real tree changed by a multi-edit mutant"
mkdir -p "$R6/extra"; echo exists >"$R6/extra/new.txt"
if run "$R6" "$R6/m.json"; then bad "create of an existing file not stale"; else
  grep -q 'STALE  multi: file to create already exists' "$TMP/out" && ok || bad "create of an existing file: wrong message"; fi
rm -r "$R6/extra"
printf '[{"id":"mix","file":"src.txt","find":"a","replace":"b","gate":"gate-a","edits":[{"file":"src.txt","create":""}]}]' >"$R6/m2.json"
run "$R6" "$R6/m2.json" && bad "file + edits accepted" || { [ $? -eq 2 ] && ok || bad "file + edits: want exit 2"; }
printf '[{"id":"esc","gate":"gate-a","edits":[{"file":"../x","create":""}]}]' >"$R6/m3.json"
run "$R6" "$R6/m3.json" && bad "path with .. accepted" || { [ $? -eq 2 ] && ok || bad "path with ..: want exit 2"; }

# 7. leftover processes of a gate are killed before the next run
R7="$TMP/r7"; mkrepo "$R7" 1
printf '[%s]' "$(mut orphan value=good value=bad gate-orphan)" >"$R7/m.json"
if run "$R7" "$R7/m.json"; then ok; else bad "run 7 should pass"; fi
alive && bad "a process left by a gate survived the run" || ok

# 8. SIGTERM to the runner stops the running gate (and its children) and exits 130
R8="$TMP/r8"; mkrepo "$R8" 1
printf '[%s]' "$(mut hang value=good value=hang gate-hang)" >"$R8/m.json"
rm -f "$TMP"/trace/*
( cd "$R8" && MUTATE_ROOT="$R8" MUTATE_OUT="$R8/out" MUTATE_WORK="$TMP/work" MUTATE_TIMEOUT=300 \
    MUTATE_MAKE="make TRACE=$TMP/trace ORPHAN=$ORPHAN" exec "$MUTATE" "$R8/m.json" ) >"$TMP/out8" 2>&1 &
mpid=$!
for _ in $(seq 1 100); do alive && break; sleep 0.2; done
if alive; then
  kill -TERM "$mpid"
  set +e; wait "$mpid"; rc8=$?; set -e
  [ "$rc8" -eq 130 ] && ok || bad "interrupted runner: want exit 130, got $rc8"
  alive && bad "the running gate survived SIGTERM to the runner" || ok
  [ "$(ls "$TMP/work" | grep -c guardrail-mutate)" -eq 0 ] && ok || bad "work dir not removed after SIGTERM"
else
  bad "the hanging gate did not start"; kill -TERM "$mpid" 2>/dev/null || true; wait "$mpid" 2>/dev/null || true
fi
pkill -f "sleep $ORPHAN\$" 2>/dev/null || true

# 9. the lexical guard target is fixed
( cd "$R1" && MUTATE_LEXICAL=gate-b MUTATE_ROOT="$R1" MUTATE_OUT="$R1/out" MUTATE_WORK="$TMP/work" "$MUTATE" "$R1/m.json" ) >/dev/null 2>&1 \
  && bad "MUTATE_LEXICAL override accepted" || { [ $? -eq 2 ] && ok || bad "MUTATE_LEXICAL override: want exit 2"; }


echo "test-mutate: $pass/$((pass + fail)) checks passed"
[ "$fail" -eq 0 ] || { echo "--- last mutate output:"; sed 's/^/    /' "$TMP/out"; exit 1; }
