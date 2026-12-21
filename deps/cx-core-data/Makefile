# cx-core-data — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# cx-core-data — the data format (reader, writer, canonical form, schema,
# codecs, libcx-core, the data-only cx). A V repository: the build section
# stays.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus with its OWN data cx [see CORPUS]
#   make build       the V build: the data cx, vcx/target/cx   [V repositories]
#   make release-hygiene  no stray release literal, no dead spec path (cx-private#1166, #53)
#   make test-arrow  vcx/arrow's tests built with -d cx_arrow_files [ARROW_DIR=<Arrow C++ prefix>]
#   make check       the gate: deps-check, lint, build, test-arrow, corpus, release-hygiene
#
# THE PINS. deps.cxd names every repository this one builds on, at a sha.
# `make deps` fetches them; `make deps-check` asserts they are where the
# document says. Both REFUSE — a stale pin, or a deps/ checkout that has
# drifted, fails the target. It never warns: #1591, "the union step in `cx`
# FAILS on a stale pin, never warns (the `cx-v` lesson)".
#
# CORPUS. A cx grades a .cxd itself: `cx corpus FILE` (RULED: RS-16) — exit 0
# when every enforced case passes, 1 naming the failed case, 2 on a refused
# document suite. Since D56a the cx that grades THIS corpus is this
# repository's own build — the data cx `make build` writes — because the
# grading cores a data corpus file needs (the document, diff, lint, fmt and
# streaming-write lanes, vcx/grading/) are Ring 0 and live here. An
# `[in-code …]` case (extended.cxd, identity_hash.cxd) is reported OTHER-LANE
# by name: this artifact has no evaluator, and cx's union grades those cases
# with the full cx. `make check` runs it; a skipped grade never looks green.
#
# ONE FILE IS REFUSED BY NAME, and the refusal is itself checked:
# data_bin_arrow.cxd is the Arrow shape, whose runner links the C Arrow shim
# (cx's vcx/tests/runners/conformance/data_bin_arrow_run.v over vcx/arrow/),
# and no lane of `cx corpus` grades it (RULED: D55c). `make corpus` asserts
# that `cx corpus` still REFUSES it (exit 2, naming the Arrow runner) — the
# day a lane grades it, this rule fails and the file moves into CORPUS.

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

