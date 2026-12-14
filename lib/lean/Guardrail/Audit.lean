import Lean
/-!
# Guardrail audit (library part of the `guardrail-audit` executable)  [HUMAN-OWNED GATE]

The audit runs **outside** the elaboration of any agent-owned file: the `guardrail-audit`
executable (root `GuardrailAudit.lean`) loads the *built* `.olean` files with `importModules`
(no environment-extension initialisers, no interpreter) and inspects the resulting
`Environment` as data. Nothing an agent writes (macros, notations, elaborators, shadowing
declarations) can change what this code does; it can only change the data it looks at.

Checks (`audit`):

1. **Origin** — every loaded module is classified by where its `.olean` was found, not by its
   name: under the toolchain's `lib/lean` → *toolchain*; under one of the workspace packages'
   `.lake/build/lib/lean` → *workspace*; anything else is an error. A workspace module whose name
   also exists in the toolchain is an error (no name spoofing such as `Lake.Foo`).
2. **Imports** — every toolchain module imported directly by a workspace module must lie in the
   import closure of the allowed toolchain roots (`--toolchain-allow`, e.g. `Init`,
   `Lean.Data.Json`): workspace code cannot import the elaborator / meta-programming framework.
   Every module matching a `--spec` pattern may (transitively) import only `--spec` modules and
   toolchain modules: the human-owned specification never sees agent-owned code.
   `--isolate M=P₁,P₂…` additionally boxes in one module: every workspace module `M` depends on
   (transitively) must match one of the `Pᵢ` (e.g. the JSON decoder may see the spec's types but
   no checker, executor or proof code).
3. **Declarations of workspace modules** (all of them, including private and auxiliary ones):
   no `axiom` at all; nothing non-type-safe (`unsafe`), non-unfoldable (`opaque`, what
   `partial def` compiles to), with a compiler substitution (`implemented_by`, except Lean's own
   `T.ctorIdx._impl`), foreign function (`extern`), exported symbol (`export`) or initialiser
   (`init` / `initialize`).
4. **Axioms** — the transitive dependency closure of all workspace declarations reaches no axiom
   other than `propext`, `Classical.choice`, `Quot.sound` (catches proof holes and the auxiliary
   axioms of native evaluation even when they are declared `private` or in the toolchain).
5. **Statements / obligations** (`--stmts M:Ns`, `--obligations M:Ns`, `--bind x=C`) — every
   declaration whose (user-facing) name is under `Ns` is declared in module `M`, is a `def` whose
   type is `∀ (x₁ : T₁) … (xₙ : Tₙ), Prop`, and every binder name `xᵢ` is bound by `--bind`.
   Only Lean's own auxiliary declarations (`match_`, `proof_`, equation lemmas, …) of a statement
   are tolerated under `Ns`. For each statement `Ns.X` there is a theorem `OblNs.X_holds`,
   declared in the obligations module, whose type is **exactly** `Ns.X C₁ … Cₙ` (`Cᵢ` the bound
   constants). Every declaration under `OblNs` is such a theorem.
6. **Oracle entry** (`--oracle-main C`, `--oracle-decoder M`, `--oracle-instance I`) — the
   executable's `main : List String → IO UInt32` is exactly the single lambda
   `fun args => @Guardrail.Oracle.main α inst C args` with `args` passed through unchanged (the oracle
   wiring and the CLI arguments cannot be swapped or dropped), the `FromJson` instance it uses is declared in module `M` and is exactly the constant
   `I` (the decoder under review — and the one `DecodeRoundTrip` is proven for — cannot be
   overridden by a higher-priority instance from another module). With `--oracle-entry E` /
   `--oracle-module OM`, `main` must be declared in module `E` and `C` in module `OM` (both
   human-owned; a same-shaped `main` or oracle declared by agent code is rejected).
7. **Kernel re-check** — all workspace declarations are replayed through the kernel on top of an
   environment containing only the toolchain modules (as `leanchecker` does).
-/
open Lean

namespace Guardrail.Audit

