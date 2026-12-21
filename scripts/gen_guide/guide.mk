# scripts/gen_guide/guide.mk — Make integration for the
# CX Data and Code Language Guide.
#
# Spliced into the top-level Makefile via `-include`. Provides:
#   guide       Build docs/guide/ from
#                                    docs-src/canonical/.
#   guide-diff  Show what publishing would change.
#   guide-clean Wipe docs/guide/.
#
# Rendering pipeline: scripts/gen_guide/guide_build.cx is a single CX
# program (run via `cx <file>`, CLI default-eval) that reads
# docs-src/canonical/ and emits the whole docs/guide/ site —
# render = .cx, dogfooded end to end (read → [$cx:parse] → transform →
# [$xml:emit] → [$io:write-file]; no Python). It is no longer subprocess-free:
# since a893c5583 (#1368, the 1368-a rider) the renderer SPAWNS THE BINARY
# ITSELF — `cx stdlib list --synthesized` and `cx stdlib source <m>` — because
# a synthesized codec module has no file on disk and its source can only come
# from the synthesizer. So the grants are --allow-read / --allow-write /
# --allow-subprocess (#1412: the recipe kept the old pair for a day and every
# `make guide` died on cx-err:CXER0271).

GUIDE_SRC := docs-src/canonical
GUIDE_OUT := docs/guide
GUIDE_GEN := scripts/gen_guide

# The cx binary the guide render runs, rebuilt (dev, fast) ONLY when a vcx/*.v
# source is newer than it — real up-front, only-when-needed dependency tracking.
# A clean tree renders instantly: no per-run -prod recompile ("hang"), no V
# compile notices. Opt OUT of the rebuild check with
# `make guide GUIDE_SKIP_CX_BUILD=1` (reuse the binary as-is); to force a fresh
# optimized binary, run `make build-vcx` first.
GUIDE_CX_BIN  := $(CURDIR)/deps/cx-core-code/vcx/target/cx
GUIDE_CX_SRCS := $(shell find $(CURDIR)/deps/cx-core-code/vcx/cx $(CURDIR)/deps/cx-core-code/vcx/code $(CURDIR)/vcx/cmd -name '*.v' 2>/dev/null)

# The recipe has to build the FILE IT DECLARES. Since #1312 split the dev and
# prod artifacts, `build-vcx-dev` writes vcx/target/cx-dev and never
# vcx/target/cx — so in any checkout without a prior `make build-vcx` (a fresh
# clone, every wave worktree) this rule ran a four-minute build and then failed
# with `make: …/vcx/target/cx: No such file or directory`, Error 127. It is
# masked in the main checkout, where the gate has already built the prod
# binary.
#
# `build-vcx` is also the right dependency and not merely the working one:
# `verify-playground-examples` audits with vcx/target/cx, so regen must use
# THAT binary or the recorded answers (#1170 §C1) would be pinned by one binary
# and checked by another.
$(GUIDE_CX_BIN): $(GUIDE_CX_SRCS)
	@$(MAKE) --no-print-directory build-vcx

ifeq ($(GUIDE_SKIP_CX_BUILD),)
  GUIDE_CX_DEP := $(GUIDE_CX_BIN)
else
  GUIDE_CX_DEP :=
endif

.PHONY: guide \
        guide-wasm \
        guide-diff \
        guide-clean \
        guide-check \
        guide-snippets-check \
        check-retired-surface \
        playground-examples-regen

