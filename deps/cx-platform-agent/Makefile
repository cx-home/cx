# cx-platform-agent — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12).
# A PACKAGE repository (pure CX): no V build section, no build step.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make real        run the real-socket programs with CX_BIN [see REAL below]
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
# REAL. What no `.cxd` case can hold — a REAL loopback round trip between two
# `cx` processes (an MCP client and server, an A2A server and client, an
# Ollama-shaped chat endpoint) — is a real-socket program under real/ that
# spawns CX_BIN for every server and client and exits 1 naming the failed case
# (RULED: RS-31, owner D64c: a package repository tests itself in CX). They were
# V test files cx had to run for this repository; nothing here needs V now.
# Each program runs from the repository root and owns its own 800-wide port band.

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

# cx-platform/tools, cx-platform/mcp, cx-platform/mcp-server, cx-platform/a2a, cx-platform/a2a-xap, cx-platform/llm,
# cx-platform/run, cx-platform/adjudicate — this repository's own sources and corpus.
CX_SOURCES := $(wildcard x/*.cx) $(wildcard conformance/tools-export/*.cx) \
              $(wildcard real/*.cx) $(wildcard real/progs/*.cx)
CX_DOCS    := $(wildcard conformance/x/*.cxd)
CORPUS     := $(CX_DOCS)
REAL       := $(wildcard real/*_real.cx)

.PHONY: help
help:
	@echo 'cx-platform-agent — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make real        run $(REAL) (real loopback sockets)'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-agent: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-agent: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-agent: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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

.PHONY: real
real: cx-present
	@test -n '$(REAL)' || { echo 'cx-platform-agent: no real/*_real.cx — the real-socket programs are gone, not passing' >&2; exit 2; }
	@rc=0; for f in $(REAL); do \
	  CX_BIN='$(CX_BIN)' '$(CX_BIN)' --allow-all "$$f" || rc=1; \
	done; \
	test $$rc -eq 0 || { echo 'real FAILED' >&2; exit 1; }

.PHONY: check
check: deps-check lint corpus real
