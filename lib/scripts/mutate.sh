#!/usr/bin/env bash
# mutate.sh MUTANTS_JSON
#
# Mutation check (DESIGN §5.4.3, §7.5). App-agnostic: everything about the app is in MUTANTS_JSON,
# a JSON array of mutants, each either a single replacement
#   {"id": "...", "file": "<path relative to the repo root>", "find": "...", "replace": "...",
#    "gate": "<make target(s), space separated>", "expect": "<ERE>", "why": "...", "gating": true}
# or a list of edits applied in order (`file` / `find` / `replace` then must not be given):
#   {"id": "...", "edits": [{"file": "...", "find": "...", "replace": "..."},
#                           {"file": "<new file>", "create": "<content>"}, ...], "gate": "...", ...}
# A `create` edit makes a file that must not exist in the repo (it is removed again afterwards);
# later edits may edit files made by earlier ones. Paths are relative, without `.`/`..` parts.
# `gating` is optional (default true; a non-gating mutant is run and reported but its survival does
# not fail the check). `expect` is optional: an extended regular expression (grep -E) that the
# gate's output must match for the failure to count as a kill, i.e. the check that is meant to
# catch the bug (a test name, an audit message). A failure without that match is INVALID
# ("wrong reason"), so a mutant cannot pass by breaking something unrelated.
#
# Procedure
#   1. Stale check (scratch copies, the real tree is only read): every mutant's edits are applied
#      in order; every `find` must occur exactly once in its file at that point (literal string,
#      may span lines), every `create` path must not exist. Any stale mutant fails the run before
#      anything is executed.
#   2. A pristine copy of the repo is made with rsync (excluding build/, .git/, node_modules/ and
#      _apalache-out/; node_modules is symlinked; `.lake/` IS copied so Lean builds are
#      incremental) and synced to the working copy.
#   3. Lexical guard first: `make lean-audit` (the build-free lean-forbidden.sh; fixed, not
#      configurable) runs on the unmutated working copy, whatever gates the mutants use. If it
#      fails the run stops at once, before any gate builds (and so elaborates) unchecked sources.
#   4. Baseline: every distinct gate runs on the unmutated working copy and must pass, otherwise a
#      kill would be meaningless (e.g. a missing artifact would "kill" every mutant). The first red
#      (or timed-out) baseline stops the run; the remaining gates are not run. The warmed working
#      copy (generated traces, Lean build outputs) then becomes the pristine copy.
#   5. For each mutant: the working copy is re-synced from the pristine copy, the mutant's files
#      are restored explicitly (and created files removed), the edits are applied, and
#      `make <gate>` is run there with GUARDRAIL_STRICT=1. Baseline and mutants run in the SAME
#      directory with the SAME seed (GUARDRAIL_SEED=$MUTATE_SEED on the make command line), so a
#      difference in the result can only come from the mutation. Results:
#        killed    the gate failed (and its output matches `expect`, if given);
#        SURVIVED  the gate passed;
#        INVALID   no verdict on the bug: the gate timed out ($MUTATE_TIMEOUT); the mutant does not
#                  compile (`go-gate: build failed`, `quint: typecheck failed`); make / a tool did
#                  not start; an inner timeout (`panic: test timed out`, `context deadline
#                  exceeded`, a Quint timeout) when the output does not match `expect`; or the
#                  gate failed without matching `expect` (wrong reason). An invalid mutant fails
#                  the run like a survivor.
#      (Lean gates are different: a proof that no longer compiles IS the expected kill.)
#      Every gate runs in its own process group. When it ends (or times out) the whole group is
#      killed and the runner waits until no process of it is left; if one survives SIGKILL the run
#      aborts. SIGINT / SIGTERM / SIGHUP to the runner kill the running gate's group as well.
#   6. A table is written to $MUTATE_OUT/report.txt (default build/mutation/report.txt), one log
#      per mutant to $MUTATE_OUT/logs/<id>.log. Exit 1 if any gating mutant survived or is invalid,
#      any anchor is stale, or the lexical guard / a baseline gate is red.
# The real tree is never written to except $MUTATE_OUT; the target files' checksums (and the
# absence of the files to create) are compared before and after the run as a self-check.
#
# Environment:
#   MUTATE_ROOT      repo root (default: `git rev-parse --show-toplevel`, else $PWD)
#   MUTATE_OUT       output dir (default: $MUTATE_ROOT/build/mutation)
#   MUTATE_WORK      PARENT directory for the scratch copies (default: $TMPDIR or /tmp; must be
#                    outside the repo). A fresh `mktemp -d` directory is created inside it and only
#                    that directory is removed at exit (unless MUTATE_KEEP_WORK=1).
#   MUTATE_SEED      GUARDRAIL_SEED for every gate run, baseline included (default: 42)
#   MUTATE_TIMEOUT   seconds per mutant gate run (default: 1200); MUTATE_BASELINE_TIMEOUT for the
#                    lexical guard and the baselines (default: 3600, a cold Lean build)
#   MUTATE_ONLY      comma-separated mutant ids to run (default: all; the stale check is always
#                    done for all)
#   MUTATE_MAKE      make command (default: make)
#   MUTATE_EXCLUDE   extra rsync exclude patterns, space separated (e.g. "/docs/ *.tmp")
# Requires: bash (3.2+), rsync, jq, cksum, make.
# Exit codes: 0 = all gating mutants killed, 1 = survived / invalid / stale / baseline red /
# a gate process could not be stopped, 2 = usage, 130 = interrupted.
set -euo pipefail

