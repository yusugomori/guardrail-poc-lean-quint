#!/usr/bin/env bash
# quint-observe.sh SPEC SEED MAX_SAMPLES MAX_STEPS OBS...
#
# Non-vacuity check for a Quint model (DESIGN §5.2.4, §5.4.3). App-agnostic: everything comes
# from the arguments. Each observation OBS is checked by its own
#   $QUINT run SPEC --seed=SEED --max-samples=MAX_SAMPLES --max-steps=MAX_STEPS --observation=OBS
# because `--observation` stops the run at the first hit (exit 0) and exits 1 when the
# observation was never seen (or does not exist). Invariants declared with `invariant` are still
# checked during these runs.
#
# Completeness: every `observation NAME` declared in SPEC must be listed in OBS..., otherwise the
# script fails (an observation added to the model but forgotten in the gate would never be
# checked). Removing an observation from the model while it is still listed also fails (unknown
# observation -> exit 1).
#
# Environment: QUINT (default `npx --no-install quint`), QUINT_OBSERVE_LOG_DIR (optional: keep each
# run's output there as <OBS>.log).
# Exit codes: 0 = all observed, 1 = some observation not observed / not listed, 2 = usage error.
set -euo pipefail

usage() { echo "usage: $0 SPEC SEED MAX_SAMPLES MAX_STEPS OBS..." >&2; exit 2; }
[ "$#" -ge 5 ] || usage
SPEC="$1"; SEED="$2"; MAX_SAMPLES="$3"; MAX_STEPS="$4"
shift 4
[ -f "$SPEC" ] || { echo "quint-observe: spec not found: $SPEC" >&2; exit 2; }
QUINT="${QUINT:-npx --no-install quint}"

# Declared observations (top-level `observation name = ...` / `observation name: T = ...`).
declared=$(sed -n 's/^[[:space:]]*observation[[:space:]]\{1,\}\([A-Za-z_][A-Za-z0-9_]*\).*/\1/p' "$SPEC" | LC_ALL=C sort -u)

status=0
for d in $declared; do
  listed=0
  for o in "$@"; do
    if [ "$o" = "$d" ]; then listed=1; break; fi
  done
  if [ "$listed" -eq 0 ]; then
    echo "quint-observe: observation '$d' is declared in $SPEC but not checked (add it to the OBS list)" >&2
    status=1
  fi
done

log_dir="${QUINT_OBSERVE_LOG_DIR:-}"
tmp_log=$(mktemp "${TMPDIR:-/tmp}/quint-observe.XXXXXX")
trap 'rm -f "$tmp_log"' EXIT

ok=0
missed=""
for obs in "$@"; do
  start=$(date +%s)
  # shellcheck disable=SC2086  # QUINT may be a multi-word command
  if $QUINT run "$SPEC" --seed="$SEED" --max-samples="$MAX_SAMPLES" --max-steps="$MAX_STEPS" \
       --observation="$obs" >"$tmp_log" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  secs=$(( $(date +%s) - start ))
  if [ -n "$log_dir" ]; then
    mkdir -p "$log_dir"
    cp "$tmp_log" "$log_dir/$obs.log"
  fi
  if [ "$rc" -eq 0 ]; then
    ok=$((ok + 1))
    printf 'quint-observe: observed     %-28s (%ss)\n' "$obs" "$secs"
  else
    status=1
    missed="$missed $obs"
    printf 'quint-observe: NOT OBSERVED %-28s (exit %s, %ss)\n' "$obs" "$rc" "$secs" >&2
    tail -n 15 "$tmp_log" | sed 's/^/    /' >&2
  fi
done

if [ "$status" -ne 0 ]; then
  echo "quint-observe: FAILED ($ok/$# observed; missing:${missed:- none}) seed=$SEED max-samples=$MAX_SAMPLES max-steps=$MAX_STEPS" >&2
  exit 1
fi
echo "quint-observe: ok ($ok/$# observations reached, seed=$SEED max-samples=$MAX_SAMPLES max-steps=$MAX_STEPS)"
