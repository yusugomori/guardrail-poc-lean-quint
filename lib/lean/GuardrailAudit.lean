import Guardrail.Audit
/-!
# `guardrail-audit` executable  [HUMAN-OWNED GATE]

```
guardrail-audit --pkg DIR... --import MOD... [--spec PAT...] [--toolchain-allow MOD...]
                [--stmts MOD:NS] [--obligations MOD:NS] [--bind NAME=CONST...]
                [--oracle-main CONST] [--oracle-decoder MOD] [--oracle-instance CONST]
                [--isolate MOD=PAT[,PAT...]...]
```
Every option may be repeated. Exit code: 0 = ok, 1 = audit failure, 2 = usage / load error.
See `Guardrail/Audit.lean` for the checks. App-agnostic: everything ledger-specific is passed
on the command line by the `Makefile`.
-/
open Guardrail.Audit

def usage : String :=
  "usage: guardrail-audit --pkg DIR... --import MOD... [--spec PAT...] [--toolchain-allow MOD...]\n" ++
  "                       [--stmts MOD:NS] [--obligations MOD:NS] [--bind NAME=CONST...]\n" ++
  "                       [--oracle-main CONST] [--oracle-entry MOD] [--oracle-module MOD]\n" ++
  "                       [--oracle-decoder MOD] [--oracle-instance CONST]\n" ++
  "                       [--isolate MOD=PAT[,PAT...]...]"

def splitPair (sep : String) (s : String) : Option (String × String) :=
  match s.splitOn sep with
  | [a, b] => if a.isEmpty || b.isEmpty then none else some (a, b)
  | _ => none

def parseArgs : Policy → List String → Except String Policy
  | p, [] => .ok p
  | p, "--pkg" :: d :: rest => parseArgs { p with pkgs := p.pkgs.push d } rest
  | p, "--import" :: m :: rest => parseArgs { p with imports := p.imports.push m.toName } rest
  | p, "--spec" :: pat :: rest => parseArgs { p with spec := p.spec.push pat } rest
  | p, "--toolchain-allow" :: m :: rest =>
    parseArgs { p with toolchainAllow := p.toolchainAllow.push m.toName } rest
  | p, "--stmts" :: s :: rest =>
    match splitPair ":" s with
    | some (m, n) => parseArgs { p with stmts := some (m.toName, n.toName) } rest
    | none => .error s!"--stmts expects MOD:NS, got {s}"
  | p, "--obligations" :: s :: rest =>
    match splitPair ":" s with
    | some (m, n) => parseArgs { p with obligations := some (m.toName, n.toName) } rest
    | none => .error s!"--obligations expects MOD:NS, got {s}"
  | p, "--bind" :: s :: rest =>
    match splitPair "=" s with
    | some (n, c) => parseArgs { p with binds := p.binds.push (n.toName, c.toName) } rest
    | none => .error s!"--bind expects NAME=CONST, got {s}"
  | p, "--oracle-main" :: c :: rest => parseArgs { p with oracleMain := some c.toName } rest
  | p, "--oracle-entry" :: m :: rest => parseArgs { p with oracleEntry := some m.toName } rest
  | p, "--oracle-module" :: m :: rest => parseArgs { p with oracleModule := some m.toName } rest
  | p, "--oracle-decoder" :: m :: rest => parseArgs { p with oracleDecoder := some m.toName } rest
  | p, "--oracle-instance" :: c :: rest => parseArgs { p with oracleInstance := some c.toName } rest
  | p, "--isolate" :: s :: rest =>
    match splitPair "=" s with
    | some (m, pats) =>
      let ps := (pats.splitOn ",").filter (!·.isEmpty)
      if ps.isEmpty then .error s!"--isolate expects MOD=PAT[,PAT...], got {s}"
      else parseArgs { p with isolate := p.isolate.push (m.toName, ps.toArray) } rest
    | none => .error s!"--isolate expects MOD=PAT[,PAT...], got {s}"
  | _, a :: _ => .error s!"unexpected argument {a}"

def main (args : List String) : IO UInt32 := do
  match parseArgs {} args with
  | .error e =>
    IO.eprintln s!"guardrail-audit: {e}\n{usage}"
    return 2
  | .ok p =>
    if p.pkgs.isEmpty || p.imports.isEmpty then
      IO.eprintln usage
      return 2
    try
      audit p
    catch e =>
      IO.eprintln s!"guardrail-audit: error: {e}"
      return 2
