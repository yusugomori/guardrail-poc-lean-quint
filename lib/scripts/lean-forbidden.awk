# lean-forbidden.awk — lexer + token checks for one Lean file (used by lean-forbidden.sh).  [H:gate]
#
#   LC_ALL=C awk -f lean-forbidden.awk -v file=F -v is_spec=0|1 -v is_meta=0|1 -v meta_mods="A B" F
#
# Prints one line per violation (`F:LINE: forbidden ...`); prints nothing on clean input.
#
# Why a real lexer (DESIGN §11, A9): the guard runs BEFORE `lake build`, and whatever Lean reads
# as code can run at build time. So the guard must split the file into code / comments / literals
# exactly as Lean's tokenizer does (Lean/Parser/Basic.lean, toolchain in lean-toolchain), and must
# REJECT anything it cannot classify the same way. The rules mirrored here:
#   * comments: `--` to end of line; `/- ... -/` nested (also `/--`, `/-!`). `--` / `/-` right after
#     a symbol character is rejected (a longer symbol token such as `<-` or `//` may swallow the
#     first character, so Lean would not see a comment there).
#   * string "...": escapes \\ \" \' \n \t \r \xHH \uHHHH and the string gap `\` newline; anything
#     else is rejected (Lean's error recovery resumes INSIDE the literal after a lexical error, so
#     an invalid escape would turn the rest of the string into code).
#   * interpolated strings (after `ident!` such as s! f! m! println!, or `throwError`): `{ ... }` is
#     code (nesting tracked). A `{` in a string whose kind cannot be told (after `]`, as with
#     `trace[c] "..."`, or in a file using `throwErrorAt`) is rejected.
#   * raw strings r"..." / r#"..."# (any number of #): no escapes; they end at `"` followed by the
#     same number of `#`. `` `r"`` (name literal vs raw string) is rejected as ambiguous.
#   * char literals at a token start: one code point or one escape, then `'`; `''` is rejected.
#   * identifiers (incl. «escaped» parts and `.` continuations), using Lean's isIdFirst/isIdRest
#     (letter-like and subscript ranges), and numerals (0x/0b/0o, `_` separators, scientific), so
#     that a `'` or `r"` right after them is classified like Lean does.
#   * an unterminated string / raw string / char literal / comment / «identifier» at EOF, a CR, or
#     invalid UTF-8 is rejected.
#   * symbol tokens that swallow a following `'` (`]'`, `×'`, `Σ'`, `⊕'`) are kept whole.
#   * the whole file is checked first for CR bytes and invalid UTF-8 (also inside literals/comments).
# Error recovery after a parse error inside an interpolation hole `{ ... }` resumes there and reads
# the rest of the string as code (verified with lean v4.36). The file then fails to build, but code
# before the failure (e.g. `#eval`) has already run. So a hole that MAY fail to parse starts an
# "alternative view" lexed from the hole as plain code; alternative views are checked for the
# build-time execution rules only (the meta-programming list, `#eval`, attributes, native
# evaluation), which is what the lexical guard alone defends (DESIGN §11.4).
# A hole cannot fail to parse when it is in a small "safe" term grammar (identifiers that are not
# keyword tokens — lean-keywords.txt —, `.field`, `.1`, `[i]` / `[i]!`, `[a, b]`, numerals, plain strings,
# name literals, parenthesised applications separated by spaces); such holes get no alternative
# view, so an ordinary `s!"{n} items"` followed by `"syntax"` is not misread. Alternative views
# stop as soon as they reach a top-level state some earlier view has already lexed (same position
# and context), so the work stays linear in practice.

