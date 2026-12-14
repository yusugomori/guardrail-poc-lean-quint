# Single gate for the Quint x Lean guardrail PoC (DESIGN §5.6, §7.3).  [H] human-owned.
#
#   make verify      test-scripts lean lean-audit quint traces go   (what CI blocks on; GUARDRAIL_STRICT=1)
#   make mutation    mutation check (examples/ledger/mutants/mutants.json)
#   make help        list targets
#
# Compatible with GNU make 3.81 (macOS /usr/bin/make) and later. Run from the repository root.

SHELL := /bin/bash
.DEFAULT_GOAL := help
.SUFFIXES:

ROOT := $(CURDIR)

# ---- knobs (override on the command line, e.g. `make traces QUINT_SEED=7`) -----------------
QUINT_SEED      ?= 42
QUINT_SAMPLES   ?= 10000
QUINT_STEPS     ?= 30
N_TRACES        ?= 100
MAX_STEPS       ?= 30
APALACHE_STEPS  ?= 6
BASE            ?= origin/main
# PBT seed for the Go tests (lib/go/pbt.Seed). Fixed for the gate and the mutation check so that a
# run is reproducible; `make nightly` draws a random one, and a failure is reproduced with
# `GUARDRAIL_SEED=<seed> make go` (environment) or `make go GUARDRAIL_SEED=<seed>`.
GUARDRAIL_SEED  ?= 42

# ---- app layout (the only ledger-specific part besides the targets' file lists) -------------
LEAN_PKGS     := lib/lean examples/ledger/lean
QUINT_SPEC    := examples/ledger/quint/ledger.qnt
QUINT_TESTS   := examples/ledger/quint/ledger_test.qnt
OBSERVATIONS  := obsCommitted obsCancelled obsExpired obsReplayed obsRaceWindow obsFeeCap obsFeeCapBinds \
                 obsBalanceZero obsKeyConflict obsInvalidAmount obsUnknownAccount obsSameAccount \
                 obsInsufficientFunds obsUnknownKey obsHoldNotActive obsNotYetExpired
TRACE_DIR     := build/traces/ledger
TRACE_STAMP   := $(TRACE_DIR)/.stamp
ORACLE_BIN    := examples/ledger/lean/.lake/build/bin/ledger-oracle
GO_LIB_DIR    := lib/go
GO_APP_DIR    := examples/ledger/go
MUTANTS       := examples/ledger/mutants/mutants.json
SPEC_PATHS    := .guardrail/spec-paths
GO_REQUIRED   := .guardrail/required-go-tests
GO_JSON_DIR   := build/go
SCRIPTS       := lib/scripts

QUINT_BIN     := node_modules/.bin/quint
QUINT         ?= $(ROOT)/$(QUINT_BIN)

# ---- environment for the Go tests (DESIGN §5.3.5) -------------------------------------------
# `:=` on purpose: a value inherited from the environment (e.g. from the real tree when the
# mutation runner calls make inside a copy) must not leak in. Override on the command line only.
export GUARDRAIL_STRICT    := 1
export GUARDRAIL_REPO_ROOT := $(ROOT)
export LEDGER_ORACLE       := $(ROOT)/$(ORACLE_BIN)
export LEDGER_TRACES_DIR   := $(ROOT)/$(TRACE_DIR)
export QUINT
export GUARDRAIL_SEED

.PHONY: help verify lean lean-semantic lean-audit quint traces go go-guard go-lib go-app spec-trailers \
        mutation verify-apalache nightly clean test-scripts

help:
	@echo "Gates (DESIGN §5.6):"
	@echo "  make verify          test-scripts lean lean-audit quint traces go  (single gate, GUARDRAIL_STRICT=1)"
	@echo "  make lean            lean-forbidden + lake build + guardrail-audit (out-of-band audit, kernel re-check)"
	@echo "  make lean-audit      forbidden-token grep over Lean sources"
	@echo "  make lean-semantic   lake build + guardrail-audit WITHOUT the lexical guard (mutation only, not a gate)"
	@echo "  make quint           typecheck, scenario tests, invariants (seed=$(QUINT_SEED)), observations"
	@echo "  make traces          ITF traces -> $(TRACE_DIR) (N_TRACES=$(N_TRACES) MAX_STEPS=$(MAX_STEPS) QUINT_SEED=$(QUINT_SEED))"
	@echo "  make go              layout guard, go test -race + plain go test (required tests checked), go vet"
	@echo "  make spec-trailers   Spec-Change trailer policy for $(BASE)..HEAD (BASE=...)"
	@echo "  make mutation        mutation check -> build/mutation/report.txt"
	@echo "  make nightly         traces + go with random seeds (seeds are printed)"
	@echo "  make verify-apalache optional, non-gating bounded model check (needs Java)"
	@echo "  make test-scripts    regression tests of the gate scripts (lexical guard, spec-trailers, mutate, go gate/guard)"
	@echo "  make clean           remove build/"

