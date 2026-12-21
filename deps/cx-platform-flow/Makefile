# cx-platform-flow — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# Replace cx-platform-flow, cx-platform/flow and the two ROLE lines, delete what does not apply.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make real        run the real-process programs with CX_BIN [see REAL below]
#   make check       the gate: deps-check, lint, corpus, real
#
# THE PINS. deps.cxd names every repository this one builds on, at a sha.
# `make deps` fetches them; `make deps-check` asserts they are where the
# document says. Both REFUSE — a stale pin, or a deps/ checkout that has
# drifted, fails the target. It never warns: #1591, "the union step in `cx`
# FAILS on a stale pin, never warns (the `cx-v` lesson)".
#
# CORPUS. A released cx grades a .cxd itself: `cx corpus FILE` (RULED: RS-16) —
# exit 0 when every enforced case passes, 1 naming the failed case, 2 on a
# refused document suite. `make check` runs it; a skipped grade never looks green.
#
# REAL. What no `.cxd` case can hold — REAL `cx` processes: eight couriers
# advancing one journaled run, a run that survives between two `cx flow run`
# invocations, a `cx flow serve` runner that boots, binds, ticks, is delivered
# to over HTTP and stops — is a real-process program under real/ that runs
# CX_BIN for every process it starts and exits 1 naming the failed case
# (RULED: RS-31, owner D54c: the package's assertions live with the package;
# the `cx flow` command line's own shape stays in cx). They were
# vcx/tests/flow_umbrella_test.v, which cx had to run for this repository.
# Each program runs from the repository root; its programs and documents are
# files under real/progs/ and real/fixtures/.
#
# One case needs a SECOND build: `fleet` refuses CXER4964 in a build
# without the `live` pack (flow.md §4.12a), which only a binary built without
# the platform group can show. CX_NOLIVE_BIN names it; left empty, the program
# takes the cli profile a cx-core-code build writes beside CX_BIN
# (target/profiles/cli/cx), and FAILS naming the path when it is not there.

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
CX_NOLIVE_BIN ?=
DEPS_SYNC ?= tooling/deps_sync.cx

# cx-platform/flow — this repository's own sources and corpus.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx) \
              $(wildcard flows/*.cx) $(wildcard flows/sim/*.cx) \
              $(wildcard bench/flow/*.cx) \
              $(wildcard examples/platform/flow/*/*.cx) \
              $(wildcard real/*.cx) $(wildcard real/progs/*.cx) \
              $(wildcard real/fixtures/*/*.cx) $(wildcard real/fixtures/*/*/*.cx) \
              $(wildcard archetypes/*.cx) $(wildcard archetypes/features/*.cx) \
              $(wildcard tools/*.cx)
CX_DOCS    := $(wildcard conformance/**/*.cxd) $(wildcard conformance/*.cxd)
# The skeletons and pattern bodies composition.md §3.9/§3.10 ship as DATA
# (RULED: AA-1): linted, never graded as a corpus.
# The flow archetype catalog (flow.md §4.29) is data too — real/author.cx
# grades every row it names.
DATA_DOCS  := $(wildcard data/*/*.cxd) $(wildcard archetypes/*.cxd)
CORPUS     := $(CX_DOCS)
REAL       := $(filter-out real/real_kit.cx,$(wildcard real/*.cx))

.PHONY: help
help:
	@echo 'cx-platform-flow — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make real        run $(REAL) (real cx processes)'
	@echo '  make schema-sync data/integration.cxs is the schema stdlib/flow.cx applies'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-flow: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-flow: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-flow: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# ── the gate ────────────────────────────────────────────────────────────────

.PHONY: lint
lint: cx-present
	@rc=0; for f in $(CX_SOURCES) $(CX_DOCS) $(DATA_DOCS); do \
	  '$(CX_BIN)' lint "$$f" || rc=1; \
	done; \
	test $$rc -eq 0 || { echo 'lint FAILED' >&2; exit 1; }; \
	echo 'lint OK — $(words $(CX_SOURCES)) programs, $(words $(CX_DOCS)) corpus file(s), $(words $(DATA_DOCS)) data document(s)'

.PHONY: corpus
corpus: cx-present
	@for f in $(CORPUS); do '$(CX_BIN)' corpus --manual-clock "$$f" || exit 1; done

.PHONY: real
real: cx-present
	@test -n '$(REAL)' || { echo 'cx-platform-flow: no real/*.cx — the real-process programs are gone, not passing' >&2; exit 2; }
	@rc=0; for f in $(REAL); do \
	  CX_BIN='$(CX_BIN)' CX_NOLIVE_BIN='$(CX_NOLIVE_BIN)' '$(CX_BIN)' --allow-all "$$f" || rc=1; \
	done; \
	test $$rc -eq 0 || { echo 'real FAILED' >&2; exit 1; }

.PHONY: schema-sync
schema-sync: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-env tooling/integration_schema_check.cx

# The migration kit's skeleton data (flow.md §4.32): data/migration/ and the bytes stdlib/migration.cx
# carries are one set; `make migration-sync-write` rewrites the module's section from the files.
.PHONY: migration-sync migration-sync-write
migration-sync: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-env --allow-subprocess tooling/migration_bundle.cx --check

migration-sync-write: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-env --allow-subprocess tooling/migration_bundle.cx

# The migration primer (cx-private#1990): docs/llm/migration-primer.md is cx-platform/migration's `primer`,
# generated from the kit's data; `make migration-primer-write` rewrites it, the check holds the two equal.
.PHONY: migration-primer migration-primer-write
migration-primer: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-env tooling/migration_primer.cx --check

migration-primer-write: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-env tooling/migration_primer.cx

.PHONY: check
check: deps-check lint schema-sync migration-sync migration-primer corpus real

# ── check C of cx-private#2126: the cost shapes ─────────────────────────────
# cx-tooling's tooling/cost_shapes.cx reads this repository's cx code for the cost shapes a text
# scan can find (R1-R6, R8: a [$tail] walk, a splice build, an accumulator copied a call, a
# character a call, a durable verb in a loop, a value rendered and parsed again) and refuses an
# instance perf/cost-shapes-allow.cxd does not list. The list may only shrink: a fix lowers or
# removes its row in the same merge. The tool is deps/cx-tooling's when pinned, else the sibling
# checkout's (cx-private's deps/), else COST_SHAPES=<path>; no tool refuses (exit 2), never skips.
# make cost-shapes BASE=<rev> reads only the .cx files changed since <rev> (what a merge brings);
# without BASE it reads every file of the repository.
COST_SHAPES ?= $(firstword $(wildcard deps/cx-tooling/tooling/cost_shapes.cx ../cx-tooling/tooling/cost_shapes.cx))

.PHONY: cost-shapes
cost-shapes: cx-present
	@test -n '$(COST_SHAPES)' || { echo 'cost-shapes: no tooling/cost_shapes.cx (deps/cx-tooling or ../cx-tooling) — give COST_SHAPES=<path>' >&2; exit 2; }
	@if [ -n '$(BASE)' ]; then \
	  files=$$(git diff --name-only --diff-filter=d '$(BASE)'...HEAD -- '*.cx'); \
	  if [ -z "$$files" ]; then echo 'cost-shapes: no .cx file changed since $(BASE)'; exit 0; fi; \
	  '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd --scope $$files; \
	else '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd .; fi
