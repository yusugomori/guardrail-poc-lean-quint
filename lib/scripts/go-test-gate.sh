#!/usr/bin/env bash
# go-test-gate.sh MODULES MODULE_DIR REQUIRED_TESTS JSON_OUT -race=true|-race=false [go test flags...]
#
# Runs `go test -json <race> [flags] ./...` in MODULE_DIR and checks the event stream (DESIGN §7.3,
# §11.3). App-agnostic: the tests that must run come from REQUIRED_TESTS (see
# .guardrail/required-go-tests; lines `<package import path> <Test or Test/sub>`).
#   MODULES   space-separated list of ALL Go module dirs of the repo; every entry of REQUIRED_TESTS
#             must belong to exactly one of them (module paths come from `go list -m`, i.e. from Go
#             itself, not from parsing go.mod).
#   -race=…   must be given explicitly so that the build does not depend on the environment.
#
# The gate FAILS if
#   * REQUIRED_TESTS has an entry outside every module, or none for MODULE_DIR's module;
#   * the effective GOFLAGS (`go env GOFLAGS`: environment and `go env -w`) contains anything but
#     -modcacherw, -buildvcs=…, -trimpath, -mod=readonly, -p=… (e.g. -run, -skip, -short, -race,
#     -tags, -overlay would change what is built or run);
#   * any stage of `go test | tee | jq` fails (the stream is recorded in a NEW temp file per run and
#     only that file is judged; it replaces JSON_OUT only after a successful record);
#   * `go test` exits non-zero;
#   * a required test has no event, has a `skip` (itself or a subtest), a `fail`, no `pass`, or its
#     package has no package-level `pass`.
# The human-readable output of the events is printed as `go test` would print it. Marker lines for
# the mutation runner:
#   go-gate: build failed: <packages>          (the code does not compile: not a "kill")
#   go-gate: required test ...                 (a listed test missing / skipped / failed)
# Exit codes: 0 = ok, 1 = gate failed, 2 = usage.
set -euo pipefail

