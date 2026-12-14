#!/usr/bin/env bash
# go-guard.sh ROOT MODULE_DIR...
#
# Static checks on the Go layout before `go test` (DESIGN §7.3, §11.3). App-agnostic: the allowed
# modules are the MODULE_DIRs (relative to ROOT).
#   1. The only go.mod under ROOT are MODULE_DIR/go.mod and the only go.work is ROOT/go.work. A
#      nested go.mod (e.g. in pbt/) silently removes that directory from the parent's `./...`; a
#      nested go.work changes module resolution below it. Files of any type count (a symlinked
#      go.mod is still a module boundary for Go, which uses os.Stat). Only these known generated /
#      external paths directly under ROOT are skipped: .git node_modules build _apalache-out
#      (everything else is searched, .lake build dirs included). A `find` error fails the guard.
#   2. The `race` build tag must not change any package: for every MODULE_DIR, Go itself lists the
#      files of every package with and without `-tags race` (GoFiles, CgoFiles, TestGoFiles,
#      XTestGoFiles, IgnoredGoFiles, EmbedFiles); any difference is rejected. The tests run with
#      `-race` (which sets that tag), so race-dependent sources would make the tested build differ
#      from the shipped one.
# Exit codes: 0 = ok, 1 = violation, 2 = usage / tool error.
set -euo pipefail

[ "$#" -ge 2 ] || { echo "usage: $0 ROOT MODULE_DIR..." >&2; exit 2; }
ROOT=$(cd "$1" && pwd -P); shift
status=0
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/go-guard.XXXXXX")
trap 'rm -rf "$TMPD"' EXIT

allowed=""
for m in "$@"; do
  [ -f "$ROOT/$m/go.mod" ] || { echo "go-guard: missing $m/go.mod" >&2; exit 2; }
  allowed="$allowed ./${m%/}/go.mod"
done

# ---- 1. module files ----------------------------------------------------------------------------
if ! (cd "$ROOT" && find . \( -path ./.git -o -path ./node_modules -o -path ./build -o -path ./_apalache-out \) -prune \
                           -o \( -name go.mod -o -name go.work \) -print0) >"$TMPD/found" 2>"$TMPD/find.err"; then
  echo "go-guard: find failed under $ROOT:"; sed 's/^/    /' "$TMPD/find.err"
  exit 1
fi
while IFS= read -r -d '' f; do
  case "$f" in
    ./go.work) [ -f "$ROOT/go.work" ] && [ ! -L "$ROOT/go.work" ] && continue
               echo "go-guard: ./go.work must be a regular file"; status=1; continue ;;
    */go.work) echo "go-guard: unexpected go.work: ${f#./} (only the root go.work is allowed)"; status=1; continue ;;
  esac
  ok=0
  for a in $allowed; do [ "$f" = "$a" ] && ok=1; done
  if [ "$ok" -eq 1 ] && [ -L "$ROOT/$f" ]; then
    echo "go-guard: ${f#./} must be a regular file, not a symlink"; status=1; continue
  fi
  if [ "$ok" -eq 0 ]; then
    echo "go-guard: unexpected go.mod: ${f#./} (only:${allowed//.\//}); a nested module leaves \`./...\` of its parent"
    status=1
  fi
done <"$TMPD/found"

# ---- 2. race build tag --------------------------------------------------------------------------
fmt='{{.ImportPath}} go={{.GoFiles}} cgo={{.CgoFiles}} test={{.TestGoFiles}} xtest={{.XTestGoFiles}} ignored={{.IgnoredGoFiles}} embed={{.EmbedFiles}}'
for m in "$@"; do
  if ! (cd "$ROOT/$m" && GOFLAGS= go list -e -f "$fmt" ./...) >"$TMPD/plain" 2>"$TMPD/err1" \
     || ! (cd "$ROOT/$m" && GOFLAGS= go list -e -tags race -f "$fmt" ./...) >"$TMPD/race" 2>"$TMPD/err2"; then
    echo "go-guard: go list failed in $m:"; cat "$TMPD/err1" "$TMPD/err2" | sed 's/^/    /'
    exit 1
  fi
  if [ ! -s "$TMPD/plain" ]; then echo "go-guard: go list found no package in $m"; exit 1; fi
  if ! cmp -s "$TMPD/plain" "$TMPD/race"; then
    echo "go-guard: the race build tag changes the sources of $m (left: plain build, right: -tags race):"
    diff "$TMPD/plain" "$TMPD/race" | sed 's/^/    /' || true
    status=1
  fi
done

if [ "$status" -eq 0 ]; then
  echo "go-guard: ok (modules: $*; no nested go.mod/go.work, the race tag changes no package)"
fi
exit "$status"