/-- The standard axioms of Lean's logic. -/
def allowedAxioms : List Name := [``propext, ``Classical.choice, ``Quot.sound]

/-- A module pattern: `A.B` matches exactly `A.B`; `A.B.*` matches every strict descendant. -/
def matchPattern (pat : String) (m : Name) : Bool :=
  if pat.endsWith ".*" then
    let pre := (pat.dropEnd 2).toString.toName
    pre.isPrefixOf m && pre != m
  else
    pat.toName == m

def matchesAny (pats : Array String) (m : Name) : Bool := pats.any (matchPattern · m)

structure Policy where
  /-- Workspace package roots (each has `.lake/build/lib/lean`). -/
  pkgs : Array System.FilePath := #[]
  /-- Modules to load. -/
  imports : Array Name := #[]
  /-- Human-owned specification modules (import-closed: only `spec` + toolchain). -/
  spec : Array String := #[]
  /-- Roots of the toolchain modules that workspace modules may import (closure). -/
  toolchainAllow : Array Name := #[]
  /-- `(module, namespace)` of the statements. -/
  stmts : Option (Name × Name) := none
  /-- `(module, namespace)` of the obligations. -/
  obligations : Option (Name × Name) := none
  /-- binder name ↦ constant used to instantiate parameterised statements. -/
  binds : Array (Name × Name) := #[]
  /-- the oracle constant that `main` must pass to `Guardrail.Oracle.main`. -/
  oracleMain : Option Name := none
  /-- the module that must declare `main` (the executable's root, e.g. `Main`). -/
  oracleEntry : Option Name := none
  /-- the module that must declare the `--oracle-main` constant (e.g. `Ledger.Oracle`). -/
  oracleModule : Option Name := none
  /-- the module that must declare the `FromJson` instance `main` passes (the decoder, TCB). -/
  oracleDecoder : Option Name := none
  /-- the exact `FromJson` instance constant `main` must pass. -/
  oracleInstance : Option Name := none
  /-- module ↦ patterns its workspace dependencies must match (`--isolate`). -/
  isolate : Array (Name × Array String) := #[]
  deriving Inhabited

inductive Origin where
  | toolchain
  | workspace
  deriving DecidableEq, Inhabited

/-- Module that defines `c`. -/
def moduleOf? (env : Environment) (c : Name) : Option Name :=
  (env.getModuleIdxFor? c).map fun idx => env.header.moduleNames[idx.toNat]!

/-- User-facing name (strips the `_private.<module>.0.` prefix of private names). -/
def userName (c : Name) : Name := (privateToUserName? c).getD c

/-- Lean attaches a compiler substitution `T.ctorIdx._impl` to the auto-generated `T.ctorIdx`
of every inductive type `T` with several constructors; that is not user code. -/
def isCompilerCtorIdx (env : Environment) (c impl : Name) : Bool :=
  c.isStr && c.getString! == "ctorIdx" && impl == c.str "_impl" &&
    (match env.find? c.getPrefix with
     | some (.inductInfo _) => true
     | _ => false)

/-- `c` is the (unsafe) implementation `T.ctorIdx._impl` that Lean itself attaches to `T.ctorIdx`. -/
def isCompilerCtorIdxImpl (env : Environment) (c : Name) : Bool :=
  c.isStr && c.getString! == "_impl" &&
    (match Compiler.implementedByAttr.getParam? env c.getPrefix with
     | some impl => impl == c && isCompilerCtorIdx env c.getPrefix impl
     | none => false)

/-- Lean-generated auxiliary declarations that may legitimately live under a statement name. -/
def isAuxSuffix (s : String) : Bool :=
  s.startsWith "match_" || s.startsWith "proof_" || s.startsWith "eq_" || s == "eq_def" ||
    s == "eq_unfold" || s.startsWith "_"

/-- Absolute, symlink-free path (falls back to the path itself). -/
def canon (p : System.FilePath) : IO System.FilePath := do
  try IO.FS.realPath p catch _ => pure p

def isUnder (dir p : System.FilePath) : Bool :=
  let d := dir.toString
  let d := if d.endsWith "/" then d else d ++ "/"
  p.toString.startsWith d

abbrev Errors := Array String

/-! ## 1. origin -/

def classifyModules (env : Environment) (toolchainLib : System.FilePath)
    (wsLibs : Array System.FilePath) : IO (Std.HashMap Name Origin × Errors) := do
  let mut origin : Std.HashMap Name Origin := {}
  let mut errs : Errors := #[]
  for m in env.header.moduleNames do
    let p ← canon (← findOLean m)
    if isUnder toolchainLib p then
      origin := origin.insert m .toolchain
    else if wsLibs.any (isUnder · p) then
      origin := origin.insert m .workspace
      if ← (modToFilePath toolchainLib m "olean").pathExists then
        errs := errs.push s!"origin: workspace module {m} has the name of a toolchain module"
    else
      errs := errs.push s!"origin: module {m} comes from {p}, outside the toolchain and the workspace"
  return (origin, errs)

/-! ## 2. imports -/

def importsOf (env : Environment) : Std.HashMap Name (Array Name) := Id.run do
  let mut r := {}
  for m in env.header.moduleNames, d in env.header.moduleData do
    r := r.insert m (d.imports.map (·.module))
  return r

/-- Transitive import closure of `roots` (roots included, if loaded). -/
def importClosure (imps : Std.HashMap Name (Array Name)) (roots : Array Name) : NameSet := Id.run do
  let mut seen : NameSet := {}
  let mut todo := roots.filter imps.contains
  while h : todo.size > 0 do
    let m := todo[todo.size - 1]
    todo := todo.pop
    if seen.contains m then continue
    seen := seen.insert m
    for i in imps.getD m #[] do
      if !seen.contains i then todo := todo.push i
  return seen

def checkImports (env : Environment) (origin : Std.HashMap Name Origin) (p : Policy) : Errors := Id.run do
  let imps := importsOf env
  let allowed := importClosure imps p.toolchainAllow
  let mut errs : Errors := #[]
  for m in env.header.moduleNames do
    if origin.get? m != some .workspace then continue
    for i in imps.getD m #[] do
      if origin.get? i == some .toolchain && !allowed.contains i then
        errs := errs.push s!"imports: workspace module {m} imports toolchain module {i}, \
          outside the closure of {p.toolchainAllow.toList}"
    if matchesAny p.spec m then
      for d in (importClosure imps #[m]).toList do
        if origin.get? d == some .workspace && !matchesAny p.spec d then
          errs := errs.push s!"imports: spec module {m} depends on non-spec module {d}"
  for (m, pats) in p.isolate do
    if origin.get? m != some .workspace then
      errs := errs.push s!"isolate: module {m} is not a loaded workspace module"
      continue
    for d in (importClosure imps #[m]).toList do
      if d != m && origin.get? d == some .workspace && !matchesAny pats d then
        errs := errs.push s!"isolate: {m} depends on {d}, outside {pats.toList}"
  return errs

/-! ## 3 + 4. declarations and axioms -/

def isWorkspaceConst (env : Environment) (origin : Std.HashMap Name Origin) (c : Name) : Bool :=
  match moduleOf? env c with
  | some m => origin.get? m == some .workspace
  | none => false

def checkDecls (env : Environment) (origin : Std.HashMap Name Origin) : Errors × Nat × Nat := Id.run do
  let mut errs : Errors := #[]
  let mut roots : Array Name := #[]
  for (c, ci) in env.constants.map₁.toList do
    if !isWorkspaceConst env origin c then continue
    roots := roots.push c
    let where_ := s!"{c} (module {(moduleOf? env c).getD .anonymous})"
    if let .axiomInfo _ := ci then errs := errs.push s!"decl: axiom declared in the workspace: {where_}"
    if ci.isUnsafe && !isCompilerCtorIdxImpl env c then errs := errs.push s!"decl: non-type-safe (unsafe) declaration: {where_}"
    if let .opaqueInfo _ := ci then
      errs := errs.push s!"decl: non-unfoldable constant (opaque / partial def): {where_}"
    if let some impl := Compiler.implementedByAttr.getParam? env c then
      if !isCompilerCtorIdx env c impl then
        errs := errs.push s!"decl: compiler substitution (implemented_by {impl}): {where_}"
    if isExtern env c then errs := errs.push s!"decl: foreign function (extern): {where_}"
    if (getExportNameFor? env c).isSome then errs := errs.push s!"decl: exported symbol (export): {where_}"
    if hasInitAttr env c then errs := errs.push s!"decl: initialiser (init / initialize): {where_}"
  -- transitive axiom closure of every workspace declaration
  let mut todo := roots
  let mut seen : NameHashSet := {}
  while h : todo.size > 0 do
    let c := todo[todo.size - 1]
    todo := todo.pop
    if seen.contains c then continue
    seen := seen.insert c
    match env.find? c with
    | none => errs := errs.push s!"decl: unknown constant {c} in a dependency closure"
    | some ci =>
      if let .axiomInfo _ := ci then
        if !allowedAxioms.contains c then
          errs := errs.push s!"axioms: forbidden axiom {c} reachable from workspace declarations"
      for d in ci.getUsedConstantsAsSet do
        if !seen.contains d then todo := todo.push d
  return (errs, roots.size, seen.size)

/-! ## 5. statements and obligations -/

/-- Binder names of a statement type `∀ (x₁ : T₁) … (xₙ : Tₙ), Prop`, or `none`. -/
partial def stmtBinders : Expr → Option (Array (Name × BinderInfo))
  | .sort .zero => some #[]
  | .forallE n _ b bi => (stmtBinders b).map fun r => #[(n, bi)] ++ r
  | .mdata _ e => stmtBinders e
  | _ => none

def checkStatements (env : Environment) (p : Policy) : Errors × Nat := Id.run do
  let some (sMod, sNs) := p.stmts | return (#[], 0)
  let mut errs : Errors := #[]
  let mut stmts : Array (Name × Expr) := #[]
  let consts := env.constants.map₁.toList
  -- every declaration under the statement namespace
  for (c, ci) in consts do
    let u := userName c
    if !sNs.isPrefixOf u || u == sNs then continue
    let m := (moduleOf? env c).getD .anonymous
    let top := u.replacePrefix sNs .anonymous
    if top.getNumParts == 1 && !c.isInternal && !isPrivateName c then
      if m != sMod then
        errs := errs.push s!"stmts: {c} is declared in {m}, not in the statements module {sMod}"
        continue
      match ci with
      | .defnInfo d =>
        if !d.levelParams.isEmpty then
          errs := errs.push s!"stmts: {c} must not be universe polymorphic"
        match stmtBinders d.type with
        | none => errs := errs.push s!"stmts: {c} is not a statement (type is not `… → Prop`)"
        | some bs =>
          let mut args : Array Expr := #[]
          let mut ok := true
          for (n, bi) in bs do
            if bi != .default then
              errs := errs.push s!"stmts: {c}: parameter {n} must be explicit"; ok := false
            match p.binds.find? (·.1 == n) with
            | some (_, k) => args := args.push (.const k [])
            | none => errs := errs.push s!"stmts: {c}: parameter {n} is not bound by --bind"; ok := false
          if ok then stmts := stmts.push (c, mkAppN (.const c []) args)
      | _ => errs := errs.push s!"stmts: {c} is not a `def … : Prop`"
    else
      -- Lean-generated auxiliary declaration of a statement
      let parent := c.getPrefix
      let okAux := c.isStr && isAuxSuffix c.getString! &&
        (match env.find? (userName parent) with
         | some (.defnInfo _) => moduleOf? env (userName parent) == some sMod
         | _ => false) &&
        (m == sMod || (match ci with | .thmInfo _ => true | _ => false))
      if !okAux then errs := errs.push s!"stmts: unexpected declaration {c} (module {m}) under {sNs}"
  if stmts.isEmpty then errs := errs.push s!"stmts: no statements under {sNs} in {sMod}"
  let some (oMod, oNs) := p.obligations | return (errs, stmts.size)
  let mut expected : Std.HashMap Name Expr := {}
  for (s, ty) in stmts do
    let o := oNs ++ (s.replacePrefix sNs .anonymous).appendAfter "_holds"
    expected := expected.insert o ty
    match env.find? o with
    | some (.thmInfo t) =>
      if moduleOf? env o != some oMod then
        errs := errs.push s!"obligations: {o} is declared in {(moduleOf? env o).getD .anonymous}, not in {oMod}"
      if !t.levelParams.isEmpty then errs := errs.push s!"obligations: {o} must not be universe polymorphic"
      if t.type != ty then
        errs := errs.push s!"obligations: {o} has type {t.type}, expected exactly {ty}"
    | some _ => errs := errs.push s!"obligations: {o} is not a theorem"
    | none => errs := errs.push s!"obligations: missing obligation theorem {o} : {ty}"
  for (c, ci) in consts do
    let u := userName c
    if !oNs.isPrefixOf u || u == oNs then continue
    if expected.contains c then continue
    let isAuxThm := c.isStr && isAuxSuffix c.getString! && expected.contains c.getPrefix &&
      (match ci with | .thmInfo _ => true | _ => false)
    if !isAuxThm then
      errs := errs.push s!"obligations: {c} is not the obligation of a statement under {sNs}"
  return (errs, stmts.size)

/-! ## 6. oracle entry point -/

partial def stripMData : Expr → Expr
  | .mdata _ e => stripMData e
  | e => e

/-- `List String` (the type of the executable's command-line arguments). -/
def listString : Expr := mkApp (.const ``List [.zero]) (.const ``String [])

/-- The **complete** shape of `main` is checked, not just its head: `main : List String → IO UInt32`
is exactly one explicit lambda over `List String` whose body is `@Guardrail.Oracle.main α inst o x`
with exactly four arguments, `α` the element type of `o`'s type `Guardrail.Oracle α`, and `x` the
lambda's own bound variable (so the CLI arguments are passed through unchanged, e.g. `--constants`
cannot be dropped or replaced by a fixed list). -/
def checkOracleMain (env : Environment) (p : Policy) : Errors := Id.run do
  let some o := p.oracleMain | return #[]
  match env.find? `main with
  | some (.defnInfo d) =>
    if let some em := p.oracleEntry then
      if moduleOf? env `main != some em then
        return #[s!"oracle: main is declared in {(moduleOf? env `main).getD .anonymous}, not in the \
          entry module {em}"]
    if let some om := p.oracleModule then
      if moduleOf? env o != some om then
        return #[s!"oracle: {o} is declared in {(moduleOf? env o).getD .anonymous}, not in {om}"]
    let shape := s!"oracle: main must be exactly \
      `fun (args : List String) => Guardrail.Oracle.main {o} args`, got {d.value}"
    if !d.levelParams.isEmpty then return #[s!"oracle: main must not be universe polymorphic"]
    let ioU32 := mkApp (.const ``IO []) (.const ``UInt32 [])
    match stripMData d.type with
    | .forallE _ dom cod .default =>
      if stripMData dom != listString || stripMData cod != ioU32 then
        return #[s!"oracle: main must have type `List String → IO UInt32`, got {d.type}"]
    | _ => return #[s!"oracle: main must have type `List String → IO UInt32`, got {d.type}"]
    let body ← match stripMData d.value with
      | .lam _ ty b .default =>
        if stripMData ty != listString then return #[shape]
        pure (stripMData b)
      | _ => return #[shape]
    let args := body.getAppArgs
    if body.getAppFn != .const `Guardrail.Oracle.main [] || args.size != 4 ||
        args[2]! != .const o [] || stripMData args[3]! != .bvar 0 then
      return #[shape]
    match env.find? o with
    | some ci =>
      match stripMData ci.type with
      | .app (.const `Guardrail.Oracle []) α =>
        if args[0]! != α then
          return #[s!"oracle: main instantiates Guardrail.Oracle.main at {args[0]!}, not at the \
            element type {α} of {o}"]
      | t => return #[s!"oracle: {o} must have type `Guardrail.Oracle α`, got {t}"]
    | none => return #[s!"oracle: {o} is not loaded"]
    if let some dm := p.oracleDecoder then
      match args[1]! with
      | .const inst _ =>
        if moduleOf? env inst != some dm then
          return #[s!"oracle: the FromJson instance {inst} used by main is declared in \
            {(moduleOf? env inst).getD .anonymous}, not in the decoder module {dm}"]
      | e => return #[s!"oracle: the FromJson instance used by main must be a constant of {dm}, got {e}"]
    if let some i := p.oracleInstance then
      if args[1]! != .const i [] then
        return #[s!"oracle: main must use the FromJson instance {i}, got {args[1]!}"]
    return #[]
  | _ => return #[s!"oracle: no `def main` loaded (load the executable's root module)"]

/-! ## 7. independent kernel re-check -/

/-- Re-check every workspace declaration with the kernel: start from an environment that contains
only the toolchain modules, and replay all workspace constants into it (`Lean.Kernel.Environment.replay`,
what `leanchecker` does). Catches declarations that entered the `.olean` without (or with a
weakened) kernel check, e.g. via `debug.skipKernelTC` or environment hacking. -/
def kernelReplay (env : Environment) (origin : Std.HashMap Name Origin) : IO (Errors × Nat) := do
  let tc := env.header.moduleNames.filter (origin.get? · == some .toolchain)
  let env0 ← importModules (tc.map fun m => { module := m }) {} (loadExts := false)
  let mut newConsts : Std.HashMap Name ConstantInfo := {}
  for (c, ci) in env.constants.map₁.toList do
    if isWorkspaceConst env origin c then newConsts := newConsts.insert c ci
  try
    discard <| env0.toKernelEnv.replay newConsts
    return (#[], newConsts.size)
  catch e =>
    let msg := " ".intercalate ((toString e).splitOn "\n" |>.map (·.trimAscii.toString))
    return (#[s!"kernel: replay of the workspace declarations was rejected: {msg}"], newConsts.size)

/-! ## driver -/

def audit (p : Policy) : IO UInt32 := do
  let sysroot ← findSysroot
  let toolchainLib ← canon (sysroot / "lib" / "lean")
  let wsLibs ← p.pkgs.mapM fun d => canon (d / ".lake" / "build" / "lib" / "lean")
  for d in wsLibs do
    unless ← d.pathExists do throw <| IO.userError s!"no build directory {d} (run lake build first)"
  -- deterministic search path: workspace build dirs, then the toolchain; LEAN_PATH is ignored
  searchPathRef.set (wsLibs.toList ++ [toolchainLib])
  let env ← importModules (p.imports.map fun m => { module := m }) {} (loadExts := false)
  let (origin, e1) ← classifyModules env toolchainLib wsLibs
  let e2 := checkImports env origin p
  let (e3, nDecls, nClosure) := checkDecls env origin
  let (e4, nStmts) := checkStatements env p
  let e5 := checkOracleMain env p
  let (e6, nReplayed) ← kernelReplay env origin
  let errs := e1 ++ e2 ++ e3 ++ e4 ++ e5 ++ e6
  let nWs := origin.fold (fun n _ o => if o == .workspace then n + 1 else n) 0
  if errs.isEmpty then
    IO.println s!"guardrail-audit ok: {nWs} workspace modules, {nDecls} workspace declarations, \
      {nClosure} constants in the axiom closure, {nStmts} statements with exact obligations, {nReplayed} declarations re-checked by the kernel"
    return 0
  else
    for e in errs do IO.eprintln s!"guardrail-audit: {e}"
    IO.eprintln s!"guardrail-audit: FAILED ({errs.size} problems)"
    return 1

end Guardrail.Audit
