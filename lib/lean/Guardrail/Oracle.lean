import Lean.Data.Json
/-!
# JSONL oracle driver

`Oracle.main` implements the generic JSONL oracle protocol:

* input: one JSON case per line on stdin (UTF-8, `\n`-separated); blank lines are ignored;
* output: exactly one JSON line per non-blank input line, in input order:
  * `{"id":<id>,"ok":true,"failures":[]}` / `{"id":<id>,"ok":false,"failures":["name",...]}`
  * `{"id":<id|null>,"line":<N>,"ok":false,"error":"decode: <message>"}` when the line cannot be
    decoded (`N` is the 1-based physical line number, blank lines included);
* `id` is taken generically from the line's JSON object (string values only, otherwise `null`);
* exit code: `2` if any decode/IO error (processing continues), else `1` if any check failed,
  else `0`; `3` for a usage error. `--constants` prints `constants` as one JSON line, exit `0`.
-/
open Lean

namespace Guardrail

/-- An application oracle: decode each case as `α` and report failed check names. -/
structure Oracle (α : Type) where
  /-- Names of the failed checks (empty = the case satisfies the spec). -/
  check : α → List String
  /-- Printed by `--constants`. -/
  constants : Lean.Json := .null

namespace Oracle

/-- Outcome class of one input line (for the exit code). -/
inductive LineClass where
  | ok
  | specFailure
  | decodeError
  deriving DecidableEq

/-- `id` of a case line: the string value of its `"id"` field, otherwise JSON `null`. -/
def extractId (j : Json) : Json :=
  match j.getObjVal? "id" with
  | .ok (.str s) => .str s
  | _ => .null

/-- Render a checked case (field order as in the contract). -/
def renderResult (id : Json) (fails : List String) : String :=
  "{\"id\":" ++ id.compress ++ ",\"ok\":" ++ (if fails.isEmpty then "true" else "false") ++
    ",\"failures\":" ++ (toJson fails).compress ++ "}"

/-- Render a decode error. -/
def renderError (id : Json) (lineNo : Nat) (msg : String) : String :=
  "{\"id\":" ++ id.compress ++ ",\"line\":" ++ toString lineNo ++ ",\"ok\":false,\"error\":" ++
    (Json.str ("decode: " ++ msg)).compress ++ "}"

/-- Process one raw input line. `none` for blank lines (no output). -/
def processLine {α : Type} [FromJson α] (o : Oracle α) (lineNo : Nat) (raw : String) :
    Option (String × LineClass) :=
  let s := raw.trimAscii.toString
  if s.isEmpty then none
  else
    match Json.parse s with
    | .error e => some (renderError .null lineNo e, .decodeError)
    | .ok j =>
      let id := extractId j
      match fromJson? (α := α) j with
      | .error e => some (renderError id lineNo e, .decodeError)
      | .ok c =>
        let fails := o.check c
        some (renderResult id fails, if fails.isEmpty then .ok else .specFailure)

/-- Exit code from the per-line classes: 2 > 1 > 0. -/
def exitCode (anyDecodeError anyFailure : Bool) : UInt32 :=
  if anyDecodeError then 2 else if anyFailure then 1 else 0

/-- Stream cases from `input` to `output`; returns the exit code. -/
def run {α : Type} [FromJson α] (o : Oracle α) (input output : IO.FS.Stream) : IO UInt32 := do
  let mut lineNo : Nat := 0
  let mut anyErr := false
  let mut anyFail := false
  repeat
    let line ← input.getLine
    if line.isEmpty then break
    lineNo := lineNo + 1
    match o.processLine lineNo line with
    | none => pure ()
    | some (out, cls) =>
      output.putStrLn out
      if cls == .decodeError then anyErr := true
      if cls == .specFailure then anyFail := true
  output.flush
  return exitCode anyErr anyFail

def usage : String :=
  "usage: <oracle> [--constants]\n" ++
  "  (no args)    read JSONL cases on stdin, write one JSONL result per non-blank line to stdout\n" ++
  "  --constants  print the spec constants as one JSON line\n" ++
  "  exit codes: 0 all ok, 1 spec violation(s), 2 decode/IO error(s), 3 usage error"

/-- Entry point for an oracle executable: `def main (args) := Guardrail.Oracle.main myOracle args`
(write it in this form: `guardrail-audit --oracle-main` checks exactly this shape). -/
def main {α : Type} [FromJson α] (o : Oracle α) (args : List String) : IO UInt32 := do
  match args with
  | [] =>
    try
      o.run (← IO.getStdin) (← IO.getStdout)
    catch e =>
      IO.eprintln s!"io error: {e}"
      return 2
  | ["--constants"] =>
    IO.println o.constants.compress
    return 0
  | _ =>
    IO.eprintln usage
    return 3

end Oracle
end Guardrail
