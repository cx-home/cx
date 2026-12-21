# cx-platform-xap — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# Replace cx-platform-xap, cx-platform/xap and the two ROLE lines, delete what does not apply.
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

# cx-platform/xap — this repository's own sources. Explicit per-directory
# wildcards (the store/fabric skeletons' shape), not a recursive find: xap's
# tree also carries reference/archetypes and market/*.cxd with no .cx of
# their own, and examples/platform/together/sso-flow-xap/ is a MULTI-REPO
# demo (imports ../../../../deps/cx-platform-flow/... and
# .../cx-platform-sso/...) that lints/runs only when those two repositories'
# deps/ checkouts are also present — flagged in REPORT-REPO.md, not solved
# here.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx) \
              $(wildcard bench/xap/*.cx) $(wildcard packages/*/*.cx) \
              $(wildcard examples/htmx/*.cx) $(wildcard examples/htmx/*/*.cx) \
              $(wildcard examples/platform/xap/*/*.cx) \
              $(wildcard reference/acme/*.cx) $(wildcard reference/shop/*.cx) \
              $(wildcard reference/shop-web-client/*.cx) \
              $(wildcard tooling/cxxap/*.cx)
CX_DOCS    := $(wildcard conformance/**/*.cxd) $(wildcard conformance/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-platform-xap — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make test-oriel-drive-report  the ORIEL drive names a failed step (no server)'
	@echo '  make build       the V build [V repositories only]'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-xap: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-xap: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-xap: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# The V search path this repository's pins produce: `@vlib|@vmodules` plus one
# deps/<repo> per V repository pinned (cx-private, for `code` and — until it
# has its own leave — `fabric`; net, mail, db, store, identity for their own
# V modules). Derived from deps.cxd rather than written twice.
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

# ── the §1.2 contract-revision gate (cx-platform-xap#7; RULED: 1272-a1) ───────
# scripts/check_contract_revision.sh refuses a tree whose distribution-spec §1.2
# body moved without a bump or a deliberate re-pin, and a compiled revision or
# toolchain stamp (vcx/xap/xap_contract_revision.v) that drifted from the spec
# and VERSION. It left the front door with this repository (K7) and no step ran
# it, so §1.2 moved three times unacknowledged; it is part of `check` now.
# VERSION is the front door's — read through CX_FRONT_DOOR_ROOT, the front door
# this checkout is pinned under, or CX_BIN's own version line.
.PHONY: check-contract-revision contract-revision-regen contract-revision-repin
check-contract-revision: cx-present
	@CX_BIN='$(CX_BIN)' bash scripts/check_contract_revision.sh

contract-revision-regen: cx-present
	@CX_BIN='$(CX_BIN)' bash scripts/gen_contract_revision.sh

contract-revision-repin: cx-present
	@CX_BIN='$(CX_BIN)' bash scripts/gen_contract_revision.sh --repin

# The ORIEL drive names its failure (cx-platform-xap#35): a failed step prints
# the sub-checks that failed and the transport error behind them. No server,
# no network — it grades spec/03-approved/xap/demos/oriel/drive-report.cx.
.PHONY: test-oriel-drive-report
test-oriel-drive-report: cx-present
	@out=$$('$(CX_BIN)' --allow-read --allow-write spec/03-approved/xap/demos/oriel/drive-report-test.cx 2>&1); \
	echo "$$out" | grep -q '^drive-report: 2 of 2 named, green unchanged$$' || { \
	  echo "$$out" >&2; echo 'test-oriel-drive-report FAILED' >&2; exit 1; }; \
	echo 'test-oriel-drive-report OK — 2 of 2 named, green unchanged'

.PHONY: check
check: deps-check lint corpus check-contract-revision test-oriel-drive-report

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