## guide        Build docs/guide/ from docs-src/canonical/. The "Standard
##                                   library" / "Reference" pages are projected
##                                   from co-located [module-doc]/[fn-doc] +
##                                   [directive-doc]/[syntax-doc]; gate them with
##                                   `make guide-check` + `make directive-docs-check`.
##
## The cx binary is rebuilt (dev) only when a vcx/*.v source changed — never a
## per-run -prod recompile. The playground wasm is NOT rebuilt (guide_build.cx
## copies the existing dist/wasm/ via copy-if); use `make guide-wasm` when the
## engine changed and the playground must reflect it. The render's own stdout
## (write-file results) is discarded; real errors still surface.
guide: $(GUIDE_CX_DEP)
	@# --allow-subprocess is load-bearing (#1412): `synth-libfiles` and
	@# `module-source-of` run `cx stdlib list --synthesized` / `cx stdlib
	@# source <m>` through [$$process:run], the only source a synthesized
	@# codec module has. Nothing else here spawns, so nothing else is granted.
	@$(GUIDE_CX_BIN) --allow-read --allow-write --allow-subprocess $(GUIDE_GEN)/guide_build.cx >/dev/null
	@# The wasm reuse above is deliberate (minutes vs seconds), but it is
	@# how a 0.13.0 engine reached a v0.17 playground and stayed there for
	@# five releases (#992). --warn reports and keeps going: the reuse
	@# stays, the silence does not.
	@OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/check_wasm_fresh.sh --warn || true
	@# cx-private#2053: the reused bundle names the head that built it; say so
	@# when that is not this tree's (make guide-wasm rebuilds and refuses).
	@$(MAKE) --no-print-directory guide-engine-version-check || echo "guide: WARNING — the playground engine's version is not this tree's 'cx version' (make guide-wasm rebuilds it)"
	@echo "guide: built $(GUIDE_OUT)/ via $(GUIDE_GEN)/guide_build.cx (render = .cx)"

## guide-snippets-check  Docs-example gate (#425): run every
##                                   [example lang=cx] snippet in
##                                   docs-src/canonical/sections/*.cxd against
##                                   the built binary (no capability grants;
##                                   [example … check=none] opts a
##                                   deliberately-illustrative fragment out).
##                                   Nonzero exit on any failing snippet or any
##                                   unparseable section file.
guide-snippets-check: $(GUIDE_CX_DEP)
	@CX_BIN="$(GUIDE_CX_BIN)" $(GUIDE_CX_BIN) \
	  --allow-read --allow-write --allow-subprocess --allow-env \
	  $(GUIDE_GEN)/snippet_check.cx
	@$(TOOL_CX) --allow-read $(GUIDE_GEN)/check_retired_surface.cx

## check-retired-surface  Companion scan to the snippet gate: rejects
##                                   retired forms that PARSE as something
##                                   else (`:table[`, spaced `:T` body
##                                   annotations, `:T[]` arrays) and so slip
##                                   through a parse-only gate. Waive a
##                                   deliberate retired-form panel with a
##                                   `retired-ok` marker on the line.
.PHONY: check-retired-surface
check-retired-surface:
	@$(TOOL_CX) --allow-read $(GUIDE_GEN)/check_retired_surface.cx

## playground-examples-regen  Regenerate + re-audit
##                                   scripts/gen_guide/playground/
##                                   playground.examples.js from its generator
##                                   (gen_examples.cx reading examples.cxd:
##                                   every entry CLI-audited against the
##                                   current binary, then the file is
##                                   rewritten). Also rewrites
##                                   examples.out.cxd — every audited answer,
##                                   the file `verify-playground-examples`
##                                   diffs so a semantics change cannot
##                                   silently retire an example's meaning
##                                   (#1170, RULED: 1170-a). Run after any
##                                   engine/syntax change the playground must
##                                   reflect.
playground-examples-regen: $(GUIDE_CX_DEP)
	@$(GUIDE_CX_BIN) --allow-read --allow-write --allow-subprocess --allow-env \
	  --allow-clock \
	  $(GUIDE_GEN)/playground/gen_examples.cx

## guide-wasm    Rebuild the playground wasm AND regenerate the playground
##                                   examples, then render the guide. Use when
##                                   the cx engine changed and the in-browser
##                                   playground must reflect it.
##
## COUPLING INVARIANT: the shipped wasm bundle (dist/wasm/*, staged to
## docs/guide/wasm/) and playground.examples.js (staged to
## docs/guide/playground/) must always be of the same syntax era — the
## examples run inside that wasm engine. So the wasm is never rebuilt
## without regenerating the examples in the same invocation; `guide` runs
## from the recipe (not the prerequisite list) so the render always stages
## AFTER both, even under `make -j`. Drift between the generator and the
## checked-in examples.js is gated by `make verify-playground-examples`
## (top-level Makefile, in TEST_TARGETS next to guide-check).
guide-wasm: build-playground-wasm-for-guide playground-examples-regen
	@$(MAKE) --no-print-directory guide

