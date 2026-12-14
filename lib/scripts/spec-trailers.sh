#!/usr/bin/env bash
# spec-trailers.sh BASE [SPEC_PATHS_FILE]
#
# Spec-Change policy check (DESIGN §5.4.3, §7.4). App-agnostic: the spec paths come from
# SPEC_PATHS_FILE (default `.guardrail/spec-paths`, one path prefix per line, `#` comments and
# blank lines ignored; a prefix ending in `/` matches a directory, otherwise it matches that exact
# path or a directory of that name).
#
# Every non-merge commit in BASE..HEAD is checked. A commit FAILS if
#   1. it touches a spec path but has no `Spec-Change:` trailer whose value is exactly one of
#      initial | tightening | weakening | refactor (and exactly one such trailer);
#   2. it touches spec paths and non-spec paths in the same commit (spec changes must be
#      isolated so that the human reviewer sees only the spec diff);
#   3. its `Spec-Change:` is `weakening` but it has no non-empty `Spec-Approved-By:` trailer.
# Trailers are parsed with `git interpret-trailers --parse` (i.e. only the trailer block at the
# end of the message counts). Keys are counted BEFORE values are extracted (case-insensitive, as in
# git), so an empty duplicate (`Spec-Change:` with no value next to a valid one) counts as a second
# trailer. Renames are checked on both the old and the new path (`--no-renames`). Paths are read
# NUL-separated (`git diff-tree -z`), so names with newlines, quotes or non-ASCII bytes are
# classified as they are.
# A `Spec-Change:` trailer on a commit that touches no spec path is reported as a warning only.
#
# Limitations: merge commits are skipped (an "evil merge" that edits spec files during conflict
# resolution is not caught here; CODEOWNERS review covers it). Whether `Spec-Approved-By:` names
# an authorised human is not verified (that is what CODEOWNERS / branch protection are for).
#
# Exit codes: 0 = ok, 1 = policy violation, 2 = usage / git error.
set -euo pipefail

usage() { echo "usage: $0 BASE [SPEC_PATHS_FILE]" >&2; exit 2; }
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
BASE="$1"
SPEC_PATHS_FILE="${2:-.guardrail/spec-paths}"

if [ ! -f "$SPEC_PATHS_FILE" ]; then
  echo "spec-trailers: spec paths file not found: $SPEC_PATHS_FILE" >&2
  exit 2
fi
if ! git rev-parse --verify --quiet "${BASE}^{commit}" >/dev/null; then
  echo "spec-trailers: unknown base revision: $BASE (fetch it first, e.g. actions/checkout with fetch-depth: 0)" >&2
  exit 2
fi

# Load prefixes (strip comments, surrounding whitespace, leading ./).
prefixes=$(sed -e 's/#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's|^\./||' "$SPEC_PATHS_FILE" | grep -v '^$' || true)
if [ -z "$prefixes" ]; then
  echo "spec-trailers: no spec paths in $SPEC_PATHS_FILE (refusing to pass vacuously)" >&2
  exit 2
fi

is_spec_path() {
  local p="$1" pre
  while IFS= read -r pre; do
    case "$pre" in
      */) case "$p" in "$pre"*) return 0 ;; esac ;;
      *)  if [ "$p" = "$pre" ]; then return 0; fi
          case "$p" in "$pre"/*) return 0 ;; esac ;;
    esac
  done <<EOF
$prefixes
EOF
  return 1
}

commits=$(git rev-list --reverse --no-merges "${BASE}..HEAD")
if [ -z "$commits" ]; then
  echo "spec-trailers: no non-merge commits in ${BASE}..HEAD"
  exit 0
fi

PATHS_TMP=$(mktemp "${TMPDIR:-/tmp}/spec-trailers.XXXXXX")
trap 'rm -f "$PATHS_TMP"' EXIT

fail=0
n=0
nspec=0
while IFS= read -r c; do
  n=$((n + 1))
  short=$(git rev-parse --short "$c")
  subject=$(git log -1 --format=%s "$c")
  git diff-tree -z --root --no-commit-id --no-renames --name-only -r "$c" >"$PATHS_TMP" \
    || { echo "spec-trailers: git diff-tree failed for $c" >&2; exit 2; }
  spec_files=""
  other_files=""
  # NUL-separated: a path may contain newlines; `read -d ''` keeps every byte but NUL.
  while IFS= read -r -d '' f; do
    if is_spec_path "$f"; then
      spec_files="${spec_files}${f}"$'\n'
    else
      other_files="${other_files}${f}"$'\n'
    fi
  done <"$PATHS_TMP"

  # Count keys first, then take values (an empty value still counts as an occurrence).
  # Output: line 1 = number of Spec-Change keys, line 2 = number of non-empty Spec-Approved-By
  # values, then one Spec-Change value per line.
  parsed=$(git log -1 --format=%B "$c" | git interpret-trailers --parse | awk '
    {
      i = index($0, ":"); if (i == 0) next
      k = tolower(substr($0, 1, i - 1)); sub(/^[ \t]+/, "", k); sub(/[ \t]+$/, "", k)
      v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
      if (k == "spec-change") { nc++; vals[nc] = v }
      else if (k == "spec-approved-by" && v != "") na++
    }
    END { print nc + 0; print na + 0; for (j = 1; j <= nc; j++) print vals[j] }')
  nchange=$(printf '%s\n' "$parsed" | sed -n 1p)
  napproved=$(printf '%s\n' "$parsed" | sed -n 2p)
  change_values=$(printf '%s\n' "$parsed" | sed -n '3,$p')

  if [ -z "$spec_files" ]; then
    if [ "$nchange" -gt 0 ]; then
      echo "spec-trailers: warning: $short \"$subject\" has Spec-Change: but touches no spec path"
    fi
    continue
  fi

  nspec=$((nspec + 1))
  bad=""
  if [ "$nchange" -eq 0 ]; then
    bad="${bad}  - touches spec paths but has no 'Spec-Change:' trailer (initial|tightening|weakening|refactor)"$'\n'
  elif [ "$nchange" -gt 1 ]; then
    bad="${bad}  - has $nchange 'Spec-Change:' trailers (exactly one required)"$'\n'
  else
    case "$change_values" in
      initial|tightening|refactor) ;;
      weakening)
        if [ "$napproved" -eq 0 ]; then
          bad="${bad}  - 'Spec-Change: weakening' requires a 'Spec-Approved-By: <human>' trailer"$'\n'
        fi
        ;;
      *) bad="${bad}  - invalid 'Spec-Change: $change_values' (expected initial|tightening|weakening|refactor; an empty value is invalid)"$'\n' ;;
    esac
  fi
  if [ -n "$other_files" ]; then
    bad="${bad}  - mixes spec and non-spec paths; split the spec change into its own commit. Non-spec paths:"$'\n'
    bad="${bad}$(printf '%s' "$other_files" | sed 's/^/      /')"$'\n'
  fi

  if [ -n "$bad" ]; then
    fail=1
    echo "spec-trailers: FAIL $short \"$subject\""
    echo "    spec paths: $(printf '%s' "$spec_files" | tr '\n' ' ')"
    printf '%s' "$bad"
  else
    echo "spec-trailers: ok   $short \"$subject\" (Spec-Change: $change_values)"
  fi
done <<EOF
$commits
EOF

if [ "$fail" -ne 0 ]; then
  echo "spec-trailers: FAILED (see DESIGN §7.4 / AGENTS.md)" >&2
  exit 1
fi
echo "spec-trailers: ok ($n commits checked, $nspec touch spec paths)"