usage() { echo "usage: $0 MUTANTS_JSON" >&2; exit 2; }
[ "$#" -eq 1 ] || usage
for tool in rsync jq cksum; do
  command -v "$tool" >/dev/null 2>&1 || { echo "mutate: required tool not found: $tool" >&2; exit 2; }
done

ROOT="${MUTATE_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
ROOT=$(cd "$ROOT" && pwd -P)
case "$1" in /*) MUTANTS="$1" ;; *) MUTANTS="$PWD/$1" ;; esac
[ -f "$MUTANTS" ] || { echo "mutate: not found: $1" >&2; exit 2; }
OUT="${MUTATE_OUT:-$ROOT/build/mutation}"
MAKE_CMD="${MUTATE_MAKE:-make}"
ONLY="${MUTATE_ONLY:-}"
SEED="${MUTATE_SEED:-42}"
TIMEOUT="${MUTATE_TIMEOUT:-1200}"
BASE_TIMEOUT="${MUTATE_BASELINE_TIMEOUT:-3600}"
# The lexical guard is part of the method (DESIGN §11.4), not a setting.
LEXICAL=lean-audit
if [ -n "${MUTATE_LEXICAL:-}" ] && [ "$MUTATE_LEXICAL" != "$LEXICAL" ]; then
  echo "mutate: MUTATE_LEXICAL is not configurable (the lexical guard is always 'make $LEXICAL')" >&2; exit 2
fi
for v in "$SEED" "$TIMEOUT" "$BASE_TIMEOUT"; do
  case "$v" in ''|*[!0-9]*) echo "mutate: MUTATE_SEED / MUTATE_TIMEOUT / MUTATE_BASELINE_TIMEOUT must be decimal integers" >&2; exit 2 ;; esac
done

jq -e '
  def relpath: type == "string" and length > 0 and (startswith("/") | not) and (test("[\n\r\t]") | not)
               and (split("/") | all(. != "" and . != "." and . != ".."));
  def replace_edit: (.file | relpath) and (.find | type) == "string" and (.find | length) > 0
                    and (.replace | type) == "string" and .find != .replace and (has("create") | not);
  def create_edit: (.file | relpath) and (.create | type) == "string"
                   and (has("find") | not) and (has("replace") | not);
  type == "array" and length > 0 and all(.[];
    type == "object"
    and (.id | type) == "string" and (.id | test("^[A-Za-z0-9_.-]+$"))
    and (.gate | type) == "string" and (.gate | length) > 0
    and ((has("gating") | not) or (.gating | type) == "boolean")
    and ((has("expect") | not) or ((.expect | type) == "string" and (.expect | length) > 0))
    and (if has("edits")
         then ((has("file") or has("find") or has("replace") or has("create")) | not)
              and (.edits | type) == "array" and (.edits | length) > 0
              and all(.edits[]; type == "object" and (replace_edit or create_edit))
         else replace_edit end))
  and ([.[].id] | length == (unique | length))' "$MUTANTS" >/dev/null \
  || { echo "mutate: $1: expected a non-empty array of mutants {id, gate, file/find/replace | edits:[{file,find,replace}|{file,create}], expect?, gating?} with unique ids [A-Za-z0-9_.-]+, find != replace, relative paths" >&2; exit 2; }
bad_re=$(jq -r '.[] | select(has("expect")) | .id + "\t" + .expect' "$MUTANTS" | while IFS=$'\t' read -r mid re; do
  set +e; grep -E -q -- "$re" </dev/null 2>/dev/null; st=$?; set -e
  [ "$st" -le 1 ] || printf '%s ' "$mid"
done)
[ -z "$bad_re" ] || { echo "mutate: $1: invalid \`expect\` regular expression in: $bad_re" >&2; exit 2; }

mkdir -p "$OUT/logs"
rm -f "$OUT"/logs/*.log
REPORT="$OUT/report.txt"
N=$(jq length "$MUTANTS")
field() { jq -r --argjson i "$1" ".[\$i].$2 // empty" "$MUTANTS"; }
EDITS='(.edits // [{file, find, replace}])'
nedits() { jq -r --argjson i "$1" ".[\$i] | $EDITS | length" "$MUTANTS"; }
mfiles() { jq -r --argjson i "$1" ".[\$i] | $EDITS | map(.file) | unique | .[]" "$MUTANTS"; }
mcreated() { jq -r --argjson i "$1" ".[\$i] | $EDITS | map(select(has(\"create\")) | .file) | unique | .[]" "$MUTANTS"; }
describe() { # i -> human-readable list of the edits (for the log header)
  jq -r --argjson i "$1" ".[\$i] | $EDITS | .[] | if has(\"create\") then \"# create \\(.file)\\n\" + (.create | split(\"\\n\") | map(\"# + \" + .) | join(\"\\n\"))
        else \"# edit \\(.file)\\n# - \\(.find)\\n# + \\(.replace)\" end" "$MUTANTS"
}
# apply_edit i k dir: apply edit k of mutant i in the tree at dir. 0 = applied; 3 = stale (reason
# on stdout). File contents go through jq --rawfile / -j, so bytes and trailing newlines are kept.
apply_edit() {
  local i="$1" k="$2" dir="$3" kind f n
  IFS=$'\t' read -r kind f < <(jq -r --argjson i "$i" --argjson k "$k" \
    ".[\$i] | $EDITS | .[\$k] | (if has(\"create\") then \"create\" else \"find\" end) + \"\\t\" + .file" "$MUTANTS")
  if [ "$kind" = create ]; then
    if [ -e "$dir/$f" ] || [ -L "$dir/$f" ]; then echo "file to create already exists: $f"; return 3; fi
    mkdir -p "$(dirname "$dir/$f")"
    jq -j --argjson i "$i" --argjson k "$k" ".[\$i] | $EDITS | .[\$k].create" "$MUTANTS" >"$dir/$f"
    return 0
  fi
  if [ ! -f "$dir/$f" ]; then echo "file not found: $f"; return 3; fi
  n=$(jq -r --rawfile src "$dir/$f" --argjson i "$i" --argjson k "$k" \
        ".[\$i] | $EDITS | .[\$k] as \$e | \$src | split(\$e.find) | length - 1" "$MUTANTS")
  if [ "$n" -ne 1 ]; then echo "find occurs $n times in $f (must be exactly 1)"; return 3; fi
  jq -j --rawfile src "$dir/$f" --argjson i "$i" --argjson k "$k" \
    ".[\$i] | $EDITS | .[\$k] as \$e | \$src | split(\$e.find) | join(\$e.replace)" "$MUTANTS" >"$dir/$f.mutant"
  cat "$dir/$f.mutant" >"$dir/$f"   # keep the file mode
  rm -f "${dir:?}/${f:?}.mutant"
}
apply_mutant() { # i dir -> 0, or 3 with the reason on stdout
  local i="$1" dir="$2" k=0 n
  n=$(nedits "$i")
  while [ "$k" -lt "$n" ]; do
    apply_edit "$i" "$k" "$dir" || return 3
    k=$((k + 1))
  done
}

started=$(date +%s)
{
  echo "mutation report  $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "mutants: ${MUTANTS#"$ROOT"/}   root: $ROOT"
  [ -z "$ONLY" ] || echo "MUTATE_ONLY=$ONLY (partial run)"
  echo
} >"$REPORT"

# ---- work dir (MUTATE_WORK is a parent directory: we create our own directory inside it) -------
PARENT="${MUTATE_WORK:-${TMPDIR:-/tmp}}"
mkdir -p "$PARENT"
PARENT=$(cd "$PARENT" && pwd -P)
case "$PARENT/" in "$ROOT"/*) echo "mutate: MUTATE_WORK must be outside the repo ($PARENT)" >&2; exit 2 ;; esac
WORK=$(mktemp -d "$PARENT/guardrail-mutate.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)

# Gate process groups: CUR_GATE / CUR_WD are the running gate's and watchdog's group ids.
CUR_GATE=""; CUR_WD=""
group_alive() { kill -0 -- "-$1" 2>/dev/null; }
stop_group() { # pgid -> 0 once no process of the group is left (TERM, then KILL); 1 if one survives
  local g="$1" k
  group_alive "$g" || return 0
  kill -TERM -- "-$g" 2>/dev/null || true
  for k in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do group_alive "$g" || return 0; sleep 0.5; done
  kill -KILL -- "-$g" 2>/dev/null || true
  for k in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do group_alive "$g" || return 0; sleep 0.5; done
  return 1
}
stop_running() {
  local st=0
  if [ -n "$CUR_WD" ]; then stop_group "$CUR_WD" || true; CUR_WD=""; fi
  if [ -n "$CUR_GATE" ]; then
    if ! stop_group "$CUR_GATE"; then echo "mutate: processes of process group $CUR_GATE survive SIGKILL" >&2; st=1; fi
    CUR_GATE=""
  fi
  return "$st"
}
cleanup() {
  stop_running || true
  if [ "${MUTATE_KEEP_WORK:-0}" != 1 ]; then rm -rf "${WORK:?}"; else echo "mutate: work dir kept: $WORK"; fi
}
on_signal() {
  trap - INT TERM HUP
  echo "mutate: interrupted; stopping the running gate" >&2
  stop_running || true
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM HUP

# ---- 1. stale check (edits applied to scratch copies; the real tree is only read) ----------------
stale=0
creates_all=""
SCRATCH="$WORK/stale"
i=0
while [ "$i" -lt "$N" ]; do
  id=$(field "$i" id)
  rm -rf "${SCRATCH:?}"; mkdir -p "$SCRATCH"
  this=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$ROOT/$f" ] && [ ! -L "$ROOT/$f" ]; then
      mkdir -p "$(dirname "$SCRATCH/$f")"; cp -p "$ROOT/$f" "$SCRATCH/$f"
    elif [ -e "$ROOT/$f" ] || [ -L "$ROOT/$f" ]; then
      echo "STALE  $id: not a regular file: $f" | tee -a "$REPORT" >&2; this=1
    fi
  done < <(mfiles "$i")
  while IFS= read -r f; do
    [ -n "$f" ] && creates_all="$creates_all$f"$'\n'
  done < <(mcreated "$i")
  if [ "$this" -eq 0 ] && ! why=$(apply_mutant "$i" "$SCRATCH"); then
    echo "STALE  $id: $why" | tee -a "$REPORT" >&2
    this=1
  fi
  [ "$this" -eq 0 ] || stale=1
  i=$((i + 1))
done
rm -rf "${SCRATCH:?}"
if [ "$stale" -ne 0 ]; then
  echo "mutate: FAILED: stale anchors (update $1 to the current code)" | tee -a "$REPORT" >&2
  exit 1
fi
root_state() { # checksums of the existing target files + which files to create exist (must be none)
  local i=0 f
  while [ "$i" -lt "$N" ]; do
    while IFS= read -r f; do if [ -n "$f" ] && [ -f "$ROOT/$f" ]; then cksum "$ROOT/$f"; fi; done < <(mfiles "$i")
    i=$((i + 1))
  done
  printf '%s' "$creates_all" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$ROOT/$f" ] || [ -L "$ROOT/$f" ]; then echo "created in the real tree: $f"; fi
  done
}
sums_before=$(root_state)

# ---- 2. pristine copy -----------------------------------------------------------------------------

PRISTINE="$WORK/pristine"
TREE="$WORK/tree"
excludes=(--exclude=/build/ --exclude=/.git/ --exclude=/node_modules/ --exclude=_apalache-out/)
for e in ${MUTATE_EXCLUDE:-}; do excludes+=("--exclude=$e"); done

echo "mutate: copying $ROOT -> $PRISTINE"
rsync -a --delete "${excludes[@]}" "$ROOT/" "$PRISTINE/"
if [ -d "$ROOT/node_modules" ]; then ln -sfn "$ROOT/node_modules" "$PRISTINE/node_modules"; fi

sync_tree() { # FROM TO: make TO an exact copy of FROM (node_modules is a symlink to the real tree)
  rsync -a --delete --exclude=/node_modules "$1/" "$2/"
  if [ -d "$ROOT/node_modules" ]; then ln -sfn "$ROOT/node_modules" "$2/node_modules"; fi
}

# run_gate DIR GATE LOG TIMEOUT -> 0 green, 124 timed out, else make's exit status.
# The gate runs in its own process group (set -m). A watchdog (its own group too) sends SIGTERM,
# then SIGKILL, to that group after TIMEOUT seconds; the marker is per call, so a watchdog can never
# mark a later run. When make returns, the whole group is stopped and the runner waits until no
# process of it is left (leftover servers / test binaries would disturb the next run); if one
# survives SIGKILL, the run aborts.
RUN_SEQ=0
run_gate() {
  local dir="$1" gate="$2" log="$3" limit="$4" pid rc marker
  RUN_SEQ=$((RUN_SEQ + 1))
  marker="$WORK/.timed-out.$RUN_SEQ"
  rm -f "$marker"
  set -m
  # shellcheck disable=SC2086  # gate may name several targets; MAKE_CMD may have arguments
  ( cd "$dir" && unset GUARDRAIL_REPO_ROOT GUARDRAIL_SEED && export GUARDRAIL_STRICT=1 \
      && exec $MAKE_CMD $gate GUARDRAIL_SEED="$SEED" ) >"$log" 2>&1 &
  pid=$!
  CUR_GATE=$pid
  ( trap 'exit 0' TERM
    sleep "$limit" & wait $!
    kill -0 -- "-$pid" 2>/dev/null || exit 0
    : >"$marker"
    kill -TERM -- "-$pid" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 -- "-$pid" 2>/dev/null || exit 0; sleep 1; done
    kill -KILL -- "-$pid" 2>/dev/null ) >/dev/null 2>&1 &
  CUR_WD=$!
  set +m
  if wait "$pid"; then rc=0; else rc=$?; fi
  if ! stop_running; then
    echo "mutate: ABORT: a process of 'make $gate' (process group $pid) could not be stopped; later runs would not be independent" | tee -a "$REPORT" >&2
    exit 1
  fi
  if [ -e "$marker" ]; then
    rm -f "$marker"
    echo "mutate: TIMEOUT after ${limit}s: make $gate" >>"$log"
    return 124
  fi
  return "$rc"
}

selected() { # id -> 0 if selected by MUTATE_ONLY
  [ -z "$ONLY" ] && return 0
  case ",$ONLY," in *",$1,"*) return 0 ;; esac
  return 1
}

# ---- 3. lexical guard on the unmutated tree, before anything is built ---------------------------
sync_tree "$PRISTINE" "$TREE"
log="$OUT/logs/_lexical.log"
if run_gate "$TREE" "$LEXICAL" "$log" "$BASE_TIMEOUT"; then
  echo "mutate: lexical guard 'make $LEXICAL' green"
  echo "lexical   make $LEXICAL: green" >>"$REPORT"
else
  echo "mutate: lexical guard 'make $LEXICAL' is RED on the unmutated tree (log: $log); stopping before any build" >&2
  tail -n 30 "$log" | sed 's/^/    /' >&2
  echo "lexical   make $LEXICAL: RED  (log: ${log#"$ROOT"/})" >>"$REPORT"
  echo "mutate: FAILED: the lexical guard rejects the unmutated sources; nothing was built" | tee -a "$REPORT" >&2
  exit 1
fi

# ---- 4. baseline (same directory and seed as the mutants) ---------------------------------------
gates=$(i=0; while [ "$i" -lt "$N" ]; do
          id=$(field "$i" id); if selected "$id"; then field "$i" gate; fi; i=$((i + 1)); done | LC_ALL=C sort -u)
while IFS= read -r g; do
  [ -n "$g" ] || continue
  log="$OUT/logs/_baseline_$(printf '%s' "$g" | tr ' /' '__').log"
  t0=$(date +%s)
  if run_gate "$TREE" "$g" "$log" "$BASE_TIMEOUT"; then rc=0; else rc=$?; fi
  if [ "$rc" -eq 0 ]; then
    echo "mutate: baseline 'make $g' green ($(( $(date +%s) - t0 ))s)"
    echo "baseline  make $g: green ($(( $(date +%s) - t0 ))s)" >>"$REPORT"
    continue
  fi
  what="RED"; [ "$rc" -eq 124 ] && what="TIMED OUT (${BASE_TIMEOUT}s)"
  echo "mutate: baseline 'make $g' is $what on the unmutated tree (log: $log)" >&2
  tail -n 30 "$log" | sed 's/^/    /' >&2
  echo "baseline  make $g: $what  (log: ${log#"$ROOT"/})" >>"$REPORT"
  echo "mutate: FAILED: a gate is red without any mutation; fix it before running mutants (remaining gates not run)" | tee -a "$REPORT" >&2
  exit 1
done <<EOF
$gates
EOF
echo "baseline  seed: GUARDRAIL_SEED=$SEED   work dir: $TREE" >>"$REPORT"
echo >>"$REPORT"
# the warmed copy (traces, .lake outputs) is the state every mutant starts from
sync_tree "$TREE" "$PRISTINE"

# ---- 5. mutants -----------------------------------------------------------------------------
evidence() { # log -> short explanation of why the gate failed
  local log="$1" ev="" tests pkgs
  if grep -q 'WARNING: DATA RACE' "$log"; then ev="DATA RACE; "; fi
  if grep -q '^go-gate: required test' "$log"; then
    ev="${ev}$(grep -m1 '^go-gate: required test' "$log" | sed 's/^go-gate: //' | cut -c1-100); "
  fi
  # go test: failing top-level tests and failing packages
  tests=$(sed -n 's/^--- FAIL: \([^ ]*\).*/\1/p' "$log" | LC_ALL=C sort -u | paste -s -d, - || true)
  pkgs=$(sed -n 's/^FAIL[[:space:]]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' "$log" | LC_ALL=C sort -u | paste -s -d, - || true)
  if [ -n "$tests" ]; then ev="${ev}tests: $tests"
  elif [ -n "$pkgs" ]; then ev="${ev}failed pkgs: $pkgs"; fi
  if [ -z "$tests" ] && [ -z "$pkgs" ]; then
    # anything else (lean-forbidden, lake, guardrail-audit, quint, scripts): the first line matching
    # the most specific pattern; echoed commands and "No violation found" are ignored.
    local pat line=""
    for pat in ': forbidden ' 'guardrail-audit: [a-z]*: ' 'failed after' '\[violation\]' 'error: ' 'failed' 'FAILED' \
               'NOT OBSERVED' 'panic:'; do
      line=$({ grep -v -i -e '^# ' -e 'no violation found' -e '^lib/scripts/' -e '^cd ' "$log" \
               | grep -E -m1 -- "$pat" || true; } | sed -e 's/^[[:space:]]*//' | cut -c1-140)
      [ -z "$line" ] || break
    done
    ev="${ev}${line}"
  fi
  printf '%s' "${ev:-(see log)}"
}

