# cx-binding-v — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12) and
# adapted for a binding repository (RULED: RS-3, RS-7): this repo is neither a
# CX package nor a V product of its own — it is the reference binding,
# ships=v-module — so `lint` and `corpus` are deleted — the root holds no
# .cx/.cxd files (module=none) and a target with no input is a skip dressed as
# a pass. `build` is deleted too: both this binding's implementations (native,
# importing the pinned vcx/cx + vcx/code (cx-core-data, cx-core-code); CFFI, against a built
# libcx) need that pinned source built, and nothing in this filtered tree's own
# README/CI describes a self-contained way to produce that here — see
# REPORT-REPO.md. `make check` is therefore `deps-check` alone until that
# lands.
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make release-hygiene  no stray release literal, no dead spec path
#   make examples    build and run lang/v/examples/*.v through native
#   make check       the gate: deps-check, release-hygiene, lanes, examples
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
	@echo 'cx-binding-v — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make release-hygiene  no stray release literal, no dead spec path'
	@echo '  make lanes       the ABI vectors through lang/v/native (V=<v>, RE2_LIB_DIR=/RE2_STATIC=)'
	@echo '  make examples    build and run lang/v/examples/demo.v and transform.v through native'
	@echo '  make check       deps-check, release-hygiene, lanes, examples'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-binding-v: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-binding-v: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-binding-v: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# ── the gate ────────────────────────────────────────────────────────────────
#
# lint, corpus: deleted (no .cx/.cxd at this repo's root — module=none).
# build: deleted (owed — see REPORT-REPO.md: both binding implementations need
# the pinned cx-core-code/vcx source built, and nothing self-contained in this
# filtered tree's own README/CI describes producing it here).

# ── release hygiene (cx-private#1166, cx-binding-v#1) ───────────────────────
# A release label in prose is wrong one release later, and a spec path that
# resolves nowhere sends a reader to nothing: scripts/check_release_hygiene.cx
# (cx-core-code's, the same gate every component runs) refuses both over every
# live file, a spec path resolved here or in a pin's deps/<repo>/ checkout.
# Survivors carry version-literal-ok / spec-path-ok.
.PHONY: release-hygiene
release-hygiene: cx-present
	@'$(CX_BIN)' --allow-read --allow-write scripts/check_release_hygiene.cx

# The three whole-engine compiles (the lanes' driver and the two examples)
# are independent: `check` runs them side by side (CHECK_JOBS, default 3;
# cx-binding-v#5 -- one after another they were most of this repository's
# row inside a cx-private merge). Nothing is dropped: each still builds, runs
# and is checked as before, and the sub-make fails when any of them does.
CHECK_JOBS ?= 3

.PHONY: check
check: deps-check release-hygiene
	@$(MAKE) --no-print-directory -j$(CHECK_JOBS) lanes examples

# ── the ABI vectors lane (RULED: D75a, RS-31) ────────────────────────────────
#
# cx publishes conformance/abi.cxd (the ABI test vectors the retired
# test-binding-api-parity used to check) at deps/cx-core-code, pinned above.
# This lane drives every vector through THIS repository's `native` package
# (lang/v/native), so a drift in the WRAPPER (not just the engine it wraps)
# fails here -- not through the engine's `cx` module directly. It SKIPS, by
# name, every vector whose libcx entry point `native` does not (yet) wrap
# (csv, data-bin, the table reader -- none are in lang/v/native at the time
# this lane was written; those vectors are still graded directly by
# `cx corpus` and tests/abi/c_abi_test.c). A skip does not fail the lane.
#
# `native` imports `code`, which imports `xap` for its init() side effects
# (RS-24) -- the native binding is a full-engine surface, so this needs the
# WHOLE pinned platform graph on the V path, exactly like building `cx`
# itself (`build` is owed for the same reason -- see REPORT-REPO.md).
# CX_V_SEARCH mirrors the front door's own Makefile-derived one, rooted at the
# pin: lang/v FIRST (so `native` resolves there, not by relative auto-search
# from inside a pinned checkout -- RS-8's own driver-build note on double-
# registered module trees / V's 65535-type table).
# The root is .vpath (a symlink to lang/v/native), not lang/v: V takes a -path
# root whose basename is `v` as module `v`, so `import v.embed_file` (code's
# stdlib bundle) looked in lang/v/embed_file and failed (cx-binding-v#2).
CX_V_SEARCH := .vpath|deps/cx-core-code/vcx|deps/cx-core-data/vcx|deps/cx-platform-db/vcx|deps/cx-platform-net/vcx|deps/cx-platform-mail/vcx|deps/cx-platform-store/vcx|deps/cx-platform-identity/vcx|deps/cx-platform-fabric/vcx|deps/cx-platform-xsp/vcx|deps/cx-platform-xap/vcx|@vmodules|@vlib
V ?= v
# The engine links RE2 (cx-core-data regex_re2.v): its two archives are build
# products of a cx tree, not of a pinned checkout. Default: the cx tree CX_BIN
# was built in (<tree>/deps/cx-core-code/vcx/target/cx); say RE2_LIB_DIR= and
# RE2_STATIC= for any other layout.
RE2_LIB_DIR ?= $(patsubst %/,%,$(dir $(realpath $(CX_BIN))))
RE2_STATIC  ?= $(abspath $(RE2_LIB_DIR)/../../../../third_party/re2/obj/libre2.a)

