#!/usr/bin/env bash
# lean-forbidden.sh DIR...
#
# Syntactic guard for Lean sources (DESIGN §5.4.3, §7.1 rule 4). App-agnostic: it only takes
# directories (Lake package roots). Every `*.lean` file under each DIR is scanned, skipping `.lake/`
# (build outputs and fetched dependencies) and `lake-packages/`.
#
# `make lean` runs this BEFORE `lake build`: elaborating a Lean file can execute code (`#eval`,
# `initialize`, elaborator / macro extensions), so anything that could run at build time and
# tamper with the later gates must be rejected before any agent-written file is elaborated. The
# semantic gate is `guardrail-audit` (lib/lean/GuardrailAudit.lean), which runs after the build on
# the produced .olean files.
#
# Each file is tokenised by lean-forbidden.awk the way Lean's tokenizer does (comments, strings with
# escapes and interpolation holes, raw strings `r#"..."#`, char literals, identifiers, numerals);
# comments and literal contents are blanked before matching, and anything the lexer cannot classify
# exactly like Lean (invalid escapes, unterminated literals / comments at EOF, ambiguous forms) is
# rejected as `forbidden \`lexer\``. See the header of lean-forbidden.awk for the rules. Tokens are
# matched as whole identifier components (`.` separates components, so `Lean.ofReduceBool` matches
# `ofReduceBool`).
#
# Package-level:
#   * a `lakefile.lean` in a DIR is forbidden (it is Lean code run by every `lake` invocation;
#     only the declarative `lakefile.toml` is allowed).
#   * `lakefile.toml` may only use an allow-list of tables and keys (anything else — e.g.
#     `moreLinkArgs`, `moreLeanArgs`, `weakLeanArgs`, `leanOptions` (could set
#     `debug.skipKernelTC`), `extern_lib`, `plugins`, `precompileModules`, `git` requires,
#     `[[script]]` — is rejected):
#       top level:     name version defaultTargets
#       [[require]]:   name path
#       [[lean_lib]]:  name roots
#       [[lean_exe]]:  name root supportInterpreter
#     One `key = value` per line; multi-line values and inline tables are rejected.
#
# Forbidden in every file:
#   sorry, sorryAx, admit, native_decide, native (`decide +native`, `(native := true)`),
#   ofReduceBool, ofReduceNat, implemented_by, extern, axiom (anywhere, incl. `private axiom`),
#   unsafe, debug.skipKernelTC, `set_option debug.*`
# Forbidden additionally in spec directories (path component $GUARDRAIL_LEAN_SPEC_DIR, default
# `Spec`): partial, opaque
# Forbidden in every file that is not a meta file (see below), i.e. all app / agent-owned code:
#   * syntax / elaboration extensions and build-time code execution:
#     macro_rules elab_rules macro elab syntax notation infix infixl infixr prefix postfix
#     declare_syntax_cat initialize builtin_initialize meta export #eval #eval! run_cmd run_elab
#     run_meta run_tac by_elab simproc dsimproc builtin_simproc builtin_dsimproc
#   * attributes other than the allow-list below (in `@[...]` and `attribute [...]`; an
#     `attribute` command must open its `[` on the same line):
#     simp reducible irreducible semireducible inline noinline specialize nospecialize
#     macro_inline always_inline instance default_instance match_pattern ext
#     induction_eliminator cases_eliminator elab_as_elim csimp congr refl symm trans grind
#     deprecated inherit_doc coe norm_cast expose
#     (`local` / `scoped` / `-` prefixes are skipped; e.g. init, extern, export, macro,
#     command_elab, term_elab, tactic, delab, app_unexpander, env_extension are rejected)
#   * imports of the meta-programming framework: `Lean` and `Lean.*` except `Lean.Data.Json`
#     and `Lean.Data.Json.*`; `Lake` and `Lake.*`; and the meta files' own modules.
#
# Meta files ($GUARDRAIL_LEAN_META_FILES, space-separated paths exactly as found under the DIRs,
# default: the human-owned audit driver `lib/lean/Guardrail/Audit.lean lib/lean/GuardrailAudit.lean`)
# are exempt from the last group only.
#
# Exit codes: 0 = clean, 1 = forbidden token found (or a DIR contains no .lean file, or a
#             lakefile.lean exists), 2 = usage error.
# Works with bash 3.2 + BSD awk (macOS) and GNU tools (Linux).
set -euo pipefail

usage() { echo "usage: $0 DIR..." >&2; exit 2; }
[ "$#" -ge 1 ] || usage