## guide-engine-version-check  The playground engine names the head that
##                                   built it (cx-private#2053): the bundle's
##                                   cxlib.version() must be this tree's
##                                   `cx version` headline, or refuse.
# The status line prints cxlib.version(); the C ABI's cx_version() is the semver
# identity alone (#984), so the build stamps the native cx's own headline into
# the wasm-only export cx_wasm_build_version (cx-core-code's build_libcx_wasm.sh
# reads CX_BUILD_VERSION) and cxlib.version() answers it. This step refuses a
# bundle whose answer is not `cx version`'s for the same tree: strictly after
# every build of the bundle, reported and kept going in `guide`, which reuses
# the bundle by design (as check_wasm_fresh.sh --warn does there).
GUIDE_TREE_VERSION = $(shell "$(GUIDE_CX_BIN)" version 2>/dev/null | head -1 | sed 's/^cx //')
.PHONY: guide-engine-version-check
guide-engine-version-check:
	@want="$(GUIDE_TREE_VERSION)"; \
	if [ -z "$$want" ]; then echo "[guide-engine-version] REFUSED: no 'cx version' headline from $(GUIDE_CX_BIN) (run: make build-vcx)" >&2; exit 2; fi; \
	WASM_DIR=$(CURDIR)/dist/wasm node $(CURDIR)/deps/cx-core-code/scripts/wasm/check_build_version.mjs "$$want"

## guide-check  Gate the co-located stdlib docs against drift
##                                   (presence parity, purity agreement,
##                                   examples backed by the conformance
##                                   corpus). CX-native; defined in the
##                                   top-level Makefile.

# Ensure the playground wasm is built with ASYNCIFY=1 + SINGLE_FILE=1:
#
#   - ASYNCIFY=1: lets bare wall-clock [?sleep DUR] yield through the
# JS event loop on the main browser thread. Without
#     this, file:// playgrounds can only run :mock examples.
#
#   - SINGLE_FILE=1: base64-embeds the .wasm payload inside libcx.js.
#     The docs/guide deployment is designed to work under both http://
#     and file:// — and Chrome/Edge refuse a `fetch()` of sibling
#     file:// resources from a `null`-origin page, so a separate
#     libcx.wasm sibling can't be loaded under file://. SINGLE_FILE
#     trades ~3-4MB extra .js size (libcx.js grows to ~5.6MB with
#     ASYNCIFY) for a self-contained playground that opens by double-
#     click. Browsers that hit the historical "unknown type form: 61"
#     base64-decode bug were workaround'd elsewhere; ASYNCIFY builds
#     appear unaffected.
#
# Idempotent — emcc skips re-link when sources are unchanged.
.PHONY: build-playground-wasm-for-guide
build-playground-wasm-for-guide: $(GUIDE_CX_DEP)
	@# Build BOTH playground wasm artifacts:
	@#   libcx-async.{js,wasm}    — single-threaded ASYNCIFY runtime.
	@#                              Loaded by playground when the host
	@#                              is NOT cross-origin-isolated (file://,
	@#                              GitHub Pages, generic HTTP without
	@#                              COOP/COEP). :par produces correct
	@#                              output but doesn't accelerate.
	@#   libcx-pthreads.{js,wasm} — ASYNCIFY + emscripten pthreads.
	@#                              Loaded by playground when
	@#                              `crossOriginIsolated === true`
	@#                              (the make guide-http mode, which
	@#                              ships COOP+COEP headers). :par runs
	@#                              on real OS threads via Web Workers
	@#                              with SharedArrayBuffer-backed
	@#                              linear memory.
	@# libcx-async ships as a single self-contained .js (SINGLE_FILE=1)
	@# so all three playground modes Just Work:
	@#   - file:// double-click: Chrome blocks fetch() of sibling file://
	@#     resources from a null-origin page, so a separate .wasm sibling
	@#     can't load. Inline base64 sidesteps the fetch entirely.
	@#     (The historical "base64-decode bug" comment in earlier
	@#     revisions was stale — verified working 2026-05-25.)
	@#   - GitHub Pages / generic HTTP: one file, no MIME-type pitfalls.
	@#   - HTTP fallback when COOP+COEP missing: same single file.
	@# libcx-pthreads keeps SINGLE_FILE=0 because emscripten's pthread
	@# runtime needs the separate .wasm to spawn Worker threads sharing
	@# the same wasm module instance via SharedArrayBuffer.
	@# ASYNCIFY_MODE=2 = JSPI (#930): the classic Asyncify rewriter cost
	@# ~7x host stack per CX eval level under emcc 5.0.7 and broke the
	@# diagram walkers at ~10 levels; JSPI restores full sync depth
	@# (guard trips catchably at ~40) and shrinks the single-file bundle
	@# 36MB → 13MB. MUST stay in lockstep with the top-level Makefile's
	@# build-playground recipe.
	@# libcx-sync: plain (ASYNCIFY=0) compatibility bundle for hosts
	@# without the JSPI API (Safari; flag-gated Firefox) — the JSPI
	@# bundles abort at instantiation there. cxlib.js selects it when
	@# WebAssembly.Suspending is absent. MUST stay in lockstep with the
	@# top-level Makefile's build-playground recipe.
	@SINGLE_FILE=1 ASYNCIFY=1 ASYNCIFY_MODE=2 PTHREADS=0 OUT_NAME=libcx-async    CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@SINGLE_FILE=0 ASYNCIFY=1 ASYNCIFY_MODE=2 PTHREADS=1 OUT_NAME=libcx-pthreads CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@SINGLE_FILE=1 ASYNCIFY=0                 PTHREADS=0 OUT_NAME=libcx-sync     CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@# cx-private#2053: the bundle just built must name this tree's head.
	@$(MAKE) --no-print-directory guide-engine-version-check

