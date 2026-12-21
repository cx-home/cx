# cx-platform-xsp — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make build       the V build, reading deps/ through -path [V repositories]
#   make check       the gate: deps-check, lint, corpus, build   (V=<fork v>)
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

# cx-platform/xsp-auth — this repository's own sources and corpus (the frame
# codec cx-stdlib/xsp, Ring 1, lives in cx-core-code since cx-core-code#103).
# The corpus sits one directory down (conformance/xap/xsp-auth.cxd); make's
# wildcard reads `**` as `*`, which is exactly that depth.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx)
CX_DOCS    := $(wildcard conformance/**/*.cxd) $(wildcard conformance/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-platform-xsp — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make build       the V build [V repositories only]'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-xsp: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-xsp: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-xsp: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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

# ── the build ───────────────────────────────────────────────────────────────
#
# deps-check first and always: a build against a drifted checkout is a build of
# something nobody pinned.
#
# WHAT IS BUILT. This repository's V code is ONE module, vcx/xsp/ (`module
# xsp`), and a module is not a program: V has no `build` verb and no
# `v <dir>` for a directory without `fn main` (the template's
# `v -path … build vcx/` names a file called `build` and fails before it
# reads a line — the gap every earlier V skeleton carried). So the build
# compiles the module the way a consumer does, as a shared object's C: the
# parser, the checker and the C generator run over vcx/xsp/ and every module
# it imports (`code` from the cx-core-code pin, `cx` from cx-core-data's), and a
# type error, a missing `pub`, or an import of a module no pin provides fails
# here. The C is written under build/ and not handed to a C compiler: linking
# module `cx` needs the RE2 archive the front door builds, which is the
# front door's artifact, not this repository's.
#
# THE SEARCH PATH puts this repository's own vcx/ first (V resolves `import
# xsp` from there when a pin imports it), then the pins, then V's own roots.
# V is the fork deps.cxd's `v-fork` column names; `V=` says where it is.
V ?= v

.PHONY: build
build: deps-check
	@mkdir -p build
	@'$(V)' -path '$(CURDIR)/vcx|$(V_PATH)' -shared -o build/xsp.c vcx/xsp/ \
	  && echo "build OK — vcx/xsp/ (module xsp) compiled to build/xsp.c"

.PHONY: check
check: deps-check lint corpus build
