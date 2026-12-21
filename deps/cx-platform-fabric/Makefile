# cx-platform-fabric — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# Replace cx-platform-fabric, cx-platform/fabric and the two ROLE lines, delete what does not apply.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make build       the V build, reading deps/ through -path [V repositories]
#   make check       the gate: deps-check, lint, corpus, build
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

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

# cx-platform/fabric — this repository's own sources and corpus.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx) $(wildcard tooling/cxfabric/*.cx)
CX_DOCS    := $(wildcard conformance/**/*.cxd) $(wildcard conformance/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-platform-fabric — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make build       the V build [V repositories only]'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-fabric: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-fabric: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-fabric: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# The V search path this repository's pins produce: `@vlib|@vmodules` plus one
# deps/<repo> per V repository pinned. Derived from deps.cxd rather than
# written twice, so a pin that lands is on the build's path the same minute.
V_PATH = $(shell '$(CX_BIN)' --allow-all $(DEPS_SYNC) --vpath)

# ── the gate ────────────────────────────────────────────────────────────────

.PHONY: lint
lint: cx-present
	@rc=0; for f in $(CX_SOURCES) $(CX_DOCS); do \
	  '$(CX_BIN)' lint "$$f" || rc=1; \
	done; \
	test $$rc -eq 0 || { echo 'lint FAILED' >&2; exit 1; }; \
	echo 'lint OK — $(words $(CX_SOURCES)) programs, $(words $(CX_DOCS)) corpus file(s)'

.PHONY: corpus
corpus: cx-present
	@for f in $(CORPUS); do '$(CX_BIN)' corpus --manual-clock "$$f" || exit 1; done

# ── the build [V repositories only — delete in a package repository] ────────
#
# deps-check first and always: a build against a drifted checkout is a build of
# something nobody pinned.

.PHONY: build
build: deps-check
	@v -path '$(V_PATH)' build vcx/

.PHONY: check
check: deps-check lint corpus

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

# ── checks A and D of cx-private#2126: the growth rows ──────────────────────
# cx-tooling's tooling/growth_census.cx runs each row of perf/growth.cxd in a child cx as
# [$perf:growth BODY N] (the verb at n, 2n and 4n, warmed, counted) and fails a row whose steps,
# bytes or flushes grow by more than 2.2x for 2x items, unless the row names an issue; and it
# fails a public verb with neither a row nor a reason. The tool comes from deps/cx-tooling or the
# sibling checkout, else GROWTH_CENSUS=<path>. make growth BASE=<rev> (a merge) reads only the .cx
# files changed since <rev> and judges only the public verbs new since <rev>; without BASE every
# verb is judged (a census: the verbs that predate it get their rows or reasons from piece 6).
GROWTH_CENSUS ?= $(firstword $(wildcard deps/cx-tooling/tooling/growth_census.cx ../cx-tooling/tooling/growth_census.cx))

.PHONY: growth
growth: cx-present
	@test -n '$(GROWTH_CENSUS)' || { echo 'growth: no tooling/growth_census.cx (deps/cx-tooling or ../cx-tooling) — give GROWTH_CENSUS=<path>' >&2; exit 2; }
	@if [ -n '$(BASE)' ]; then \
	  files=$$(git diff --name-only --diff-filter=d '$(BASE)'...HEAD -- '*.cx'); \
	  if [ -z "$$files" ]; then echo 'growth: no .cx file changed since $(BASE)'; exit 0; fi; \
	  '$(CX_BIN)' --allow-read --allow-subprocess --allow-env '$(GROWTH_CENSUS)' --rows perf/growth.cxd --base '$(BASE)' --scope $$files; \
	else '$(CX_BIN)' --allow-read --allow-subprocess --allow-env '$(GROWTH_CENSUS)' --rows perf/growth.cxd .; fi

# ── check B of cx-private#2126: the budget rows ─────────────────────────────
# cx-tooling's tooling/budget_check.cx runs each row of perf/budget.cxd in a child cx as
# [$perf:count BODY] (the verb on a fixed input, warmed, counted) and fails a row whose steps,
# bytes, flushes or refusals read above the row by more than their band (steps, flushes, refusals
# 5 %; bytes 1 %: OVER), or below it by more (LOWER: the row is lowered in the same merge).
# make budget BUDGET_WRITE=1 lowers a LOWER row and records a row with no counts; it never raises
# one. The tool comes from deps/cx-tooling or the sibling checkout, else BUDGET_CHECK=<path>.
BUDGET_CHECK ?= $(firstword $(wildcard deps/cx-tooling/tooling/budget_check.cx ../cx-tooling/tooling/budget_check.cx))

.PHONY: budget
budget: cx-present
	@test -n '$(BUDGET_CHECK)' || { echo 'budget: no tooling/budget_check.cx (deps/cx-tooling or ../cx-tooling) — give BUDGET_CHECK=<path>' >&2; exit 2; }
	@'$(CX_BIN)' --allow-read --allow-subprocess --allow-env $(if $(BUDGET_WRITE),--allow-write) '$(BUDGET_CHECK)' --rows perf/budget.cxd $(if $(BUDGET_WRITE),--write)
