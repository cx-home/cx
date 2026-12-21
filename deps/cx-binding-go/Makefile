# cx-binding-go — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12) and
# adapted for a binding repository (RULED: RS-3, RS-7): this repo is neither a
# CX package nor a V product, so `lint` and `corpus` are deleted — it holds no
# .cx/.cxd files (module=none) and a target with no input is a skip dressed as
# a pass. `build` is deleted too: the binding's test suite needs a `libcx`
# built from the pinned cx-core-code/vcx tree, and nothing in this filtered
# tree's own README/CI describes a self-contained way to produce that here —
# see REPORT-REPO.md. `make check` is therefore `deps-check` alone until that
# lands.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make release-hygiene  no stray release literal, no dead spec path (cx-private#1166)
#   make check       the gate: deps-check, release-hygiene, the lanes (lint/corpus/build: see above)
#
# THE PINS. deps.cxd names every repository this one builds on, at a sha.
# `make deps` fetches them; `make deps-check` asserts they are where the
# document says. Both REFUSE — a stale pin, or a deps/ checkout that has
# drifted, fails the target. It never warns: #1591, "the union step in `cx`
# FAILS on a stale pin, never warns (the `cx-v` lesson)".

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

.PHONY: help
help:
	@echo 'cx-binding-go — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make check       all of the above (lint/corpus/build: owed, see REPORT-REPO.md)'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-binding-go: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-binding-go: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-binding-go: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# ── the gate ────────────────────────────────────────────────────────────────
#
# lint, corpus: deleted (no .cx/.cxd in this tree — module=none).
# build: deleted (owed — see REPORT-REPO.md: this binding's test suite needs a
# libcx built from the pinned cx-core-code/vcx source, and nothing self-contained
# in this filtered tree's own README/CI describes producing it here).

# ── release hygiene (cx-private#1166 A6, this repository's half) ────────────
#
# No stray release literal (a source comment that annotates the surface with
# the release it arrived in is wrong one release later — git log and the
# changelog carry the arrival) and no spec path that resolves nowhere: the
# shape of cx-core-code's gate, the same program.
.PHONY: release-hygiene
release-hygiene: cx-present
	@'$(CX_BIN)' --allow-read --allow-write tooling/check_release_hygiene.cx

.PHONY: check
check: deps-check release-hygiene lanes

# ── the ABI vectors lane (RULED: D75a, RS-31) ────────────────────────────────
#
# cx publishes conformance/abi.cxd (the ABI test vectors the retired
# test-binding-api-parity used to check) at deps/cx-core-code, pinned above.
# This lane drives every vector through cxlib itself, in Go, so a drift in
# the WRAPPER (not just libcx) fails here (measured green on box-2, go1.26.1;
# cx-binding-go#2). cxlib's own cgo search looks in a cx source tree's
# include/ and vcx/target, which this repository does not have, so the lane
# hands cgo the pinned cx-core-code's header (deps/cx-core-code/include/cx.h)
# and the libcx in LIBCX_LIB_DIR (cx-private's premerge-record passes its
# tree's vcx/target; default: the pinned checkout's vcx/target once built).
LIBCX_LIB_DIR ?= $(CURDIR)/deps/cx-core-code/vcx/target
.PHONY: lanes
lanes:
	@cd lanes && CGO_CFLAGS="-I$(CURDIR)/deps/cx-core-code/include $$CGO_CFLAGS" \
	  CGO_LDFLAGS="-L$(LIBCX_LIB_DIR) -Wl,-rpath,$(LIBCX_LIB_DIR) $$CGO_LDFLAGS" go run . $(CURDIR)/deps/cx-core-code/conformance/abi.cxd
