# cx-platform-ux — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12). Package
# repository: no V build section.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make oriel-real  scripts/oriel_real.sh — the ORIEL reference XAP real-server step
#                    [cannot run in this checkout alone — see README, flag F-U1]
#   make check       the gate: deps-check, lint, corpus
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

# cx-platform/ux cx-platform/ux-web cx-platform/ux-tui — this repository's own sources and corpus.
CX_SOURCES := $(wildcard x/*.cx)
CX_DOCS    := $(wildcard conformance/xap/*.cxd)
CORPUS     := $(CX_DOCS)

.PHONY: help
help:
	@echo 'cx-platform-ux — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make oriel-real  scripts/oriel_real.sh (cannot run here alone — F-U1)'
	@echo '  make check       all of the above except oriel-real'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-ux: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-ux: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-ux: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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

# scripts/oriel_real.sh boots the ORIEL reference XAP store and runs its five
# asserting instruments — but the store it boots lives under
# spec/03-approved/xap/demos/oriel/, which is cx-platform-xap's tree, not
# this repository's (flag F-U1 in the extraction report). This target exists
# so the gap is a named, run-and-see failure rather than a silent absence.
.PHONY: oriel-real
oriel-real:
	@sh scripts/oriel_real.sh

.PHONY: check
check: deps-check lint corpus
