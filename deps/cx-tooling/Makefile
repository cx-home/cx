# cx-tooling — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# cx-tooling — the editor surface (vscode, neovim, tree-sitter, completions,
# syntax, the installer). ROLE=cx-release: a package repository, not one of the
# nine v-toolchain repositories — the `build` target and V_PATH plumbing are
# deleted. `cx-stdlib/diagram` (its source, spec and corpus) is Ring 1 and
# lives in cx-core-code beside its V half since cx-core-code#103 (D76c), so
# this repository carries no stdlib module and no corpus of its own; the
# lint and corpus targets grade whatever .cx/.cxd it carries (none today).
#
# THE THREE CROSS-CHECKS STAY IN cx (D59a): check-completions-drift and
# check-editor-surface-parity grade cx's verb table, lexer and LSP against the
# completions, grammars and the parity register here, and check_editor_distribution
# is a row of cx's release-verify; each reads this repository from cx's deps/.
# The grammar byte-identity check reads nothing of cx, so it is this gate's.
#
# NOTE: this repository's own bootstrap directory (tooling/, holding
# deps_sync.cx/deps_pins.cx per the template) is the SAME name as its own
# product content directory — this repo's [path prefix='tooling/'] rule
# already claims vscode/, lsp/, neovim/, syntax/, tree-sitter-cx/, web/,
# completions/, install/, linguist/ and repo-template/ (yes, a copy of the
# very template this file was copied from). No collision — deps_sync.cx and
# deps_pins.cx just land as two more files beside them — but it reads oddly
# and is worth a reader knowing about up front.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make check-tmlanguage-sync  the two TextMate grammar copies are byte-identical
#   make check       the gate: deps-check, lint, corpus, check-tmlanguage-sync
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

