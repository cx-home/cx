# cx-platform-shell — the component gate.
#
# The shape of cx-platform-ux's Makefile, which is cx's
# tooling/repo-template/Makefile (RULED: RS-7, RS-12). Package repository: no V
# build section.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus with `cx corpus`
#   make check       the gate: deps-check, lint, corpus
#
# THE PINS. deps.cxd names every repository this one builds on, at a sha.
# `make deps` fetches them; `make deps-check` asserts they are where the
# document says. Both REFUSE — a stale pin, or a deps/ checkout that has
# drifted, fails the target. It never warns.
#
# CORPUS. A released cx grades a .cxd itself: `cx corpus FILE` (RULED: RS-16) —
# exit 0 when every enforced case passes, 1 naming the failed case, 2 on a
# refused document suite. `make check` runs it; a skipped grade never looks
# green, and an empty corpus is a failure, not a pass.

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

# cx-platform/shell — this repository's own sources and corpus
# (spec/03-approved/platform/shell.md): the module in x/, the terminal entry,
# the corpus fixtures, the real-cx cases and the bundle.
CX_SOURCES := $(wildcard x/*.cx) tooling/cx-shell.cx $(wildcard conformance/fixtures/*.cx) $(wildcard real/*.cx) shell.xap.cxd
CX_DOCS    := $(wildcard conformance/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-platform-shell — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make real        real/shell_real.cx: a verb in a child cx, serve over a socket, the bare host'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-shell: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-shell: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-shell: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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
	@test -n '$(CORPUS)' || { echo 'corpus: no conformance/*.cxd — an empty corpus is not a pass' >&2; exit 1; }
	@for f in $(CORPUS); do '$(CX_BIN)' corpus "$$f" || exit 1; done

.PHONY: real
real: cx-present
	@CX_BIN='$(CX_BIN)' '$(CX_BIN)' --allow-all real/shell_real.cx

.PHONY: check
check: deps-check lint corpus real