invalid_reason() { # log rc -> reason if the run gave no verdict on the bug, else empty
  local log="$1" rc="$2"
  if [ "$rc" -eq 124 ]; then printf 'timeout after %ss' "$TIMEOUT"; return; fi
  if grep -q '^go-gate: build failed' "$log"; then
    printf 'does not compile (%s)' "$(grep -m1 '^go-gate: build failed' "$log" | sed 's/^go-gate: build failed: //' | cut -c1-80)"; return
  fi
  if grep -q '^quint: typecheck failed' "$log"; then printf 'quint typecheck failed'; return; fi
  if grep -q -e 'No rule to make target' -e 'command not found' -e 'go-gate: GOFLAGS' "$log"; then
    printf 'gate did not start: %s' "$(grep -m1 -e 'No rule to make target' -e 'command not found' -e 'go-gate: GOFLAGS' "$log" | cut -c1-80)"; return
  fi
}

inner_timeout() { # log -> the first inner-timeout line, if any
  { grep -v '^# ' "$1" | grep -m1 -E -e '^panic: test timed out' -e 'context deadline exceeded' \
                -e '[Qq]uint.*([Tt]imed out|[Tt]imeout:)' || true; } | cut -c1-100
}

restore_mutant() { # i: make the mutant's files in TREE equal to PRISTINE again (created ones removed)
  local i="$1" f d
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -e "$PRISTINE/$f" ]; then
      cp -p "$PRISTINE/$f" "$TREE/$f"
      cmp -s "$PRISTINE/$f" "$TREE/$f" || { echo "mutate: internal error: could not restore $f" >&2; exit 1; }
    else
      rm -f "${TREE:?}/${f:?}"
      d=$(dirname "$f")
      while [ "$d" != . ] && [ ! -e "$PRISTINE/$d" ] && [ -d "$TREE/$d" ]; do
        rmdir "$TREE/$d" 2>/dev/null || break
        d=$(dirname "$d")
      done
      [ ! -e "$TREE/$f" ] || { echo "mutate: internal error: could not remove created $f" >&2; exit 1; }
    fi
  done < <(mfiles "$i")
}