# the editor surface — this repository's own sources and corpus.
# CX_SOURCES excludes tooling/lsp/tests/*.cx and tooling/vscode/test/grammar/*.cx
# on purpose: those are LSP/grammar-highlighting test FIXTURES (three of the
# nine are deliberately malformed — cxls004_modify_attr_mismatch.cx,
# cxpath_completion_predicate.cx, vscode/test/grammar/basic.cx all refuse
# CXER0100 by design), consumed by the LSP/vscode test harnesses, not by
# `cx lint` — the same class as a core-data-style negative fixture.
CX_SOURCES := $(wildcard *.cx) $(wildcard scripts/*.cx) $(wildcard stdlib/*.cx) tooling/cost_shapes.cx tooling/cost_shapes_test.cx tooling/budget_check.cx tooling/budget_check_test.cx
CX_DOCS    := $(wildcard conformance/stdlib/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-tooling — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make check-tmlanguage-sync  the two grammar copies are byte-identical'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make check-sublime-syntax  cx.sublime-syntax is the generation of the canonical tmLanguage'
	@echo '  make check-nvim-queries  the nvim plugin'"'"'s queries are the grammar'"'"'s, byte for byte'
	@echo '  make cost-shapes-test  the cost-shape scan'"'"'s own test (one fixture a rule reads red)'
	@echo '  make cost-shapes  no cost shape outside perf/cost-shapes-allow.cxd (cx-private#2126 check C)'
	@echo '  make growth-census-test  the growth census'"'"'s own test (pass, fail, known, missing, stale, unrun, --base)'
	@echo '  make growth      every row of perf/growth.cxd 2.2x or less a doubling; every public verb a row or reason (cx-private#2126 checks A, D)'
	@echo '  make budget-check-test  the budget check'"'"'s own test (unrecorded, +10 % over, -10 % lower, --write, unrun)'
	@echo '  make budget      every row of perf/budget.cxd inside its bands (steps 5 %, bytes 1 %, flushes and refusals 5 %) (cx-private#2126 check B; BUDGET_WRITE=1 lowers or records rows)'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-tooling: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-tooling: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-tooling: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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
	@rc=0; for f in $(CX_SOURCES) $(CX_DOCS); do \
	  '$(CX_BIN)' lint "$$f" || rc=1; \
	done; \
	test $$rc -eq 0 || { echo 'lint FAILED' >&2; exit 1; }; \
	echo 'lint OK — $(words $(CX_SOURCES)) programs, $(words $(CX_DOCS)) corpus file(s)'

.PHONY: corpus
corpus: cx-present
	@for f in $(CORPUS); do '$(CX_BIN)' corpus --manual-clock "$$f" || exit 1; done

# ── TextMate grammar single-sourcing (#423, moved from cx's Makefile with the
# grammars, RULED: RS-12, D59a) — the canonical grammar is
# tooling/vscode/syntaxes/cx.tmLanguage.json (scope-tested via
# `npm run test:grammar`); tooling/syntax/cx.tmLanguage.json is a derived
# byte-identical copy for path-stable consumers (GitHub web view / Shiki /
# docs-site configs). Regenerate with `make sync-tmlanguage`.
.PHONY: check-tmlanguage-sync
check-tmlanguage-sync:
	@cmp -s tooling/vscode/syntaxes/cx.tmLanguage.json tooling/syntax/cx.tmLanguage.json \
		|| { echo "check-tmlanguage-sync: tooling/syntax/cx.tmLanguage.json has drifted from the canonical tooling/vscode/syntaxes/cx.tmLanguage.json — run 'make sync-tmlanguage'"; exit 1; }
	@echo "check-tmlanguage-sync: OK — tooling/syntax copy is byte-identical to the canonical vscode grammar"

.PHONY: check-sublime-syntax sync-sublime-syntax
# tooling/syntax/cx.sublime-syntax (bat, delta, lazygit) is GENERATED from the
# canonical tmLanguage by scripts/gen_sublime_syntax.cx — the gate regenerates
# it and compares byte for byte, so the two grammars cannot drift (cx-tooling#2).
check-sublime-syntax: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/gen_sublime_syntax.cx --check

sync-sublime-syntax: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/gen_sublime_syntax.cx

# ── the Neovim plugin's queries ───────────────────────────────────────────────
# tooling/neovim is the plugin root on the user's runtimepath, so it serves
# queries/cx/*.scm itself and nothing is copied into site/ (where a stale copy
# shadows the plugin's). Its copy is the grammar's tooling/tree-sitter-cx/
# queries/cx/ byte for byte: scripts/check_nvim_queries.cx refuses a missing,
# extra or differing file; `make sync-nvim-queries` refreshes the copy.
.PHONY: check-nvim-queries sync-nvim-queries
check-nvim-queries: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/check_nvim_queries.cx

sync-nvim-queries:
	@rm -f tooling/neovim/queries/cx/*.scm
	@cp tooling/tree-sitter-cx/queries/cx/*.scm tooling/neovim/queries/cx/
	@echo "sync-nvim-queries: tooling/neovim/queries/cx refreshed from tooling/tree-sitter-cx/queries/cx"

.PHONY: sync-tmlanguage
sync-tmlanguage:
	@cp tooling/vscode/syntaxes/cx.tmLanguage.json tooling/syntax/cx.tmLanguage.json
	@echo "sync-tmlanguage: tooling/syntax/cx.tmLanguage.json refreshed from tooling/vscode/syntaxes/"

# ── release hygiene (cx-private#1166, cx-tooling#3) ──────────────────────────
# A release label in prose is wrong one release later, and a spec path that
# resolves nowhere sends a reader to nothing: scripts/check_release_hygiene.cx
# (cx-core-code's gate, the same file) refuses both over every live file, a
# spec path resolved here or in a pin's deps/<repo>/ checkout. Survivors carry
# version-literal-ok / spec-path-ok.
.PHONY: release-hygiene
release-hygiene: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/check_release_hygiene.cx

.PHONY: check
check: deps-check lint corpus check-tmlanguage-sync check-sublime-syntax check-nvim-queries release-hygiene cost-shapes-test cost-shapes growth-census-test growth budget-check-test budget

# ── check C of cx-private#2126: the cost shapes ─────────────────────────────
# tooling/cost_shapes.cx reads a repository's cx code for the cost shapes a text scan can find
# (R1-R6, R8: a [$tail] walk, a splice build, an accumulator copied a call, a character a call, a
# durable verb in a loop, a value rendered and parsed again) and refuses an instance the
# repository's perf/cost-shapes-allow.cxd does not list; the list may only shrink (a fix lowers
# or removes its row in the same merge). Every repository carries the same target, reading this
# tool from deps/cx-tooling or the sibling checkout. cost-shapes-test is the tool's own test:
# one fixture a rule must read red, the clean fixture green, the allow-list rules hold.
# make cost-shapes BASE=<rev> reads only the .cx files changed since <rev> (what a merge brings);
# without BASE it reads every file of the repository.
COST_SHAPES ?= tooling/cost_shapes.cx

.PHONY: cost-shapes
cost-shapes: cx-present
	@if [ -n '$(BASE)' ]; then \
	  files=$$(git diff --name-only --diff-filter=d '$(BASE)'...HEAD -- '*.cx'); \
	  if [ -z "$$files" ]; then echo 'cost-shapes: no .cx file changed since $(BASE)'; exit 0; fi; \
	  '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd --scope $$files; \
	else '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd .; fi

.PHONY: cost-shapes-test
cost-shapes-test: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-subprocess --allow-env tooling/cost_shapes_test.cx

# ── checks A and D of cx-private#2126: the growth rows ──────────────────────
# tooling/growth_census.cx runs each row of a repository's perf/growth.cxd in a child cx as
# [$perf:growth BODY N] (cx-stdlib/perf: the verb at n, 2n and 4n, warmed, counted) and fails a
# row whose steps, bytes or flushes grow by more than 2.2x for 2x items, unless the row names an
# issue; and it fails a public verb with neither a row nor a reason.
# make growth BASE=<rev> reads only the .cx files changed since <rev> and judges only the public
# verbs new since <rev> (a new verb lands with its row); without BASE, every file and verb.
GROWTH_CENSUS ?= tooling/growth_census.cx

.PHONY: growth
growth: cx-present
	@if [ -n '$(BASE)' ]; then \
	  files=$$(git diff --name-only --diff-filter=d '$(BASE)'...HEAD -- '*.cx'); \
	  if [ -z "$$files" ]; then echo 'growth: no .cx file changed since $(BASE)'; exit 0; fi; \
	  '$(CX_BIN)' --allow-read --allow-subprocess --allow-env '$(GROWTH_CENSUS)' --rows perf/growth.cxd --base '$(BASE)' --scope $$files; \
	else '$(CX_BIN)' --allow-read --allow-subprocess --allow-env '$(GROWTH_CENSUS)' --rows perf/growth.cxd .; fi

.PHONY: growth-census-test
growth-census-test: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-subprocess --allow-env tooling/growth_census_test.cx

# ── check B of cx-private#2126: the budget rows ─────────────────────────────
# tooling/budget_check.cx runs each row of a repository's perf/budget.cxd in a child cx as
# [$perf:count BODY] (cx-stdlib/perf: the verb on a fixed input, warmed, counted) and fails a
# row whose steps, bytes, flushes or refusals read above the row by more than their band (steps,
# flushes, refusals 5 %; bytes 1 %: OVER), or below it by more (LOWER: the row is lowered in the
# same merge). make budget BUDGET_WRITE=1
# lowers a LOWER row and records a row with no counts; it never raises a row.
BUDGET_CHECK ?= tooling/budget_check.cx

.PHONY: budget
budget: cx-present
	@'$(CX_BIN)' --allow-read --allow-subprocess --allow-env $(if $(BUDGET_WRITE),--allow-write) '$(BUDGET_CHECK)' --rows perf/budget.cxd $(if $(BUDGET_WRITE),--write)

.PHONY: budget-check-test
budget-check-test: cx-present
	@'$(CX_BIN)' --allow-read --allow-write --allow-subprocess --allow-env tooling/budget_check_test.cx