function idch(ch) { return ch ~ /[A-Za-z0-9_!?']/ }
# whole-identifier-component match of w in s (`.` is a separator)
function hasword(s, w,    p, base, before, after) {
  base = 0
  while ((p = index(substr(s, base + 1), w)) > 0) {
    p += base
    before = (p > 1) ? substr(s, p - 1, 1) : ""
    after = substr(s, p + length(w), 1)
    if (!(before != "" && idch(before)) && !(after != "" && idch(after)))
      return 1
    base = p
  }
  return 0
}

# ---------------------------------------------------------------- code points (UTF-8, bytes) --
function cp_at(p,    b0, b1, b2, b3) {
  CPLEN = 1
  if (p > N) return -1
  b0 = ORD[sc(p, 1)]
  if (b0 < 128) return b0
  if (b0 >= 194 && b0 <= 223) {
    b1 = ORD[sc(p + 1, 1)]
    if (b1 < 128 || b1 > 191) return -2
    CPLEN = 2; return (b0 - 192) * 64 + (b1 - 128)
  }
  if (b0 >= 224 && b0 <= 239) {
    b1 = ORD[sc(p + 1, 1)]; b2 = ORD[sc(p + 2, 1)]
    if (b1 < 128 || b1 > 191 || b2 < 128 || b2 > 191) return -2
    CPLEN = 3; return (b0 - 224) * 4096 + (b1 - 128) * 64 + (b2 - 128)
  }
  if (b0 >= 240 && b0 <= 244) {
    b1 = ORD[sc(p + 1, 1)]; b2 = ORD[sc(p + 2, 1)]; b3 = ORD[sc(p + 3, 1)]
    if (b1 < 128 || b1 > 191 || b2 < 128 || b2 > 191 || b3 < 128 || b3 > 191) return -2
    CPLEN = 4; return (b0 - 240) * 262144 + (b1 - 128) * 4096 + (b2 - 128) * 64 + (b3 - 128)
  }
  return -2
}
# Init/Meta/Defs.lean (v4.36): isLetterLike, isSubScriptAlnum, isIdFirst, isIdRest
function letterlike(c) {
  return (c >= 945 && c <= 969 && c != 955) || (c >= 913 && c <= 937 && c != 928 && c != 931) ||
         (c >= 970 && c <= 1019) || (c >= 7936 && c <= 8190) || (c >= 8448 && c <= 8527) ||
         (c >= 119964 && c <= 120223) || (c >= 192 && c <= 255 && c != 215 && c != 247) ||
         (c >= 256 && c <= 383)
}
function subalnum(c) { return (c >= 8320 && c <= 8329) || (c >= 8336 && c <= 8348) || (c >= 7522 && c <= 7530) || c == 11388 }
function id_first(c) { return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || letterlike(c) }
function id_rest(c) { return id_first(c) || (c >= 48 && c <= 57) || c == 39 || c == 33 || c == 63 || subalnum(c) }
# Source access. The file is kept as lines (LNL[l] = line l with its "\n", starting at offset
# LS[l]); substr() on one long string costs O(length) per call in BWK awk, which made the lexer
# quadratic in the file size. sc(p, n) = the n bytes at offset p (may cross lines).
function sc(p, n,    r, l, off) {
  if (p < 1 || p > N || n <= 0) return ""
  if (!(p >= LS[CL] && p < LS[CL + 1])) CL = line_of(p)
  off = p - LS[CL] + 1
  r = substr(LNL[CL], off, n)
  for (l = CL + 1; length(r) < n && l <= NL; l++) r = r substr(LNL[l], 1, n - length(r))
  return r
}
function find_from(p, needle,    l, off, k) {   # first offset >= p of needle (no "\n" in it), or 0
  if (p < 1 || p > N) return 0
  l = line_of(p); off = p - LS[l] + 1
  for (; l <= NL; l++) {
    k = index(substr(LNL[l], off), needle)
    if (k) return LS[l] + off - 1 + k - 1
    off = 1
  }
  return 0
}
function is_lguil(p) { return sc(p, 2) == "\302\253" }   # «
function raw_start(q) { while (sc(q, 1) == "#") q++; return sc(q, 1) == "\"" }

# --------------------------------------------------------------------------- output (views) --
# Every consumed byte is emitted exactly once (copied or blanked; newlines always kept), so the
# view is line-aligned with the source.
function emit(ch) {
  if (ch == "\n") { VL[VLINE] = CUR; if (CUR ~ /[^ \t]/) PREVNB = CUR; VLINE++; CUR = "" }
  else CUR = CUR ch
}
function take(n, copy,    k, ch) {
  for (k = 0; k < n; k++) {
    ch = sc(P, 1)
    if (ch == "\n" || copy) emit(ch); else emit(" ")
    P++
  }
}
function line_of(p,    lo, hi, mid) {
  lo = 1; hi = NL
  while (lo < hi) { mid = int((lo + hi + 1) / 2); if (LS[mid] <= p) lo = mid; else hi = mid - 1 }
  return lo
}
function lexerr(lit, at, msg) {
  if (ABORT) return
  ABORT = 1
  if (VIEW == 0) { ERRLINE = line_of(at); ERRMSG = msg }
  else { queue_alt(lit + 1); queue_alt(at) }
}
function queue_alt(p) {
  if (p < 1 || p > N || (p in ALTSEEN)) return
  ALTSEEN[p] = 1; ALTQ[++NALTQ] = p
}

# ------------------------------------------------------------------------------------ lexer --
# Resync of alternative views. The lexer's state at a top-level position is P, THROWAT, whether a
# comment just ended (CMTEND) and how a string starting here would be classified (the only use of
# the preceding output); from equal states two views lex identically. An alternative view stops at
# a state an earlier view has lexed (that view checked the rest), unless it has an `@[` /
# `attribute [` open, which changes how the rest is checked; then it runs to the end.
function attr_open(    lno, s, q, n, ch, inattr, adepth) {
  inattr = 0; adepth = 0
  for (lno = VIEWL0; lno <= VLINE; lno++) {
    s = (lno == VLINE) ? CUR : VL[lno]
    n = length(s)
    for (q = 1; q <= n; q++) {
      ch = substr(s, q, 1)
      if (!inattr) {
        if (substr(s, q, 2) == "@[") { inattr = 1; adepth = 1; q++; continue }
        if (substr(s, q, 9) == "attribute" && (q == 1 || !idch(substr(s, q - 1, 1))) && match(substr(s, q + 9), /^[ \t]*\[/)) {
          inattr = 1; adepth = 1; q += 8 + RLENGTH; continue
        }
      } else if (ch == "[") adepth++
      else if (ch == "]") { adepth--; if (adepth == 0) inattr = 0 }
    }
  }
  return inattr
}
function lex_code(stop_brace,    depth, c, c2, cp, pc, pcp, t, key) {
  depth = 0
  while (P <= N && !ABORT) {
    if (!stop_brace) {
      key = P SUBSEP THROWAT SUBSEP (P == CMTEND) SUBSEP classify_string()
      if (key in TOPSEEN) {
        if (VIEW > 0 && !NOMERGE) { if (!attr_open()) return; NOMERGE = 1 }
      } else TOPSEEN[key] = 1
    }
    c = sc(P, 1); c2 = sc(P, 2)
    if (c == "\r") { lexerr(P, P, "carriage return (CR) in a Lean source"); return }
    if (c2 == "--" || c2 == "/-") {
      pc = (P > 1 && P != CMTEND) ? sc(P - 1, 1) : " "
      if (!(pc ~ /[ \t\n"'(),\[\]{}A-Za-z0-9_!?]/)) {
        pcp = 0
        if (ORD[pc] >= 128) { t = P - 1; while (t > 1 && ORD[sc(t, 1)] >= 128 && ORD[sc(t, 1)] < 192) t--; pcp = cp_at(t); pcp = (pcp >= 0 && id_rest(pcp)) }
        if (!pcp) { lexerr(P, P, "`" c2 "` right after a symbol character (cannot tell whether it starts a comment); add a space"); return }
      }
      if (c2 == "--") { while (P <= N && sc(P, 1) != "\n") take(1, 0); CMTEND = P; continue }
      lex_block_comment(); CMTEND = P; continue
    }
    if (c == "\"") { lex_string(P, classify_string()); continue }
    if (c == "'") {
      if (sc(P + 1, 1) == "'") { lexerr(P, P, "`''` (not a character literal)"); return }
      lex_char(); continue
    }
    if (c ~ /[0-9]/) { lex_number(); continue }
    if (c == "`") {
      cp = cp_at(P + 1)
      if ((cp >= 0 && id_first(cp)) || is_lguil(P + 1)) {
        if (sc(P + 1, 1) == "r" && raw_start(P + 2)) { lexerr(P, P, "`` `r\" `` (name literal or raw string?)"); return }
        take(1, 1); lex_ident(); continue
      }
      take(1, 1); continue
    }
    if (c == "r" && raw_start(P + 1)) { lex_raw(); continue }
    cp = cp_at(P)
    if (cp == -2) { lexerr(P, P, "invalid UTF-8"); return }
    if (id_first(cp) || is_lguil(P)) { lex_ident(); continue }
    if (stop_brace) {
      if (c == "{") depth++
      else if (c == "}") { if (depth == 0) return; depth-- }
    }
    # symbol tokens ending in `'` (Lean's longest match): `]'`, `×'`, `Σ'`, `⊕'`
    if (sc(P + CPLEN, 1) == "'" && (c == "]" || cp == 215 || cp == 931 || cp == 8853)) { take(CPLEN + 1, 1); continue }
    take(CPLEN, 1)
  }
}

function lex_block_comment(    st, nest, c2) {
  st = P
  if (sc(P, 3) == "/--" || sc(P, 3) == "/-!") take(3, 0); else take(2, 0)
  nest = 1
  while (1) {
    if (P > N) { lexerr(st, st, "unterminated comment"); return }
    c2 = sc(P, 2)
    if (c2 == "-/") { take(2, 0); if (--nest == 0) return; continue }
    if (c2 == "/-") { take(2, 0); nest++; continue }
    take(1, 0)
  }
}

function lex_ident(    cp, q, st) {
  st = P
  while (1) {
    if (is_lguil(P)) {
      q = find_from(P + 2, "\302\273"); if (q) q = q - (P + 2) + 1
      if (!q) { lexerr(P, P, "unterminated identifier escape «"); return }
      take(2 + q - 1 + 2, 1)
    } else {
      cp = cp_at(P); take(CPLEN, 1)
      while (P <= N) { cp = cp_at(P); if (cp >= 0 && id_rest(cp)) take(CPLEN, 1); else break }
    }
    if (sc(P, 1) == ".") {
      cp = cp_at(P + 1)
      if ((cp >= 0 && id_first(cp)) || is_lguil(P + 1)) { take(1, 1); continue }
    }
    break
  }
  if (sc(st, P - st) == "throwErrorAt") THROWAT = 1
}

function take_digits(cls, need,    c) {
  while (P <= N) {
    c = sc(P, 1)
    if (c == "_") { need = 1; take(1, 1) }
    else if (c ~ cls) { need = 0; take(1, 1) }
    else break
  }
  return !need
}
function lex_number(    st, t, q, bare, c) {
  st = P
  # after `.`: a projection index (`h.1.symm`, Lean's fieldIdxFn), digits only
  if (P > 1 && sc(P - 1, 1) == ".") { while (sc(P, 1) ~ /[0-9]/) take(1, 1); return }
  if (sc(P, 1) == "0" && sc(P + 1, 1) ~ /[bBoOxX]/) {
    t = sc(P + 1, 1); take(2, 1)
    if (!take_digits(t ~ /[bB]/ ? "[01]" : t ~ /[oO]/ ? "[0-7]" : "[0-9a-fA-F]", 1)) { lexerr(st, P, "malformed numeric literal"); return }
    return
  }
  if (!take_digits("[0-9]", 0)) { lexerr(st, P, "malformed numeric literal"); return }
  c = sc(P, 1)
  if (c == "." && sc(P + 1, 1) == ".") return
  if (c != "." && c != "e" && c != "E") return
  bare = 0
  if (c == ".") {
    if (sc(P + 1, 1) ~ /[0-9]/) { take(1, 1); if (!take_digits("[0-9]", 0)) { lexerr(st, P, "malformed numeric literal"); return } }
    else { take(1, 1); bare = 1 }
  }
  c = sc(P, 1)
  if (c == "e" || c == "E") {
    q = P + 1; if (sc(q, 1) ~ /[-+]/) q++
    if (!(sc(q, 1) ~ /[0-9]/)) { lexerr(st, P, "missing exponent digits in a scientific literal"); return }
    take(q - P, 1)
    if (!take_digits("[0-9]", 0)) { lexerr(st, P, "malformed numeric literal"); return }
  } else if (bare && ((cp_at(P) >= 0 && id_first(cp_at(P))) || is_lguil(P))) {
    lexerr(st, st, "identifier right after a decimal point"); return
  }
}

# `\` escape at P. in_string: allow the string gap; interp: allow `\{`. Returns 0 on error.
function lex_escape(lit, in_string, interp,    c, k) {
  take(1, 0)
  c = sc(P, 1)
  if (c == "\\" || c == "\"" || c == "'" || c == "r" || c == "n" || c == "t" || (interp && c == "{")) { take(1, 0); return 1 }
  if (c == "x" || c == "u") {
    take(1, 0)
    for (k = 0; k < (c == "x" ? 2 : 4); k++) {
      if (!(sc(P, 1) ~ /[0-9a-fA-F]/)) { lexerr(lit, P, "invalid hexadecimal escape"); return 0 }
      take(1, 0)
    }
    return 1
  }
  if (in_string && c == "\n") {
    take(1, 0)
    while (P <= N && sc(P, 1) ~ /[ \t\n]/) {
      if (sc(P, 1) == "\n") { lexerr(lit, P, "additional newline in a string gap"); return 0 }
      take(1, 0)
    }
    return 1
  }
  lexerr(lit, P, "invalid escape sequence"); return 0
}

function lex_char(    st, cp) {
  st = P; take(1, 1)
  if (P > N) { lexerr(st, st, "unterminated character literal"); return }
  if (sc(P, 1) == "\\") { if (!lex_escape(st, 0, 0)) return }
  else {
    cp = cp_at(P)
    if (cp < 0) { lexerr(st, P, "invalid UTF-8"); return }
    take(CPLEN, 0)
  }
  if (sc(P, 1) != "'") { lexerr(st, P, "malformed character literal"); return }
  take(1, 1)
}

# 1 = interpolated, 0 = plain, 2 = cannot tell (only matters if the string contains `{`).
# Heads that take `interpolatedStr` (Init/Lean v4.36): s! f! m! println! throwError, and in Lean
# reportIssue! reportDbgIssue! reportEMatchIssue!; `]` ends `trace[c]` / `Macro.trace[c]`.
# Any other `ident!` (panic!, assert!, get!, ...) takes a plain term, so it is "cannot tell".
function classify_string(    t, w, pre) {
  t = CUR; sub(/[ \t]+$/, "", t)
  if (t == "") { t = PREVNB; sub(/[ \t]+$/, "", t) }
  if (t ~ /\]$/ || THROWAT) return 2
  if (!match(t, /[A-Za-z0-9_.'!?]+$/)) return 0
  w = substr(t, RSTART); pre = (RSTART > 1) ? substr(t, RSTART - 1, 1) : ""
  if (pre != "" && ORD[pre] >= 128) return (w ~ /!$/ || w == "throwError") ? 2 : 0
  if (w == "s!" || w == "f!" || w == "m!" || w == "println!" || w == "throwError" ||
      w == "reportIssue!" || w == "reportDbgIssue!" || w == "reportEMatchIssue!") return 1
  if (w ~ /!$/) return 2
  return 0
}

# ---- safe interpolation holes (see header) ----
function sh_ident(    st, w) {
  if (!(substr(HT, HP, 1) ~ /[A-Za-z_]/)) return 0
  st = HP; HP++
  while (substr(HT, HP, 1) ~ /[A-Za-z0-9_'!?]/) HP++
  while (substr(HT, HP, 1) == "." && substr(HT, HP + 1, 1) ~ /[A-Za-z_]/) {
    HP += 2; while (substr(HT, HP, 1) ~ /[A-Za-z0-9_'!?]/) HP++
  }
  w = substr(HT, st, HP - st)
  return !((w in KW) || (w in KWPREFIX))
}
function sh_atom(    c, q) {
  c = substr(HT, HP, 1)
  if (c == "(") {
    HP++; while (substr(HT, HP, 1) == " ") HP++
    if (!sh_app()) return 0
    while (substr(HT, HP, 1) == " ") HP++
    if (substr(HT, HP, 1) != ")") return 0
    HP++
  } else if (c == "[") {                                  # list literal [a, b]
    HP++; while (substr(HT, HP, 1) == " ") HP++
    if (substr(HT, HP, 1) != "]") {
      while (1) {
        if (!sh_app()) return 0
        while (substr(HT, HP, 1) == " ") HP++
        if (substr(HT, HP, 1) != ",") break
        HP++; while (substr(HT, HP, 1) == " ") HP++
      }
      if (substr(HT, HP, 1) != "]") return 0
    }
    HP++
  } else if (c == "." && substr(HT, HP + 1, 1) ~ /[A-Za-z_]/) {
    HP++; if (!sh_ident()) return 0
  } else if (c ~ /[0-9]/) {
    while (substr(HT, HP, 1) ~ /[0-9]/) HP++
    return !(substr(HT, HP, 1) ~ /[.A-Za-z_'\[]/)        # no postfix / suffix after a numeral
  } else if (c == "\"") {
    q = index(substr(HT, HP + 1), "\"")
    if (!q || substr(HT, HP + 1, q - 1) ~ /[\\{\n]/) return 0
    HP += q + 1
  } else if (c == "`") {
    HP++; if (!sh_ident()) return 0
  } else if (!sh_ident()) return 0
  while (1) {                                             # postfix: .ident  .N  [app]  [app]!
    c = substr(HT, HP, 1)
    if (c == "." && substr(HT, HP + 1, 1) ~ /[A-Za-z_]/) { HP++; if (!sh_ident()) return 0; continue }
    if (c == "." && substr(HT, HP + 1, 1) ~ /[0-9]/) { HP++; while (substr(HT, HP, 1) ~ /[0-9]/) HP++; continue }
    if (c == "[") {
      HP++; if (!sh_app()) return 0
      if (substr(HT, HP, 1) != "]") return 0
      HP++; if (substr(HT, HP, 1) ~ /[!?]/) HP++
      continue
    }
    break
  }
  return 1
}
function sh_app(    save) {
  if (!sh_atom()) return 0
  while (1) {
    save = HP
    if (substr(HT, HP, 1) != " ") return 1
    while (substr(HT, HP, 1) == " ") HP++
    if (substr(HT, HP, 1) ~ /[),\]]/ || HP > length(HT)) { HP = save; return 1 }
    if (!sh_atom()) return 0
  }
}
function safe_hole(t) {
  HT = t; HP = 1
  while (substr(HT, HP, 1) == " ") HP++
  if (!sh_app()) return 0
  while (substr(HT, HP, 1) == " ") HP++
  return HP > length(HT)
}

function lex_string(st, kind,    c, hs) {
  take(1, 1)
  while (!ABORT) {
    if (P > N) { lexerr(st, st, "unterminated string literal"); return }
    c = sc(P, 1)
    if (c == "\"") { take(1, 1); return }
    if (c == "\\") { if (!lex_escape(st, 1, kind == 1)) return; continue }
    if (c == "{" && kind == 1) {
      take(1, 1)
      hs = P
      lex_code(1)
      if (ABORT) return
      if (sc(P, 1) != "}") { lexerr(st, P, "unterminated interpolation `{`"); return }
      if (!safe_hole(sc(hs, P - hs))) queue_alt(hs)
      take(1, 1); continue
    }
    if (c == "{" && kind == 2) { lexerr(st, P, "`{` in a string literal that may be interpolated (after `]` or in a file using throwErrorAt); use \\x7b"); return }
    take(1, 0)
  }
}

function lex_raw(    st, n, cl, k) {
  st = P; take(1, 1); n = 0
  while (sc(P, 1) == "#") { take(1, 1); n++ }
  take(1, 1)
  cl = "\""; for (k = 0; k < n; k++) cl = cl "#"
  k = find_from(P, cl); if (k) k = k - P + 1
  if (!k) { lexerr(st, st, "unterminated raw string literal"); return }
  take(k - 1, 0); take(length(cl), 1)
}

# Lex one view from position p (in plain code) to EOF; the view is VL[line_of(p)..].
function lex_view(p, view,    k, l0) {
  for (k in VL) delete VL[k]
  VIEW = view; ABORT = 0; THROWAT = 0; CMTEND = 0; P = p; NOMERGE = 0
  l0 = line_of(p); VLINE = l0; VIEWL0 = l0; CUR = ""; PREVNB = ""
  for (k = LS[l0]; k < p; k++) CUR = CUR " "
  lex_code(0)
  if (CUR != "") { VL[VLINE] = CUR }   # partial last line (EOF without newline, resync, error)
  return l0
}

# ----------------------------------------------------------------------------------- checks --
function report(lno, rule) {
  if ((lno SUBSEP rule) in REPORTED) return
  REPORTED[lno, rule] = 1
  printf "%s:%d: forbidden `%s`: %s\n", file, lno, rule, L[lno]
}
function trim(x) { sub(/^[ \t]+/, "", x); sub(/[ \t]+$/, "", x); return x }
# one comma-separated entry of an attribute list
function attr_entry(lno, e,    n, toks, i, name) {
  e = trim(e)
  if (e == "") return
  n = split(e, toks, /[ \t(]+/)
  name = ""
  for (i = 1; i <= n; i++) {
    if (toks[i] == "" || toks[i] == "local" || toks[i] == "scoped") continue
    name = toks[i]; break
  }
  sub(/^-/, "", name)
  if (!(name in allowed_attr)) report(lno, "attribute " name)
}
# alt = 1: alternative (error-recovery) view, build-time execution rules only
function check_view(l0, alt,    lno, s, k, t, ni, imps, m, L2, p, ch, rest, inattr, adepth, entry) {
  inattr = 0; adepth = 0; entry = ""
  for (lno = l0; lno <= VLINE && lno <= NL; lno++) {   # only the lines this view lexed
    if (!(lno in VL)) continue
    s = VL[lno]
    if (!alt) {
      if (hasword(s, "sorry")) report(lno, "sorry")
      if (hasword(s, "sorryAx")) report(lno, "sorryAx")
      if (hasword(s, "admit")) report(lno, "admit")
      if (hasword(s, "implemented_by")) report(lno, "implemented_by")
      if (hasword(s, "extern")) report(lno, "@[extern]")
      if (hasword(s, "axiom")) report(lno, "axiom")
      if (hasword(s, "unsafe")) report(lno, "unsafe")
      if (index(s, "skipKernelTC") > 0) report(lno, "debug.skipKernelTC")
      if (s ~ /set_option[ \t]+debug\./) report(lno, "set_option debug.*")
      if (is_spec == 1) {
        if (hasword(s, "partial")) report(lno, "partial def (spec dir)")
        if (hasword(s, "opaque")) report(lno, "opaque (spec dir)")
      }
    }
    if (hasword(s, "native_decide")) report(lno, "native_decide")
    if (hasword(s, "native")) report(lno, "native evaluation")
    if (hasword(s, "ofReduceBool")) report(lno, "ofReduceBool")
    if (hasword(s, "ofReduceNat")) report(lno, "ofReduceNat")
    if (is_meta == 1) continue
    # ---- app / agent-owned code: no syntax extension, no build-time code execution ----
    for (k = 1; k <= nm; k++) if (hasword(s, metaw[k])) report(lno, metaw[k])
    if (index(s, "#eval") > 0) report(lno, "#eval")
    # imports
    if (s ~ /^[ \t]*((public|private|meta)[ \t]+)*import[ \t]/) {
      t = s
      sub(/^[ \t]*((public|private|meta)[ \t]+)*import[ \t]+/, "", t)
      ni = split(t, imps, /[ \t]+/)
      for (k = 1; k <= ni; k++) {
        m = imps[k]
        if (m == "" || m == "all") continue
        if ((m == "Lean" || m ~ /^Lean\./) && m != "Lean.Data.Json" && m !~ /^Lean\.Data\.Json\./)
          report(lno, "import " m " (meta-programming framework)")
        if (m == "Lake" || m ~ /^Lake\./) report(lno, "import " m)
        if (m in meta_mod) report(lno, "import " m " (audit driver)")
      }
    }
    # attributes: `@[ ... ]` (may span lines) and `attribute [ ... ]`
    if (!inattr && hasword(s, "attribute") && s !~ /(^|[^A-Za-z0-9_.])attribute[ \t]*\[/)
      report(lno, "attribute command without `[` on the same line")
    L2 = length(s); p = 1
    while (p <= L2) {
      ch = substr(s, p, 1)
      if (!inattr) {
        if (substr(s, p, 2) == "@[") { inattr = 1; adepth = 1; entry = ""; p += 2; continue }
        if (substr(s, p, 9) == "attribute" && (p == 1 || !idch(substr(s, p - 1, 1)))) {
          rest = substr(s, p + 9)
          if (match(rest, /^[ \t]*\[/)) {
            inattr = 1; adepth = 1; entry = ""; p = p + 9 + RLENGTH; continue
          }
        }
        p++; continue
      }
      if (ch == "[") { adepth++; entry = entry ch }
      else if (ch == "]") {
        adepth--
        if (adepth == 0) { attr_entry(lno, entry); entry = ""; inattr = 0 } else entry = entry ch
      }
      else if (ch == "," && adepth == 1) { attr_entry(lno, entry); entry = "" }
      else entry = entry ch
      p++
    }
    if (inattr) entry = entry " "
  }
}

BEGIN {
  for (k = 1; k < 256; k++) ORD[sprintf("%c", k)] = k
  na = split("simp reducible irreducible semireducible inline noinline specialize nospecialize macro_inline always_inline instance default_instance match_pattern ext induction_eliminator cases_eliminator elab_as_elim csimp congr refl symm trans grind deprecated inherit_doc coe norm_cast expose", al, " ")
  for (k = 1; k <= na; k++) allowed_attr[al[k]] = 1
  nm = split("macro_rules elab_rules macro elab syntax notation infix infixl infixr prefix postfix declare_syntax_cat initialize builtin_initialize meta export run_cmd run_elab run_meta run_tac by_elab simproc dsimproc builtin_simproc builtin_dsimproc", metaw, " ")
  if (kwfile == "") { print "lean-forbidden.awk: kwfile not set" > "/dev/stderr"; exit 2 }
  nkw = 0
  while ((getline kwl < kwfile) > 0) {
    if (kwl ~ /^#/ || kwl == "") continue
    nkw++
    if (kwl ~ /^[A-Za-z_][A-Za-z0-9_'!?.]*$/) KW[kwl] = 1
    else if (match(kwl, /^[A-Za-z_][A-Za-z0-9_'!?.]*/)) KWPREFIX[substr(kwl, 1, RLENGTH)] = 1
  }
  close(kwfile)
  if (nkw < 100) { print "lean-forbidden.awk: keyword list " kwfile " missing or too short" > "/dev/stderr"; exit 2 }
  nmm = split(meta_mods, mm, " ")
  for (k = 1; k <= nmm; k++) meta_mod[mm[k]] = 1
  NL = 0; N = 0; CL = 1
}
{ L[++NL] = $0; LNL[NL] = $0 "\n"; LS[NL] = N + 1; N += length($0) + 1 }
END {
  LS[NL + 1] = N + 1
  if (NL == 0) exit 0
  # The last line is read with a newline appended even if the file lacks one; harmless.
  # CR and invalid UTF-8 anywhere (also inside strings / comments, which the lexer skips)
  for (p = 1; p <= N; p += CPLEN) {
    b = sc(p, 1)
    if (b == "\r") { printf "%s:%d: forbidden `lexer`: carriage return (CR) in a Lean source: %s\n", file, line_of(p), L[line_of(p)]; break }
    if (cp_at(p) < 0) { printf "%s:%d: forbidden `lexer`: invalid UTF-8: %s\n", file, line_of(p), L[line_of(p)]; break }
  }
  l0 = lex_view(1, 0)
  if (ABORT) {
    printf "%s:%d: forbidden `lexer`: %s: %s\n", file, ERRLINE, ERRMSG, L[ERRLINE]
  }
  check_view(l0, 0)
  # alternative views (error recovery inside interpolation holes, lexical errors in them)
  for (qi = 1; qi <= NALTQ; qi++) {
    if (qi > 200000) { printf "%s:1: forbidden `lexer`: too many interpolation holes to analyse\n", file; break }
    l0 = lex_view(ALTQ[qi], 1)
    check_view(l0, 1)
  }
}