.PHONY: native-path
native-path:
	@mkdir -p .vpath .build && ln -sfn ../lang/v/native .vpath/native

.PHONY: re2-present
re2-present:
	@test -f '$(RE2_STATIC)' || { echo 'cx-binding-v: no libre2.a at RE2_STATIC=$(RE2_STATIC) — give RE2_LIB_DIR= and RE2_STATIC= (a cx build tree'"'"'s deps/cx-core-code/vcx/target and third_party/re2/obj/libre2.a)' >&2; exit 2; }

.PHONY: lanes
lanes: native-path re2-present
	@$(V) -w -cc cc -gc e -d cx_db_sqlite -d cx_db_redis -d cx_re2_lib_dir=$(RE2_LIB_DIR) -d cx_re2_static=$(RE2_STATIC) -path "$(CX_V_SEARCH)" run lanes/abi_vectors_lane.v

# ── the examples (cx-binding-v#4) ────────────────────────────────────────────
#
# lang/v/examples/demo.v and transform.v import `native` (and the engine's own
# `cx` for its node types), on the lanes' search path and defines. Each is
# built into .build/ and RUN: it must exit 0 and print its last line, so an
# example can no longer rot unbuilt. They imported the archived `cffi`
# wrapper and had not built since it was archived. transform.v reads the
# sample documents in lang/v/examples/data/.
EXAMPLES := demo transform
EXAMPLE_LAST_demo      := Active services after modify of every service: 3
EXAMPLE_LAST_transform := active services after modify of every service: 3

example-%: native-path re2-present
	@$(V) -w -cc cc -gc e -d cx_db_sqlite -d cx_db_redis -d cx_re2_lib_dir=$(RE2_LIB_DIR) -d cx_re2_static=$(RE2_STATIC) -path "$(CX_V_SEARCH)" -o .build/$* lang/v/examples/$*.v > .build/$*.build.log 2>&1 \
	  || { echo "examples: $*.v does not build:" >&2; grep -E 'error:' .build/$*.build.log | head -5 >&2; exit 1; }
	@./.build/$* > .build/$*.out 2>&1 || { echo "examples: $* exited non-zero:" >&2; tail -5 .build/$*.out >&2; exit 1; }

.PHONY: examples
examples: $(EXAMPLES:%=example-%)
	@test "$$(tail -1 .build/demo.out)" = '$(EXAMPLE_LAST_demo)' || { echo "examples: demo's last line is not '$(EXAMPLE_LAST_demo)'" >&2; tail -3 .build/demo.out >&2; exit 1; }
	@test "$$(tail -1 .build/transform.out)" = '$(EXAMPLE_LAST_transform)' || { echo "examples: transform's last line is not '$(EXAMPLE_LAST_transform)'" >&2; tail -3 .build/transform.out >&2; exit 1; }
	@echo "examples OK — $(words $(EXAMPLES)) built and run through native (demo $$(wc -l < .build/demo.out | tr -d ' ') lines, transform $$(wc -l < .build/transform.out | tr -d ' ') lines)"