verify: test-scripts lean lean-audit quint traces go
	@echo "verify: OK (test-scripts, lean, lean-audit, quint, traces, go)"

# ---- Lean -------------------------------------------------------------------------------------
# `make lean` = (1) syntactic guard BEFORE anything is elaborated (elaboration can run code),
# (2) `lake build` (proofs, oracle, and the human-owned `guardrail-audit` driver in lib/lean),
# (3) `guardrail-audit`: loads the built .olean files out-of-band and checks module origin and
# imports, forbidden axioms/attributes in all workspace declarations, that every statement has an
# obligation of exactly its type (with `checks`/`oracle` bound to the real constants), the
# oracle's `main`, and re-checks every workspace declaration with the kernel. (3) is the gate;
# nothing an agent writes in a .lean file is elaborated before or during it.
LEAN_AUDIT_BIN  := lib/lean/.lake/build/bin/guardrail-audit
LEAN_AUDIT_APP  := examples/ledger/lean
LEAN_AUDIT_ARGS := --pkg $(ROOT)/lib/lean --pkg $(ROOT)/examples/ledger/lean \
                   --import Ledger --import Ledger.Obligations --import Main \
                   --spec 'Ledger.Spec.*' --spec 'Guardrail.*' \
                   --toolchain-allow Init --toolchain-allow Lean.Data.Json \
                   --stmts Ledger.Spec.Statements:Ledger.Stmt \
                   --obligations Ledger.Obligations:Ledger.Obligation \
                   --bind checks=Ledger.checks --bind oracle=Ledger.oracle \
                   --bind dec=Ledger.Json.instFromJsonCase --bind enc=Ledger.Json.caseToJson \
                   --oracle-main Ledger.oracle --oracle-entry Main --oracle-module Ledger.Oracle \
                   --oracle-decoder Ledger.Json \
                   --oracle-instance Ledger.Json.instFromJsonCase \
                   --isolate Ledger.Json=Ledger.Spec.Types,Guardrail.List

lean:
	$(SCRIPTS)/lean-forbidden.sh $(LEAN_PKGS)
	@$(MAKE) --no-print-directory lean-semantic

# (2)+(3) only, WITHOUT the syntactic guard. Not a gate on its own (elaborating unscanned files can
# run code); the mutation check uses it to show that the semantic layer alone also kills the
# mutants that `lean-forbidden.sh` already rejects lexically (defence in depth).
lean-semantic:
	@for p in $(LEAN_PKGS); do \
	  echo "==> lake build ($$p)"; \
	  ( cd $$p && lake build ) || exit 1; \
	done
	@echo "==> guardrail-audit ($(LEAN_AUDIT_APP))"
	cd $(LEAN_AUDIT_APP) && $(ROOT)/$(LEAN_AUDIT_BIN) $(LEAN_AUDIT_ARGS)

lean-audit:
	$(SCRIPTS)/lean-forbidden.sh $(LEAN_PKGS)

$(ORACLE_BIN):
	$(MAKE) lean

# ---- Quint ------------------------------------------------------------------------------------
$(QUINT_BIN):
	npm ci

quint: | $(QUINT_BIN)
	@echo "==> quint typecheck $(QUINT_SPEC)"
	@$(QUINT) typecheck $(QUINT_SPEC) || { echo "quint: typecheck failed" >&2; exit 1; }
	$(QUINT) test $(QUINT_TESTS)
	@mkdir -p build/quint
	@echo "==> quint run $(QUINT_SPEC) --max-samples=$(QUINT_SAMPLES) --max-steps=$(QUINT_STEPS) --seed=$(QUINT_SEED)"
	@if $(QUINT) run $(QUINT_SPEC) --max-samples=$(QUINT_SAMPLES) --max-steps=$(QUINT_STEPS) \
	      --seed=$(QUINT_SEED) >build/quint/run.log 2>&1; then \
	  grep -E '^\[ok\]|^Checked invariants' build/quint/run.log; \
	else \
	  cat build/quint/run.log; echo "quint run: invariant violation (seed=$(QUINT_SEED))" >&2; exit 1; \
	fi
	$(SCRIPTS)/quint-observe.sh $(QUINT_SPEC) $(QUINT_SEED) $(QUINT_SAMPLES) $(QUINT_STEPS) $(OBSERVATIONS)