usage() { echo "usage: $0 MODULES MODULE_DIR REQUIRED_TESTS JSON_OUT -race=true|-race=false [go test flags...]" >&2; exit 2; }
[ "$#" -ge 5 ] || usage
MODULES="$1"; MOD_DIR="$2"; REQ="$3"; JSON="$4"; RACE="$5"; shift 5
case "$RACE" in -race=true|-race=false) ;; *) usage ;; esac
for a in "$@"; do case "$a" in -race*|--race*) echo "go-gate: pass -race only as the 5th argument" >&2; exit 2 ;; esac; done
command -v jq >/dev/null 2>&1 || { echo "go-gate: jq not found" >&2; exit 2; }
[ -f "$REQ" ] || { echo "go-gate: required-tests file not found: $REQ" >&2; exit 2; }
case "$JSON" in /*) ;; *) JSON="$PWD/$JSON" ;; esac

modpath() { # dir -> module path according to Go
  local p
  p=$(cd "$1" && GOWORK=off GOFLAGS= go list -m 2>/dev/null) || { echo "go-gate: go list -m failed in $1" >&2; exit 2; }
  case "$p" in ''|*' '*|*$'\n'*) echo "go-gate: unexpected module path for $1: '$p'" >&2; exit 2 ;; esac
  printf '%s' "$p"
}

# ---- effective GOFLAGS ------------------------------------------------------------------------
goflags=$(cd "$MOD_DIR" && go env GOFLAGS)
for f in $goflags; do
  g="${f#-}"; g="-${g#-}"              # --flag -> -flag
  case "$g" in
    -modcacherw|-trimpath|-mod=readonly|-buildvcs|-buildvcs=*|-p=*) ;;
    *) echo "go-gate: GOFLAGS contains '$f' (go env GOFLAGS='$goflags'), which changes what the gate builds or runs; unset it" >&2; exit 1 ;;
  esac
done

# ---- required tests per module ------------------------------------------------------------------
MODPATH=$(modpath "$MOD_DIR")
allpaths=""
for m in $MODULES; do allpaths="$allpaths $(modpath "$m")"; done
case " $allpaths " in *" $MODPATH "*) ;; *) echo "go-gate: $MOD_DIR is not in MODULES ($MODULES)" >&2; exit 2 ;; esac

entries=$(sed -e 's/#.*$//' "$REQ" | awk 'NF > 0 { if (NF != 2) { print "BAD\t" $0 } else print $1 "\t" $2 }')
orphans=""; mine=""
while IFS=$'\t' read -r pkg test; do
  [ -n "$pkg" ] || continue
  if [ "$pkg" = BAD ]; then orphans="$orphans"$'\n'"  malformed line: $test"; continue; fi
  owner=""
  for mp in $allpaths; do
    if [ "$pkg" = "$mp" ] || [ "${pkg#"$mp"/}" != "$pkg" ]; then
      # the longest matching module path owns the package
      if [ ${#mp} -gt ${#owner} ]; then owner="$mp"; fi
    fi
  done
  if [ -z "$owner" ]; then orphans="$orphans"$'\n'"  $pkg $test"; continue; fi
  if [ "$owner" = "$MODPATH" ]; then mine="$mine$pkg"$'\t'"$test"$'\n'; fi
done <<EOF
$entries
EOF
if [ -n "$orphans" ]; then
  echo "go-gate: FAILED: entries of $REQ outside every module ($allpaths ):$orphans" >&2; exit 1
fi
req_json=$(printf '%s' "$mine" | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t"))')
nreq=$(jq length <<<"$req_json")
if [ "$nreq" -eq 0 ]; then
  echo "go-gate: FAILED: $REQ lists no test of module $MODPATH ($MOD_DIR); refusing to pass vacuously" >&2; exit 1
fi

# ---- run, recording into a fresh file --------------------------------------------------------
mkdir -p "$(dirname "$JSON")"
REC=$(mktemp "$(dirname "$JSON")/.go-gate.XXXXXX") || { echo "go-gate: cannot create a record file next to $JSON" >&2; exit 1; }
trap 'rm -f "$REC"' EXIT

echo "==> go test -json $RACE $* ./...  ($MOD_DIR, $nreq required tests)"
set +e
( cd "$MOD_DIR" && go test -json "$RACE" "$@" ./... ) | tee "$REC" \
  | jq -j --unbuffered 'select(.Action == "output" or .Action == "build-output") | .Output // empty'
st=("${PIPESTATUS[@]}")
set -e
rc=${st[0]}
if [ "${st[1]}" -ne 0 ]; then echo "go-gate: FAILED: could not record the test stream (tee exit ${st[1]})" >&2; exit 1; fi
if [ "${st[2]}" -ne 0 ]; then echo "go-gate: FAILED: could not decode the go test -json stream (jq exit ${st[2]})" >&2; exit 1; fi
if ! jq -e -s 'length > 0' "$REC" >/dev/null 2>&1; then echo "go-gate: FAILED: empty or unreadable test record" >&2; exit 1; fi

# compile failures: build-fail events (go >= 1.24) or the `[build failed]` / `[setup failed]` lines
broken=$(jq -r -s '[ .[] | select(.Action == "build-fail") | .ImportPath ]
                   + [ .[] | select(.Action == "fail" and .Test == null and ((.Output // "") | test("\\[(build|setup) failed\\]"))) | .Package ]
                   + [ .[] | select(.Action == "output" and .Test == null and (.Output | test("^FAIL\\s.*\\[(build|setup) failed\\]"))) | .Package ]
                   | map(select(. != null)) | unique | join(" ")' "$REC") || { echo "go-gate: FAILED: cannot read the record" >&2; exit 1; }
if [ -n "$broken" ]; then
  echo "go-gate: build failed: $broken"
fi

problems=$(jq -r -s --argjson req "$req_json" '
  . as $ev
  | ($ev | map(select(.Test != null and .Package != null))) as $t
  | ($ev | map(select(.Test == null and .Action == "pass")) | map(.Package)) as $pkgpass
  | [ $req[] | . as [$p, $n]
      | ($t | map(select(.Package == $p and (.Test == $n or (.Test | startswith($n + "/")))))) as $mine
      | if ($mine | length) == 0 then "go-gate: required test \($p) \($n): did not run"
        elif ($mine | map(select(.Action == "skip")) | length) > 0 then
          "go-gate: required test \($p) \($n): skipped (\($mine | map(select(.Action == "skip") | .Test) | unique | join(", ")))"
        elif ($mine | map(select(.Test == $n and .Action == "pass")) | length) == 0 then
          "go-gate: required test \($p) \($n): no pass event"
        elif ($mine | map(select(.Action == "fail")) | length) > 0 then
          "go-gate: required test \($p) \($n): failed"
        elif ($pkgpass | index($p)) == null then
          "go-gate: required test \($p) \($n): package \($p) did not pass"
        else empty end ]
  | .[]' "$REC") || { echo "go-gate: FAILED: cannot evaluate the record" >&2; exit 1; }

mv -f "$REC" "$JSON" || { echo "go-gate: FAILED: cannot store the record as $JSON" >&2; exit 1; }
trap - EXIT

if [ -n "$problems" ]; then
  printf '%s\n' "$problems"
  echo "go-gate: FAILED ($MOD_DIR, go test $RACE $*): required tests missing, skipped or failing (see $REQ)" >&2
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "go-gate: FAILED ($MOD_DIR, go test $RACE $*): go test exited $rc" >&2
  exit 1
fi
echo "go-gate: ok ($MOD_DIR, go test $RACE $*: all $nreq required tests ran and passed)"
