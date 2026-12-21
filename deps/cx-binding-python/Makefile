# cx-binding-python — the component gate.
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
	@echo 'cx-binding-python — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make check       all of the above (lint/corpus/build: owed, see REPORT-REPO.md)'
	@echo '  make wheel       the platform wheel (LIBCX_PATH=<libcx> WHEEL_VERSION= WHEEL_PLATFORM= WHEEL_OUT=)'
	@echo '  make wheel-check the wheel installs whole in a fresh venv (LIBCX_PATH=<libcx> PYTHON=<python >= 3.10>)'
	@echo '  make sdist       the source distribution, no libcx (WHEEL_VERSION= WHEEL_OUT=)'
	@echo '  make sdist-check the sdist is whole and byte-stable; with LIBCX_PATH= it installs in a fresh venv'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-binding-python: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-binding-python: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-binding-python: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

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
# This lane drives every vector through cxlib itself, in Python, so a drift
# in the WRAPPER (not just libcx) fails here. Needs a built libcx: point
# LIBCX_PATH at it (lang/python/cxlib/cx.py's own search order also tries
# $(DEPS)/cx-core-code/vcx/target/libcx.{dylib,so} once `build` lands --
# see REPORT-REPO.md).
.PHONY: lanes
lanes:
	@python3 lanes/abi_vectors_lane.py

# ── the platform wheel (cx-private#1947) ────────────────────────────────────
#
# tooling/wheel.cx builds cxlib-<version>-py3-none-<platform>.whl in cx: the
# package's .py files, the given libcx inside cxlib/ (cxlib/cx.py reads that
# copy first), and the dist-info. No setuptools, no network. cx-private's
# release publish step builds one per release platform from the release's own
# libcx. wheel-check installs a wheel into a fresh venv (--no-index) and reads
# cxlib.version() with no LIBCX_* set: the wheel alone must be enough. Both
# REFUSE without LIBCX_PATH; wheel-check refuses a Python older than 3.10.
PYTHON         ?= python3
WHEEL_VERSION  ?= 0.0.0.dev0
WHEEL_PLATFORM ?= $(if $(filter %.dylib,$(LIBCX_PATH)),macosx_11_0_arm64,manylinux_2_28_x86_64)
WHEEL_OUT      ?= dist

.PHONY: wheel
wheel: cx-present
	@test -n '$(LIBCX_PATH)' || { echo 'cx-binding-python: make wheel needs LIBCX_PATH=<a built libcx>' >&2; exit 2; }
	@'$(CX_BIN)' --allow-all tooling/wheel.cx --libcx='$(LIBCX_PATH)' --version='$(WHEEL_VERSION)' --platform='$(WHEEL_PLATFORM)' --out='$(WHEEL_OUT)'

.PHONY: wheel-check
wheel-check: cx-present
	@test -n '$(LIBCX_PATH)' || { echo 'cx-binding-python: make wheel-check needs LIBCX_PATH=<a built libcx>' >&2; exit 2; }
	@'$(CX_BIN)' --allow-all tooling/wheel_check.cx --libcx='$(LIBCX_PATH)' --python='$(PYTHON)'

# ── the source distribution (cx-private#2043) ───────────────────────────────
#
# tooling/sdist.cx builds cxlib-<version>.tar.gz in cx: PKG-INFO, pyproject.toml
# with its version set, cxlib/*.py and the README — no libcx (that ships in the
# platform wheels). Byte-stable, so the release publish step's re-run skips it.
# sdist-check builds it twice, reads it, and with LIBCX_PATH installs it into a
# fresh venv (pip fetches the setuptools backend from the index) and imports it.
.PHONY: sdist
sdist: cx-present
	@'$(CX_BIN)' --allow-all tooling/sdist.cx --version='$(WHEEL_VERSION)' --out='$(WHEEL_OUT)'

.PHONY: sdist-check
sdist-check: cx-present
	@'$(CX_BIN)' --allow-all tooling/sdist_check.cx $(if $(LIBCX_PATH),--libcx='$(LIBCX_PATH)' --python='$(PYTHON)')