# `traces` always regenerates; the stamp rule only generates when missing or older than the model
# (used by `go-app` so that `make go` alone works on a fresh checkout / in a mutation copy).
define gen_traces
	@mkdir -p $(TRACE_DIR)
	@rm -f $(TRACE_DIR)/trace_*.itf.json $(TRACE_STAMP)
	$(QUINT) run $(QUINT_SPEC) --mbt --out-itf=$(TRACE_DIR)/trace_{seq}.itf.json \
	  --n-traces=$(N_TRACES) --max-samples=$(N_TRACES) --max-steps=$(MAX_STEPS) \
	  --seed=$(QUINT_SEED) --verbosity=1
	@n=$$(ls $(TRACE_DIR) | grep -c '^trace_.*\.itf\.json$$' || true); \
	 if [ "$$n" -ne $(N_TRACES) ]; then echo "traces: expected $(N_TRACES) traces, got $$n" >&2; exit 1; fi; \
	 echo "traces: $$n traces in $(TRACE_DIR) (seed=$(QUINT_SEED))"
	@touch $(TRACE_STAMP)
endef

traces: | $(QUINT_BIN)
	$(gen_traces)

$(TRACE_STAMP): $(QUINT_SPEC) | $(QUINT_BIN)
	$(gen_traces)

# ---- Go ---------------------------------------------------------------------------------------
# -count=1: never reuse cached test results (the oracle and traces are external inputs).
# Each module is tested twice: with -race (data races; M14) and without (the build that ships; the
# `race` build tag differs, and go-guard.sh rejects sources that depend on it). go-test-gate.sh reads
# the `go test -json` stream and requires every test in $(GO_REQUIRED) to have run and passed
# without a skip, so a package that drops out of `./...` (nested go.mod, build tag, renamed dir) or
# an emptied test fails the gate. Tests run before `go vet` so that a compile error is reported as
# such (`go-gate: build failed`), which the mutation runner counts as invalid, not as a kill.
GO_GATE = $(SCRIPTS)/go-test-gate.sh
GO_MODULES := $(GO_LIB_DIR) $(GO_APP_DIR)

go: go-lib go-app

go-guard:
	$(SCRIPTS)/go-guard.sh $(ROOT) $(GO_MODULES)

go-lib: go-guard
	$(GO_GATE) "$(GO_MODULES)" $(GO_LIB_DIR) $(GO_REQUIRED) $(GO_JSON_DIR)/lib-race.jsonl -race=true -count=1
	$(GO_GATE) "$(GO_MODULES)" $(GO_LIB_DIR) $(GO_REQUIRED) $(GO_JSON_DIR)/lib.jsonl -race=false -count=1
	cd $(GO_LIB_DIR) && go vet ./...

go-app: go-guard $(TRACE_STAMP) | $(ORACLE_BIN)
	$(GO_GATE) "$(GO_MODULES)" $(GO_APP_DIR) $(GO_REQUIRED) $(GO_JSON_DIR)/app-race.jsonl -race=true -count=1
	$(GO_GATE) "$(GO_MODULES)" $(GO_APP_DIR) $(GO_REQUIRED) $(GO_JSON_DIR)/app.jsonl -race=false -count=1
	cd $(GO_APP_DIR) && go vet ./...

# ---- process gates ----------------------------------------------------------------------------
spec-trailers:
	$(SCRIPTS)/spec-trailers.sh $(BASE) $(SPEC_PATHS)

mutation:
	$(SCRIPTS)/mutate.sh $(MUTANTS)

# Regression tests of the gate scripts themselves (no build involved).
test-scripts:
	$(SCRIPTS)/test-lean-forbidden.sh
	$(SCRIPTS)/test-spec-trailers.sh
	$(SCRIPTS)/test-mutate.sh
	$(SCRIPTS)/test-go-gate.sh

# Random seeds (overriding the fixed defaults); both are printed so that a failure can be
# reproduced with
#   make traces go QUINT_SEED=<q> GUARDRAIL_SEED=<g>
nightly:
	@q=$$(( (RANDOM << 15) | RANDOM )); g=$$(( (RANDOM << 30) | (RANDOM << 15) | RANDOM )); \
	 echo "nightly: QUINT_SEED=$$q GUARDRAIL_SEED=$$g"; \
	 $(MAKE) traces go QUINT_SEED=$$q GUARDRAIL_SEED=$$g

# Optional, non-gating (DESIGN §1 non-goals). Apalache writes _apalache-out/ to the cwd.
verify-apalache: | $(QUINT_BIN)
	@mkdir -p build
	cd build && $(QUINT) verify $(ROOT)/$(QUINT_SPEC) --max-steps=$(APALACHE_STEPS)

clean:
	rm -rf build
