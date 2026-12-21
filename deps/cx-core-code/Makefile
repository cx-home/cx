# cx-core-code — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# Replace cx-core-code, the cx-stdlib/* Ring 1 modules, code, cmd and the two ROLE lines, delete what does not apply.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make build       the V build, reading deps/ through -path [V repositories]
#   make release-hygiene  no stray release literal, no dead spec path (cx-private#1166)
#   make check       the gate: deps-check, lint, corpus, release-hygiene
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

# the cx-stdlib/* Ring 1 modules, code, cmd — this repository's own sources and corpus.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx)
CX_DOCS    := $(wildcard conformance/*.cxd) $(wildcard conformance/stdlib/*.cxd)
# `cx corpus FILE` grades the document/data lane only (RS-16); binding_api.cxd,
# code.cxd, code_diagram.cxd, migrate_namespace.cxd and xpath_31_parity.cxd are
# the program-eval lane (`[in-code ...]`/`[call ...]` cases) and REFUSE here
# (#1134) — cx-private's own fixtures grader (vcx/tests/fixtures_grader/) is
# their lane, not this target. `make corpus` grades the 55 data-lane suites.
CORPUS     := $(wildcard conformance/stdlib/*.cxd)

.PHONY: help
help:
	@echo 'cx-core-code — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make build       the V build [V repositories only]'
	@echo '  make wasm-stub-check  every C.mbedtls_* vcx/ declares has a wasm stub'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make bench-game  the ten Benchmarks Game programs at a small size (cx-private#1836)'
	@echo '  make check       all of the above'
	@echo '  make xlsx-bench  measure cx-stdlib/xlsx against python-calamine and XlsxWriter (QUICK=1: 2,000 rows) [not in check]'
	@echo '  make xlsx-crosscheck  cx-stdlib/xlsx against openpyxl and pandas, both directions [not in check]'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-core-code: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-core-code: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-core-code: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# The V search path this repository's pins produce: one deps/<repo>/vcx per V
# repository pinned, FIRST, then `@vmodules|@vlib` (spec §3.3). Derived from deps.cxd rather than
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

# ── release hygiene (cx-private#1166 C1) ─────────────────────────────────────
# A release label in prose is wrong one release later, and a spec path that
# resolves nowhere sends a reader to nothing: scripts/check_release_hygiene.cx
# refuses both over every live file, a spec path resolved here or in a pin's
# deps/<repo>/ checkout. Survivors carry version-literal-ok / spec-path-ok.

.PHONY: release-hygiene
release-hygiene: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/check_release_hygiene.cx

.PHONY: check
check: deps-check lint corpus wasm-stub-check release-hygiene bench-game pgo-train-check

# cx-core-code#68: the wasm build links scripts/wasm/stubs/mbedtls_stub.c in place
# of mbedtls, so every C.mbedtls_* function a vcx/ file declares needs a
# definition there — two were missing and the bundle failed to link. This reads
# the declarations against the stub on every check (no emscripten needed).
.PHONY: wasm-stub-check
wasm-stub-check:
	@missing=$$(for f in $$(grep -rhoE '^fn C\.mbedtls_[a-z0-9_]+' vcx --include='*.v' | sed 's/^fn C\.//' | sort -u); do \
	  grep -qE "[ *]$$f *\(" scripts/wasm/stubs/mbedtls_stub.c || echo "$$f"; done); \
	test -z "$$missing" || { echo "wasm-stub-check: no definition in scripts/wasm/stubs/mbedtls_stub.c for: $$missing" >&2; exit 1; }; \
	echo 'wasm-stub-check OK — every C.mbedtls_* vcx/ declares has a wasm stub'
	@$(MAKE) --no-print-directory wasm-stub-check-vfork

# cx-private#2126: the wasm bundle also compiles the V fork's own net.mbedtls (vcx/ imports it), so
# every <mbedtls/X.h> its non-test files include needs scripts/wasm/stubs/mbedtls/X.h, every
# C.mbedtls_* it declares or its C helpers call needs a definition in mbedtls_stub.c, and every
# C.MBEDTLS_* / MBEDTLS_ERR_* it names needs a #define in the stub headers. V ef79617281's
# session.c.v (ssl_cache.h, ssl_ticket.h, platform_util.h) failed build-playground with none of them.
# WASM_STUB_VROOT: the V the wasm build uses — this repository's third_party/v, a front door's
# (deps/cx-core-code/../../third_party/v), or the v on PATH.
WASM_STUB_VROOT ?= $(firstword $(wildcard $(CURDIR)/third_party/v/vlib $(CURDIR)/../../third_party/v/vlib) $(shell d=$$(dirname "$$(readlink -f "$$(command -v v)" 2>/dev/null)" 2>/dev/null); test -d "$$d/vlib" && echo "$$d/vlib"))
.PHONY: wasm-stub-check-vfork
wasm-stub-check-vfork:
	@vl='$(patsubst %/vlib,%,$(WASM_STUB_VROOT))/vlib/net/mbedtls'; \
	test -d "$$vl" || { echo "wasm-stub-check: no V net.mbedtls at '$$vl' (set WASM_STUB_VROOT=<V root>/vlib)" >&2; exit 1; }; \
	src=$$(ls "$$vl"/*.v "$$vl"/*.h | grep -v '_test\.[vh]$$'); \
	hdr=$$(grep -hoE '#include <mbedtls/[a-z0-9_]+\.h>' $$src | sed -E 's/.*<mbedtls\/(.*)>/\1/' | sort -u); \
	fns=$$( { grep -hoE '^fn C\.mbedtls_[a-z0-9_]+' $$src | sed 's/^fn C\.//'; \
	         grep -hoE '(^|[^a-z0-9_])mbedtls_[a-z0-9_]+ *\(' $$(echo "$$src" | grep '\.h$$') | grep -oE 'mbedtls_[a-z0-9_]+'; } | sort -u); \
	tys=$$(grep -hoE '(^|[^a-z0-9_])mbedtls_[a-z0-9_]+_(context|session|config)[ *]+[a-z*]' $$(echo "$$src" | grep '\.h$$') | grep -oE 'mbedtls_[a-z0-9_]+' | grep -vxF "$$fns" | sort -u); \
	cst=$$( { grep -hoE 'C\.MBEDTLS_[A-Z0-9_]+' $$src | sed 's/^C\.//'; grep -hoE 'MBEDTLS_ERR_[A-Z0-9_]+' $$(echo "$$src" | grep '\.h$$'); } | sort -u); \
	miss=""; \
	for h in $$hdr; do test -f "scripts/wasm/stubs/mbedtls/$$h" || miss="$$miss header:$$h"; done; \
	for f in $$fns; do grep -qE "[ *]$$f *\(" scripts/wasm/stubs/mbedtls_stub.c || miss="$$miss fn:$$f"; done; \
	for t in $$tys; do grep -qE "} *$$t;" scripts/wasm/stubs/mbedtls/*.h || miss="$$miss type:$$t"; done; \
	for c in $$cst; do grep -qE "#define +$$c " scripts/wasm/stubs/mbedtls/*.h || miss="$$miss const:$$c"; done; \
	test -z "$$miss" || { echo "wasm-stub-check: the V fork's net.mbedtls ($$vl) needs wasm stubs for:$$miss" >&2; exit 1; }; \
	echo "wasm-stub-check OK — every header, C.mbedtls_* fn, type and constant of the V fork's net.mbedtls has a wasm stub ($$vl)"

# cx-private#2019: scripts/pgo_train.sh (build-pgo's training run) must never train silently — the
# linux x86-64 release build's instrumented cx failed its training runs and the script printed its
# success line anyway, so build-pgo said only "wrote no profile". A stand-in instrumented cx whose
# every run prints an error and exits 1 must make the script exit non-zero WITH that error shown; a
# stand-in whose runs exit 0 must exit 0. No cx is built or run (about a second).
# https://github.com/cx-home/cx-core-code/issues/464: the second stand-in also writes its arguments
# into ok.out, and they must show documents converted on the command line (cx --from=A --to=B). A route
# the training never takes is compiled as cold code, and its speed moves from build to build. The collector's
# settings must not follow the box's load either, and one run must collect with one marker.
.PHONY: pgo-train-check
pgo-train-check:
	@d=$$(mktemp -d "$${TMPDIR:-/tmp}/cx-pgo-train-check.XXXXXX") && [ -d "$$d" ] || { echo "pgo-train-check: no scratch directory" >&2; exit 2; }; \
	printf '#!/bin/sh\necho "pgo-train-check: forced training failure" >&2\nexit 1\n' > $$d/cx-fail; \
	printf '#!/bin/sh\necho "cx-ok: $$*" >> "%s"\necho "cx-ok-gc: weigh=$$VGC_STOP_WEIGH load-gate=$$VGC_WALK_LOAD_GATE markers=$$VGC_MARK_WORKERS" >> "%s"\nexit 0\n' "$$d/ok.out" "$$d/ok.out" > $$d/cx-ok; chmod +x $$d/cx-fail $$d/cx-ok; \
	sh scripts/pgo_train.sh $$d/cx-fail > $$d/fail.out 2>&1; rc=$$?; \
	sh scripts/pgo_train.sh $$d/cx-ok >> $$d/ok.out 2>&1; rc_ok=$$?; untrained=""; \
	for c in json:json json:yaml json:xml json:cx yaml:json xml:json cx:json csv:json; do \
	  grep -q -e "^cx-ok: --from=$${c%%:*} --to=$${c##*:} " $$d/ok.out || untrained="$$untrained $$c"; done; \
	loadgc=$$(grep '^cx-ok-gc:' $$d/ok.out | grep -vc 'weigh=0 load-gate=0'); grep -q '^cx-ok-gc:.*markers=1$$' $$d/ok.out; serial=$$?; \
	cat $$d/fail.out > $$d/report; grep -q 'forced training failure' $$d/fail.out; shown=$$?; \
	rm -f $$d/cx-fail $$d/cx-ok $$d/fail.out $$d/ok.out; \
	if [ $$rc -eq 0 ]; then echo "pgo-train-check: a training run where every program fails exited 0 — the profile would be empty and nothing said why" >&2; tail -5 $$d/report >&2; rm -f $$d/report; rmdir $$d; exit 1; fi; \
	if [ $$shown -ne 0 ]; then echo "pgo-train-check: the failing training run's error was not shown" >&2; tail -5 $$d/report >&2; rm -f $$d/report; rmdir $$d; exit 1; fi; \
	rm -f $$d/report; rmdir $$d; \
	if [ $$rc_ok -ne 0 ]; then echo "pgo-train-check: a training run whose programs exit 0 failed (rc $$rc_ok)" >&2; exit 1; fi; \
	if [ -n "$$untrained" ]; then echo "pgo-train-check: the training run converts no document on these routes:$$untrained (cx --from=A --to=B) — each would be compiled as cold code" >&2; exit 1; fi; \
	if [ "$$loadgc" -ne 0 ]; then echo "pgo-train-check: $$loadgc training runs let the collector choose its markers by the box's load (VGC_STOP_WEIGH=0 VGC_WALK_LOAD_GATE=0 unset) — a busy build box would train the parallel collector cold" >&2; exit 1; fi; \
	if [ $$serial -ne 0 ]; then echo "pgo-train-check: no training run collects with one marker (VGC_MARK_WORKERS=1) — the serial collector would be compiled as cold code" >&2; exit 1; fi; \
	echo 'pgo-train-check OK — a training run where every program fails exits non-zero with its error shown; the run converts documents on the command line'

# ── the Benchmarks Game gate (cx-private#1836 step 0) ─────────────────────────
# The ten programs (bench/game/, the cx ports of cx-examples' benchmarks) at a
# fixed small size: each answer exact against its recorded sha256, each run's
# user CPU under 3x the recorded baseline — a step-cost regression or a
# quadratic collection fails the build as a wrong answer does.
.PHONY: bench-game
bench-game: cx-present
	@CX_BIN='$(CX_BIN)' bash scripts/bench_game.sh

# ── cx-stdlib/xlsx: the measurement and the Python cross-check (cx-core-code#157) ──
# Not in `check`: they build a Python 3.12 venv (vcx/target/xlsx-bench/venv, from
# bench/xlsx/python/requirements.txt, the Homebrew PGO+LTO interpreter) and the
# excelize program, and the full measurement wants a quiet box (load1 < 12).
# CX_BIN is the cx measured and checked: it must carry cx-stdlib/xlsx.
.PHONY: xlsx-bench
xlsx-bench: cx-present
	@'$(CX_BIN)' --allow-all scripts/xlsx_bench.cx $(if $(QUICK),--quick)

.PHONY: xlsx-crosscheck
xlsx-crosscheck: cx-present
	@'$(CX_BIN)' --allow-all scripts/xlsx_crosscheck.cx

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
# verb is judged (a census: 1,242 verbs on 12-08, their rows come from piece 6).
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
