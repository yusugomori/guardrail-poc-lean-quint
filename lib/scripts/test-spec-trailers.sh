#!/usr/bin/env bash
# test-spec-trailers.sh — regression tests for spec-trailers.sh in throw-away git repositories.
# [H:gate]
#
# Each case starts from a fresh repo with one base commit, adds ONE commit (files + message) and runs
# spec-trailers.sh BASE..HEAD. Usage: lib/scripts/test-spec-trailers.sh   (exit 0 = all as expected)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${SPEC_TRAILERS:-$HERE/spec-trailers.sh}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/spec-trailers-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

pass=0; fail=0; n=0
# case_ NAME ok|bad MESSAGE PATH...   (each PATH is created/modified; a path may contain newlines)
case_() {
  local name="$1" want="$2" msg="$3" repo out rc p
  shift 3
  n=$((n + 1)); repo="$TMP/$n"; mkdir -p "$repo"
  (
    cd "$repo"
    git init -q -b main .
    mkdir -p spec docs
    printf 'spec/\n' >spec-paths
    echo base >spec/base.txt; echo base >docs/readme.txt
    git add -A && git commit -q -m base
    git tag base
    for p in "$@"; do mkdir -p "$(dirname "$p")"; echo "$n" >>"$p"; done
    git add -A && git commit -q -F - <<<"$msg"
  )
  set +e; out=$(cd "$repo" && "$SCRIPT" base spec-paths 2>&1); rc=$?; set -e
  if { [ "$want" = ok ] && [ "$rc" -eq 0 ]; } || { [ "$want" = bad ] && [ "$rc" -eq 1 ]; }; then
    pass=$((pass + 1)); return
  fi
  fail=$((fail + 1))
  echo "FAIL: $name (want $want, exit $rc)"; printf '%s\n' "$out" | sed 's/^/    /'
}

NL=$'\n'
case_ tightening-ok        ok  "spec: tighten${NL}${NL}Why: x${NL}${NL}Spec-Change: tightening" spec/a.txt
case_ lowercase-key-ok     ok  "spec: refactor${NL}${NL}spec-change: refactor" spec/a.txt
case_ weakening-approved   ok  "spec: weaken${NL}${NL}Spec-Change: weakening${NL}Spec-Approved-By: Alice" spec/a.txt
case_ non-spec-ok          ok  "docs: edit" docs/readme.txt
case_ missing-trailer      bad "spec: edit" spec/a.txt
case_ mixed                bad "spec: edit${NL}${NL}Spec-Change: tightening" spec/a.txt docs/readme.txt
case_ weakening-unapproved bad "spec: weaken${NL}${NL}Spec-Change: weakening" spec/a.txt
case_ weakening-empty-appr bad "spec: weaken${NL}${NL}Spec-Change: weakening${NL}Spec-Approved-By:" spec/a.txt
case_ empty-value          bad "spec: edit${NL}${NL}Spec-Change:" spec/a.txt
# an empty duplicate next to a valid value is still two trailers
case_ empty-duplicate      bad "spec: edit${NL}${NL}Spec-Change: tightening${NL}Spec-Change:" spec/a.txt
case_ empty-duplicate-2    bad "spec: edit${NL}${NL}Spec-Change:${NL}Spec-Change: tightening" spec/a.txt
case_ two-values           bad "spec: edit${NL}${NL}Spec-Change: tightening${NL}Spec-Change: refactor" spec/a.txt
# special path names: git quotes these without -z, which used to hide them from the prefix match
case_ quote-in-spec-path   bad "spec: edit" 'spec/x"y.txt'
case_ newline-in-spec-path bad "spec: edit" "spec/a${NL}b.txt"
case_ tab-in-spec-path     bad "spec: edit" $'spec/a\tb.txt'
case_ utf8-spec-path       bad "spec: edit" 'spec/仕様.txt'
case_ newline-mixed        bad "spec: edit${NL}${NL}Spec-Change: tightening" spec/a.txt "docs/x${NL}spec/y.txt"
case_ quote-spec-ok        ok  "spec: edit${NL}${NL}Spec-Change: tightening" 'spec/x"y.txt'

echo "test-spec-trailers: $pass/$n passed"
[ "$fail" -eq 0 ]