## guide-http   Build docs/guide/ + boot the dog-food CX HTTP static
##                                   server (scripts/gen_guide/guide_serve.cx)
##                                   with COOP+COEP+CORP headers so the
##                                   pthreads wasm runtime can load.
## Per this is the
##                                   playground mode (c) where :par
##                                   actually parallelises.
## Per `[?http-service]`
##                                   with `[block true]` + `[$serve-file]`
##                                   replaces the historical V/veb shim.
.PHONY: guide-http
guide-http: guide
	@echo "[guide-http] starting cx-guide-serve via cx"
	@deps/cx-core-code/vcx/target/cx scripts/gen_guide/guide_serve.cx

## guide-diff   Preview what re-running the
##                                   target would change in docs/guide/.
## Honors GUIDE_SKIP_CX_BUILD=1 (reuse the existing binary), same as `guide`.
##
## The grants MUST track the `guide` recipe's (#1412). This invocation sits
## mid-chain behind `; \`, so a CXER0271 here does not fail the target: it
## renders nothing, the `diff` then compares the copy against the untouched
## tree, and `guide-diff` reports NO CHANGES while exiting 0 — a false clean
## preview, which is worse than the loud red the `guide` recipe gave.
ifeq ($(GUIDE_SKIP_CX_BUILD),)
guide-diff: build-vcx
else
guide-diff:
endif
	@stage="$$(mktemp -d -t cxguide-diff.XXXXXX)"; \
	 cp -R $(GUIDE_OUT) "$$stage/before" 2>/dev/null || mkdir -p "$$stage/before"; \
	 $(CURDIR)/deps/cx-core-code/vcx/target/cx --allow-read --allow-write --allow-subprocess $(GUIDE_GEN)/guide_build.cx >/dev/null; \
	 diff -ruN "$$stage/before" $(GUIDE_OUT) || true; \
	 rm -rf "$$stage"

## guide-clean  Wipe docs/guide/.
guide-clean:
	@rm -rf $(GUIDE_OUT)
	@echo "guide-clean: removed $(GUIDE_OUT)/"