# the data format — this repository's own sources and corpus. No stdlib/ or
# scripts/ here: the 13 .cx files are conformance/fixture documents, not
# programs (no [?lib] import anywhere in this repository — see deps.cxd's [doc]).
# fixtures/errors/*.cx are EXCLUDED from lint on purpose: unclosed.cx and
# nested_unclosed.cx are deliberately-malformed negative fixtures consumed by
# conformance/lint.cxd, conformance/fmt.cxd and conformance/streaming_write.cxd
# (grep confirms it) — `cx lint` refusing them (CXER0100) is the fixture doing
# its job, not a lint target to fix.
CX_SOURCES := $(wildcard conformance/*.cx) $(wildcard fixtures/*.cx) $(wildcard fixtures/bench/*.cx) $(wildcard fixtures/stream/*.cx)
CX_DOCS    := $(wildcard conformance/*.cxd)
CORPUS_REFUSED := conformance/data_bin_arrow.cxd
CORPUS     := $(filter-out $(CORPUS_REFUSED),$(CX_DOCS))

# THE BUILD'S INPUTS. The data cx compiles from this repository's vcx/ with the
# V fork deps.cxd's v-fork column names (V=<its v>, default: `v` on PATH) and
# links RE2: the shim here (vcx/deps/re2_shim) against a built RE2 checkout
# (RE2_DIR=<dir holding re2/ headers and obj/libre2.a> — cx's third_party/re2,
# `make -C third_party/re2 obj/libre2.a` there).
V        ?= $(shell command -v v 2>/dev/null)
RE2_DIR  ?=
CX_GC    ?= -gc e
TARGET   := vcx/target
DATA_CX  := $(TARGET)/cx
ifeq ($(shell uname -s),Darwin)
  AR_STATIC := /usr/bin/libtool -static -o
else
  AR_STATIC := ar rcs
endif
V_SOURCES := $(shell find vcx -name '*.v' -not -name '*_test.v' -not -path 'vcx/target/*' 2>/dev/null)

.PHONY: help
help:
	@echo 'cx-core-data — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with this repository'"'"'s own cx corpus (RS-16, D56a); $(CORPUS_REFUSED) refused by name'
	@echo '  make build       the V build: the data cx, $(DATA_CX) [V repositories only]'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx that runs the pin transport and lint (default: the one on PATH)'
	@echo '  V=<path>         the V fork deps.cxd names (default: v on PATH)'
	@echo '  RE2_DIR=<dir>    a built RE2 checkout (obj/libre2.a), for the build'
	@echo '  make test-arrow  vcx/arrow'"'"'s tests built with -d cx_arrow_files'
	@echo '  ARROW_DIR=<dir>  an Arrow C++ prefix with Parquet (lib/pkgconfig/arrow.pc), for test-arrow'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-core-data: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-core-data: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-core-data: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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
corpus: $(DATA_CX)
	@for f in $(CORPUS); do '$(DATA_CX)' corpus --manual-clock "$$f" || exit 1; done
	@for f in $(CORPUS_REFUSED); do \
	  '$(DATA_CX)' corpus --manual-clock "$$f" > /dev/null 2> $(TARGET)/refused.err; rc=$$?; \
	  if [ $$rc -ne 2 ] || ! grep -q 'data_bin_arrow_run.v' $(TARGET)/refused.err; then \
	    echo "corpus: $$f was expected REFUSED by name (exit 2, naming the Arrow runner); got exit $$rc:" >&2; \
	    cat $(TARGET)/refused.err >&2; exit 1; \
	  fi; \
	  echo "$$f: REFUSED by name, as ruled (D55c) — the Arrow lane is data_bin_arrow_run.v's, in cx"; \
	done
	@echo 'corpus OK — $(words $(CORPUS)) file(s) graded by $(DATA_CX), $(words $(CORPUS_REFUSED)) refused by name'

# ── the build [V repositories only — delete in a package repository] ────────
#
# deps-check first and always: a build against a drifted checkout is a build of
# something nobody pinned.

#
# THIS repository's vcx/ comes FIRST on the path, then the pins' roots: a
# pinned repository's copy of a module this one owns (the cx-private pin still
# carries its old vcx/cx, vcx/fixtures, …) must never shadow the source here.

.PHONY: build
build: $(DATA_CX)

.PHONY: build-inputs-present
build-inputs-present:
	@test -n '$(V)' && test -x '$(V)' || { echo 'cx-core-data: no V (V=<path to the V fork deps.cxd names>, or v on PATH)' >&2; exit 2; }
	@test -n '$(RE2_DIR)' && test -f '$(RE2_DIR)/obj/libre2.a' || { echo 'cx-core-data: RE2_DIR=$(RE2_DIR) holds no obj/libre2.a — point it at a built RE2 checkout (cx'"'"'s third_party/re2)' >&2; exit 2; }

$(TARGET)/libcx_re2_shim.a: vcx/deps/re2_shim/re2_shim.cc vcx/deps/re2_shim/re2_shim.h | build-inputs-present
	@mkdir -p $(TARGET)
	c++ -std=c++17 -O2 -fPIC -I'$(RE2_DIR)' -Ivcx/deps/re2_shim -c vcx/deps/re2_shim/re2_shim.cc -o $(TARGET)/cx_re2_shim.o
	rm -f $@
	$(AR_STATIC) $@ $(TARGET)/cx_re2_shim.o

$(DATA_CX): $(V_SOURCES) $(TARGET)/libcx_re2_shim.a deps.cxd | deps-check build-inputs-present
	'$(V)' -path '$(CURDIR)/vcx|$(V_PATH)' -n -w -cc cc $(CX_GC) \
	  -d cx_re2_lib_dir='$(CURDIR)/$(TARGET)' -d cx_re2_static='$(RE2_DIR)/obj/libre2.a' \
	  -o $(DATA_CX) vcx/cmd_data/
	@echo "build OK — $(DATA_CX) ($$('$(CURDIR)/$(DATA_CX)' --version | head -1), the data profile)"

# ── the Arrow tests (cx-core-data#88) ───────────────────────────────────────
#
# vcx/arrow's tests (the C-Data bridge, the table columns, and the Parquet and
# Arrow IPC round trips) are built with -d cx_arrow_files. Without that flag the
# round trips compile to no-ops, which is how #88's red went unseen. They link an
# Arrow C++ with Parquet (ARROW_DIR=<prefix holding lib/pkgconfig/arrow.pc and
# parquet.pc>, such as cx's deps/cx-core-code/vcx/target/arrow-cpp; left empty,
# pkg-config's own path) and the shim built here from vcx/arrow/shim. With no
# Arrow found, the gate REFUSES rather than skipping.
ARROW_DIR ?=
ARROW_PC  := PKG_CONFIG_PATH='$(if $(ARROW_DIR),$(ARROW_DIR)/lib/pkgconfig)':"$$PKG_CONFIG_PATH"
ARROW_SHIM_LIB := $(TARGET)/libcx_arrow_shim.a

.PHONY: arrow-inputs-present
arrow-inputs-present:
	@$(ARROW_PC) pkg-config --exists arrow parquet || { echo 'cx-core-data: no Arrow C++ with Parquet on pkg-config'"'"'s path — ARROW_DIR=<prefix holding lib/pkgconfig/arrow.pc and parquet.pc> (cx'"'"'s deps/cx-core-code/vcx/target/arrow-cpp)' >&2; exit 2; }

$(ARROW_SHIM_LIB): vcx/arrow/shim/cx_arrow_shim.cc vcx/arrow/shim/cx_arrow_shim.h | arrow-inputs-present
	@mkdir -p $(TARGET)
	c++ -std=c++20 -O2 -fPIC $$($(ARROW_PC) pkg-config --cflags arrow parquet) -c vcx/arrow/shim/cx_arrow_shim.cc -o $(TARGET)/cx_arrow_shim.o
	rm -f $@
	$(AR_STATIC) $@ $(TARGET)/cx_arrow_shim.o

.PHONY: test-arrow
test-arrow: $(TARGET)/libcx_re2_shim.a $(ARROW_SHIM_LIB) | deps-check build-inputs-present arrow-inputs-present
	@# the flags ride in VFLAGS: `v test` re-runs v per file, and a -path given on its own command
	@# line reaches that shell unquoted, where its '|' splits it
	$(ARROW_PC) VFLAGS='-path "$(CURDIR)/vcx|$(V_PATH)" -enable-globals $(CX_GC) -d cx_re2_lib_dir="$(CURDIR)/$(TARGET)" -d cx_re2_static="$(RE2_DIR)/obj/libre2.a" -d cx_arrow_files -d cx_arrow_shim_lib="$(CURDIR)/$(ARROW_SHIM_LIB)"' \
	  '$(V)' -cc cc test vcx/arrow/
	@echo 'test-arrow OK — vcx/arrow built with -d cx_arrow_files'

.PHONY: release-hygiene
release-hygiene: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/check_release_hygiene.cx

.PHONY: check
check: deps-check lint build test-arrow corpus release-hygiene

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
