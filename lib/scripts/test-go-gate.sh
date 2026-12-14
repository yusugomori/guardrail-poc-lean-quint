#!/usr/bin/env bash
# test-go-gate.sh — regression tests for go-test-gate.sh and go-guard.sh on a throw-away Go
# workspace (two tiny modules, no network).  [H:gate]
# Usage: lib/scripts/test-go-gate.sh   (exit 0 = all cases behave as expected)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GATE="$HERE/go-test-gate.sh"
GUARD="$HERE/go-guard.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/go-gate-test.XXXXXX")"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
unset GOFLAGS
export GOWORK= GOTOOLCHAIN=local GOPROXY=off GOFLAGS=

pass=0; fail=0
# expect NAME ok|bad NEEDLE -- command...
expect() {
  local name="$1" want="$2" needle="$3" out rc; shift 4
  set +e; out=$("$@" 2>&1); rc=$?; set -e
  if { [ "$want" = ok ] && [ "$rc" -eq 0 ]; } || { [ "$want" = bad ] && [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF -- "$needle"; }; then
    pass=$((pass + 1)); return
  fi
  fail=$((fail + 1)); echo "FAIL: $name (want $want${needle:+ \"$needle\"}, exit $rc)"; printf '%s\n' "$out" | tail -n 15 | sed 's/^/    /'
}

goversion=$(go env GOVERSION | sed 's/^go//')
mkws() { # dir -> fresh workspace with modules a and b
  local d="$1"
  rm -rf "$d"; mkdir -p "$d/a" "$d/b"
  printf 'go %s\n\nuse (\n\t./a\n\t./b\n)\n' "$goversion" >"$d/go.work"
  printf 'module example.com/a\n\ngo %s\n' "$goversion" >"$d/a/go.mod"
  printf 'module example.com/b\n\ngo %s\n' "$goversion" >"$d/b/go.mod"
  printf 'package a\n\nfunc One() int { return 1 }\n' >"$d/a/a.go"
  cat >"$d/a/a_test.go" <<'EOF'
package a

import "testing"

func TestOne(t *testing.T)  { if One() != 1 { t.Fatal("one") } }
func TestSkip(t *testing.T) { t.Skip("skipped on purpose") }
func TestSub(t *testing.T)  { t.Run("x", func(t *testing.T) {}) }
EOF
  printf 'package b\n\nimport "testing"\n\nfunc TestB(t *testing.T) {}\n' >"$d/b/b_test.go"
}
req() { printf '%s\n' "$@" >"$TMP/req"; }
gate() { (cd "$TMP/ws" && "$GATE" "a b" "$@"); }

mkws "$TMP/ws"
# ---- go-test-gate.sh ----------------------------------------------------------------------------
req "example.com/a TestOne" "example.com/a TestSub/x" "example.com/b TestB"
expect normal ok "" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
[ -s "$TMP/out/a.jsonl" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: record not stored"; }
expect normal-race ok "" -- gate b "$TMP/req" "$TMP/out/b.jsonl" -race=true -count=1
req "example.com/a TestOne" "example.com/a TestMissing" "example.com/b TestB"
expect missing bad "TestMissing: did not run" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
req "example.com/a TestSkip" "example.com/b TestB"
expect skip bad "TestSkip: skipped" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
req "example.com/b TestB"
expect empty-for-module bad "lists no test of module example.com/a" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
req "example.com/a TestOne" "example.com/b TestB" "example.com/zzz TestZ"
expect orphan-entry bad "outside every module" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
req "example.com/a TestOne" "example.com/b TestB"
expect no-race-flag bad "usage" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -count=1
gate_flags() { local fl="$1"; shift; (cd "$TMP/ws" && GOFLAGS="$fl" "$GATE" "a b" "$@"); }
expect goflags-race bad "GOFLAGS contains" -- gate_flags -race a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
expect goflags-run bad "GOFLAGS contains" -- gate_flags --run=TestNothing a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
# record failure: the output dir is not writable; a stale (passing) record there must not be used
mkdir -p "$TMP/ro"; cp "$TMP/out/a.jsonl" "$TMP/ro/a.jsonl"; chmod a-w "$TMP/ro"
req "example.com/a TestOne" "example.com/a TestMissing" "example.com/b TestB"
expect record-failure bad "record" -- gate a "$TMP/req" "$TMP/ro/a.jsonl" -race=false -count=1
chmod u+w "$TMP/ro"
# a non-required test that fails still fails the gate
printf 'package a\n\nimport "testing"\n\nfunc TestBroken(t *testing.T) { t.Fatal("x") }\n' >"$TMP/ws/a/broken_test.go"
req "example.com/a TestOne" "example.com/b TestB"
expect other-test-fails bad "did not pass" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
rm "$TMP/ws/a/broken_test.go"
printf 'package a\n\nfunc Bad() int { return undefined }\n' >"$TMP/ws/a/bad.go"
expect build-failure bad "go-gate: build failed" -- gate a "$TMP/req" "$TMP/out/a.jsonl" -race=false -count=1
rm "$TMP/ws/a/bad.go"

# ---- go-guard.sh --------------------------------------------------------------------------------
expect guard-clean ok "" -- "$GUARD" "$TMP/ws" a b
mkdir -p "$TMP/ws/a/sub"; printf 'module example.com/sub\n' >"$TMP/ws/a/sub/go.mod"
expect guard-nested bad "unexpected go.mod: a/sub/go.mod" -- "$GUARD" "$TMP/ws" a b
rm -rf "$TMP/ws/a/sub"
mkdir -p "$TMP/ws/a/link"; ln -s ../go.mod "$TMP/ws/a/link/go.mod"
expect guard-symlink bad "unexpected go.mod: a/link/go.mod" -- "$GUARD" "$TMP/ws" a b
rm -rf "$TMP/ws/a/link"
mkdir -p "$TMP/ws/a/build"; printf 'module example.com/hidden\n' >"$TMP/ws/a/build/go.mod"
expect guard-build-in-module bad "unexpected go.mod: a/build/go.mod" -- "$GUARD" "$TMP/ws" a b
rm -rf "$TMP/ws/a/build"
mkdir -p "$TMP/ws/build/x"; printf 'module example.com/gen\n' >"$TMP/ws/build/x/go.mod"
expect guard-root-build-skipped ok "" -- "$GUARD" "$TMP/ws" a b
rm -rf "$TMP/ws/build"
printf 'go %s\n' "$goversion" >"$TMP/ws/b/go.work"
expect guard-nested-work bad "unexpected go.work" -- "$GUARD" "$TMP/ws" a b
rm "$TMP/ws/b/go.work"
printf '//go:build !race\n\npackage a\n\nfunc init() {}\n' >"$TMP/ws/a/norace.go"
expect guard-norace-tag bad "race build tag changes" -- "$GUARD" "$TMP/ws" a b
rm "$TMP/ws/a/norace.go"
printf '\357\273\277//go:build race\n\npackage a\n' >"$TMP/ws/a/race_bom_test.go"
expect guard-race-tag-bom bad "race build tag changes" -- "$GUARD" "$TMP/ws" a b
rm "$TMP/ws/a/race_bom_test.go"
mkdir -p "$TMP/ws/a/locked"; chmod 000 "$TMP/ws/a/locked"
expect guard-find-error bad "find failed" -- "$GUARD" "$TMP/ws" a b
chmod 700 "$TMP/ws/a/locked"; rmdir "$TMP/ws/a/locked"

echo "test-go-gate: $pass/$((pass + fail)) passed"
[ "$fail" -eq 0 ]