printf '%-48s %-13s %-9s %6s  %s\n' "ID" "GATE" "RESULT" "SECS" "EVIDENCE (failing tests / first error of the gate log)" >>"$REPORT"
killed=0; survived=0; invalid=0; skipped=0; nongating_survived=0; ran=0; noexpect=0
i=0
while [ "$i" -lt "$N" ]; do
  id=$(field "$i" id); gate=$(field "$i" gate); expect=$(field "$i" expect)
  gating=$(jq -r --argjson i "$i" '.[$i] | if has("gating") then .gating else true end' "$MUTANTS")
  idx=$i
  i=$((i + 1))
  if ! selected "$id"; then skipped=$((skipped + 1)); continue; fi
  ran=$((ran + 1))

  # build/ IS synced here: the pristine copy's generated artifacts (from the baseline) are reused.
  # rsync's quick check (size + whole-second mtime) can skip a file that the previous mutant
  # rewrote to the same size within the same second, so the files are also restored explicitly.
  sync_tree "$PRISTINE" "$TREE"
  restore_mutant "$idx"
  if ! why=$(apply_mutant "$idx" "$TREE"); then
    echo "mutate: internal error: mutant $id could not be applied in the work tree: $why" >&2
    exit 1
  fi

  log="$OUT/logs/$id.log"
  { echo "# mutant $id"; describe "$idx"; echo "# make $gate"; if [ -n "$expect" ]; then echo "# expect /$expect/"; fi; } >"$log.head"
  t0=$(date +%s)
  if run_gate "$TREE" "$gate" "$log.body" "$TIMEOUT"; then rc=0; else rc=$?; fi
  secs=$(( $(date +%s) - t0 ))
  matched=0
  if [ -n "$expect" ] && grep -E -q -- "$expect" "$log.body"; then matched=1; fi
  cat "$log.head" "$log.body" >"$log"; rm -f "$log.head" "$log.body"
  # undo the mutation now (do not rely on the next rsync's quick check, see above)
  restore_mutant "$idx"

  why_invalid=""
  if [ "$rc" -ne 0 ]; then
    why_invalid=$(invalid_reason "$log" "$rc")
    if [ -z "$why_invalid" ] && [ "$matched" -eq 0 ]; then
      it=$(inner_timeout "$log")
      if [ -n "$it" ]; then why_invalid="inner timeout: $it"
      elif [ -n "$expect" ]; then why_invalid="wrong reason: output does not match expect /$expect/; got: $(evidence "$log")"
      fi
    fi
  fi
  if [ -n "$why_invalid" ]; then
    result="INVALID"; invalid=$((invalid + 1)); ev="$why_invalid"
  elif [ "$rc" -ne 0 ]; then
    result="killed"; killed=$((killed + 1)); ev=$(evidence "$log")
    if [ -z "$expect" ]; then noexpect=$((noexpect + 1)); ev="[no expect] $ev"; fi
  elif [ "$gating" = "false" ]; then
    result="SURVIVED*"; nongating_survived=$((nongating_survived + 1)); ev="(non-gating)"
  else
    result="SURVIVED"; survived=$((survived + 1)); ev="gate passed with the bug in place"
  fi
  printf '%-48s %-13s %-9s %6s  %s\n' "$id" "$gate" "$result" "$secs" "$ev" | tee -a "$REPORT"
done

# ---- 6. self-check + summary ----------------------------------------------------------------
sums_after=$(root_state)
if [ "$sums_before" != "$sums_after" ]; then
  echo "mutate: INTERNAL ERROR: a target file in the real tree changed (or a file to create appeared) during the run" | tee -a "$REPORT" >&2
  exit 1
fi

total=$(( $(date +%s) - started ))
{
  echo
  echo "summary: $ran run, $killed killed ($noexpect without expect), $survived survived (gating), $invalid invalid, $nongating_survived survived (non-gating), $skipped not selected; ${total}s"
} | tee -a "$REPORT"
echo "mutate: report written to ${REPORT#"$ROOT"/}"
status=0
if [ "$survived" -ne 0 ]; then
  echo "mutate: FAILED: $survived gating mutant(s) survived (a test/proof/invariant is missing or too weak)" >&2
  status=1
fi
if [ "$invalid" -ne 0 ]; then
  echo "mutate: FAILED: $invalid mutant(s) gave no verdict on the bug (timeout / does not compile / gate did not start / failed for another reason than expect); see the report" >&2
  status=1
fi
exit "$status"