SPEC_DIR="${GUARDRAIL_LEAN_SPEC_DIR:-Spec}"
AWK="$(cd "$(dirname "$0")" && pwd)/lean-forbidden.awk"
KWFILE="$(dirname "$AWK")/lean-keywords.txt"
[ -f "$AWK" ] && [ -f "$KWFILE" ] || { echo "lean-forbidden: missing $AWK or $KWFILE" >&2; exit 2; }
META_FILES="${GUARDRAIL_LEAN_META_FILES:-lib/lean/Guardrail/Audit.lean lib/lean/GuardrailAudit.lean}"

# Module names of the meta files (path relative to its DIR, without `.lean`, `/` -> `.`).
META_MODS=""
for dir in "$@"; do
  for mf in $META_FILES; do
    case "$mf" in
      "${dir%/}"/*.lean)
        rel="${mf#"${dir%/}"/}"; rel="${rel%.lean}"
        META_MODS="$META_MODS $(printf '%s' "$rel" | tr '/' '.')" ;;
    esac
  done
done

status=0
nfiles=0
for dir in "$@"; do
  if [ ! -d "$dir" ]; then
    echo "lean-forbidden: not a directory: $dir" >&2
    exit 2
  fi
  if [ -e "$dir/lakefile.lean" ]; then
    echo "$dir/lakefile.lean: forbidden: a Lean lakefile runs arbitrary code on every lake invocation (use lakefile.toml)"
    status=1
  fi
  if [ -e "$dir/lakefile.toml" ]; then
    out=$(awk -v F="$dir/lakefile.toml" '
      function bad(msg) { printf "%s:%d: forbidden %s: %s\n", F, NR, msg, $0 }
      BEGIN { tbl = "" }
      {
        line = $0; q = 0; t = ""
        for (i = 1; i <= length(line); i++) {
          c = substr(line, i, 1)
          if (c == "\"") q = !q
          if (c == "#" && !q) break
          t = t c
        }
        gsub(/^[ \t]+|[ \t]+$/, "", t)
        if (t == "") next
        if (t ~ /^\[/) {
          if (t == "[[require]]") tbl = "require"
          else if (t == "[[lean_lib]]") tbl = "lean_lib"
          else if (t == "[[lean_exe]]") tbl = "lean_exe"
          else { bad("lakefile.toml table"); tbl = "?" }
          next
        }
        if (t !~ /^[A-Za-z_][A-Za-z0-9_]*[ \t]*=[ \t]*[^ \t{]/) { bad("lakefile.toml line (one key = value per line)"); next }
        k = t; sub(/[ \t]*=.*/, "", k)
        v = t; sub(/^[^=]*=[ \t]*/, "", v)
        if (v ~ /^\[/ && v !~ /\]$/) { bad("lakefile.toml multi-line value"); next }
        ok = 0
        if (tbl == "" && (k == "name" || k == "version" || k == "defaultTargets")) ok = 1
        if (tbl == "require" && (k == "name" || k == "path")) ok = 1
        if (tbl == "lean_lib" && (k == "name" || k == "roots")) ok = 1
        if (tbl == "lean_exe" && (k == "name" || k == "root" || k == "supportInterpreter")) ok = 1
        if (!ok) bad("lakefile.toml key `" k "`" (tbl == "" ? "" : " in [[" tbl "]]"))
      }' "$dir/lakefile.toml")
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      status=1
    fi
  fi
  files=$(find "$dir" \( -name .lake -o -name lake-packages -o -name .git \) -prune -o -type f -name '*.lean' -print | LC_ALL=C sort)
  if [ -z "$files" ]; then
    echo "lean-forbidden: no .lean files under $dir (refusing to pass vacuously)" >&2
    status=1
    continue
  fi
  while IFS= read -r f; do
    nfiles=$((nfiles + 1))
    is_spec=0
    case "/$f/" in
      */"$SPEC_DIR"/*) is_spec=1 ;;
    esac
    is_meta=0
    for mf in $META_FILES; do
      [ "$f" = "$mf" ] && is_meta=1
    done
    # awk prints one line per violation (lexer errors included); nothing on clean input.
    out=$(LC_ALL=C awk -f "$AWK" -v kwfile="$KWFILE" -v file="$f" -v is_spec="$is_spec" -v is_meta="$is_meta" -v meta_mods="$META_MODS" "$f")
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      status=1
    fi
  done <<EOF
$files
EOF
done

if [ "$status" -eq 0 ]; then
  echo "lean-forbidden: ok ($nfiles files under: $*)"
else
  echo "lean-forbidden: FAILED" >&2
fi
exit "$status"
