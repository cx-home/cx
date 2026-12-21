# tooling/test_v.mk — read by `make test-v` (cx-platform-store#10) AFTER the
# front door's own Makefile, with the front door as the working directory:
# its V, its CX_GC / CX_ENGINES and its exported VFLAGS (-path every
# deps/<repo>/vcx, the native defines) are the ones the front door compiles
# this module with. STORE_DIR/vcx goes FIRST on the path, so the module the
# tests import is the checkout under test, not the front door's pinned copy.
VFLAGS := -path "$(STORE_DIR)/vcx|$(CX_V_SEARCH)" $(CX_NATIVE_DEFINES)
export VFLAGS

# The tests run testenv's cx, which is vcx/target/cx-dev when it exists, so
# the dev build comes first, as for the front door's own V steps
# (test-vcx-code: build-vcx-dev) — a stale cx-dev graded the old module.
#
# ONLY cx-dev (cx-platform-store#178). build-vcx-dev is core's build-dev =
# lib-dev + cli-dev, two whole-engine compiles one after the other, rebuilt on
# every test-v (cli-dev has no file prerequisites, and the module under test is
# this checkout's): on box-p 12-10, 528 s on a cold front door and 93 s warm
# (libcx-dev 41 s of it) before the first test started, serial ahead of every
# test. No test here loads libcx-dev.dylib; the 28 that exec a cx exec
# cx-dev (testenv.cx_bin). So test-v builds cli-dev alone, behind the same
# guards build-vcx-dev runs (check-gate-lock deps-present v-pin-fresh
# vcx-bootstrap) and with its arguments, as the columnar batch already calls
# core's make for arrow-shim.
.PHONY: cx-platform-store-cx-dev
cx-platform-store-cx-dev: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx cli-dev CX_DFLAGS='$(CX_DFLAGS)'

# THE MAIN BATCH, LONGEST FIRST (cx-platform-store#178): tooling/test_v_pool.sh
# runs the files `v test vcx/cxstore/ vcx/store/ vcx/tests/` ran, one `v test`
# each, STORE_TV_JOBS at a time (default: the caller's VJOBS, else the core
# count capped at 8 — see tooling/test_v_pool.sh), the files tooling/test_v_long.txt names
# first. `v test` sorted them by path, so the 400 s runners started last.
STORE_TV_JOBS ?= $(VJOBS)
#
# BESIDE THE POOL (DESIGN-178 slice 4, cx-platform-store#178): cx-dev and the
# columnar batch no longer run before the pool. On box-p 12-13 (r178a) they were
# 159 s of a 1,638 s test-v, serial ahead of the pool's first compile. Under the
# goal cx-platform-store-test-v the recipe starts ONE background chain — build
# cx-dev, record its status, then the columnar batch (with columnar-arrow and
# arrow-shim) — and starts the pool at once: the pool's build phase (V
# compiles, no cx-dev) runs beside the chain, and its run phase waits for
# cx-dev's status (STORE_TV_DEVRC; a red cx-dev runs no test and fails test-v,
# since the tests exec cx-dev). The recipe then waits for the chain. cx-dev is
# built once: the chain's columnar sub-make runs with -o cx-platform-store-cx-dev.
#
# BOTH BATCHES RUN, WHATEVER THE OTHER READS (cx-platform-store#163). The
# columnar batch RECORDS its exit status in STORE_TV_COLRC and returns 0; the
# main recipe names each status (cx-dev, main, columnar) and fails if any
# failed. A columnar red (a failing columnar-arrow too) still fails test-v.
# Invoked on its own (make cx-platform-store-test-v-columnar), STORE_TV_COLRC
# is empty and the columnar batch runs after its prerequisites and fails as
# before. Under `make -o cx-platform-store-test-v-columnar
# cx-platform-store-test-v` (a caller that runs the columnar tests as a step of
# its own) the columnar target leaves no .col.want marker, the chain builds
# cx-dev only, and the main recipe says the columnar batch was not run here.
STORE_TV_MK := $(lastword $(MAKEFILE_LIST))
STORE_TV_PID := $(shell echo $$PPID)
STORE_TV_TMP := $(or $(TMPDIR),/tmp)/cx-platform-store-test-v.$(STORE_TV_PID)
STORE_TV_BESIDE := $(filter cx-platform-store-test-v,$(MAKECMDGOALS))
STORE_TV_SELF = $(STORE_TV_SUBMAKE) -f '$(firstword $(MAKEFILE_LIST))' -f '$(STORE_TV_MK)'
.PHONY: cx-platform-store-test-v
cx-platform-store-test-v: cx-platform-store-test-v-columnar
	t='$(STORE_TV_TMP)'; want=; if [ -f "$$t.col.want" ]; then want=1; fi; rm -f "$$t.col.want" "$$t.dev.rc" "$$t.col.rc"; \
	( dev=0; $(STORE_TV_SELF) cx-platform-store-cx-dev || dev=$$?; echo $$dev > "$$t.dev.rc"; \
	  if [ -z "$$want" ]; then :; \
	  elif [ "$$dev" = 0 ]; then $(STORE_TV_SELF) -o cx-platform-store-cx-dev cx-platform-store-test-v-columnar STORE_TV_COLRC="$$t.col.rc" || echo $$? > "$$t.col.rc"; \
	  else echo "not run (cx-dev red)" > "$$t.col.rc"; fi ) & chain=$$!; \
	main=0; STORE_TV_DEVRC="$$t.dev.rc" STORE_TV_CHAIN=$$chain sh $(STORE_DIR)/tooling/test_v_pool.sh '$(STORE_TV_JOBS)' $(STORE_DIR) $(V) -cc cc $(CX_GC) $(CX_ENGINES) || main=$$?; \
	wait $$chain; dev=$$(cat "$$t.dev.rc" 2>/dev/null || echo 'no status'); \
	col='not run here (make -o)'; if [ -n "$$want" ]; then col=$$(cat "$$t.col.rc" 2>/dev/null || echo 'no status'); fi; rm -f "$$t.dev.rc" "$$t.col.rc"; \
	echo "cx-platform-store test-v: cx-dev exit $$dev; main batch exit $$main; columnar batch exit $$col"; \
	bad=''; [ "$$dev" = 0 ] || bad="cx-dev"; [ "$$main" = 0 ] || bad="$${bad:+$$bad and }main"; \
	case "$$col" in 0|'not run here (make -o)') ;; *) bad="$${bad:+$$bad and }columnar";; esac; \
	[ -z "$$bad" ] || { echo "cx-platform-store test-v: FAILED (failing: $$bad)" >&2; exit 1; }

# THE COLUMNAR TESTS WITH THEIR DEFINES. store_columnar_test.v,
# store_columnar_lineage_test.v, store_columnar_batch_bytes_test.v, store_columnar_commit_alloc_99_test.v, store_bulk_gc_99_test.v and store_put_docs_pool_99_test.v
# (cx-platform-store#29) grade the columnar backend (columnar spec §5,
# §7.1, §9) only under -d cxstore_columnar -d cx_arrow_files: the run above
# compiles them without the defines, where every test body is `$if
# cxstore_columnar ?` and asserts nothing. So test-v runs the three files again
# WITH the defines, against the front door's pinned Apache Arrow (its
# columnar-arrow target, the arrow-cpp `make columnar-cx` links) and the arrow
# shim built over it. An absent Arrow is a failure here, never a skip: a front
# door without columnar-arrow, a nix that cannot build it, or an arrow-cpp
# without parquet.pc fails test-v non-zero. The parquet.pc check, the
# arrow-shim build and the tests are one && chain inside the columnar recipe,
# so a failure of any of them is the batch's recorded status and the main
# batch still runs; under cx-platform-store-test-v a failing columnar-arrow
# is the batch's status too (the chain runs it), and a red cx-dev runs no test. The arrow-shim sub-make is named through STORE_TV_SUBMAKE, not $(MAKE): the
# columnar recipe is one shell command (its status is kept, #163), and a
# recipe line that names $(MAKE) directly runs even under `make -n`, which
# would run the columnar tests on a dry run.
STORE_TV_SUBMAKE = $(MAKE)
.PHONY: cx-platform-store-test-v-columnar
ifneq ($(STORE_TV_BESIDE),)
# under the goal cx-platform-store-test-v: only mark it wanted (no -o); the
# main recipe's chain runs it, with its prerequisites, beside the pool
cx-platform-store-test-v-columnar:
	@: > '$(STORE_TV_TMP).col.want'
else
cx-platform-store-test-v-columnar: cx-platform-store-cx-dev columnar-arrow
	rc=0; ( \
	  { test -f '$(COLUMNAR_ARROW)/lib/pkgconfig/parquet.pc' || { echo 'cx-platform-store: the columnar tests need the front door'"'"'s pinned arrow-cpp ($(COLUMNAR_ARROW)/lib/pkgconfig/parquet.pc is not there) — never a skip' >&2; exit 2; }; } && \
	  $(STORE_TV_SUBMAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx arrow-shim ARROW_CXXFLAGS='-I$(COLUMNAR_ARROW)/include' && \
	  PKG_CONFIG_PATH='$(COLUMNAR_ARROW)/lib/pkgconfig' $(V) -cc cc -enable-globals $(CX_GC) -d cxstore_columnar -d cx_arrow_files test $(STORE_DIR)/vcx/store/store_columnar_test.v $(STORE_DIR)/vcx/store/store_columnar_lineage_test.v $(STORE_DIR)/vcx/store/store_columnar_batch_bytes_test.v $(STORE_DIR)/vcx/store/store_columnar_commit_alloc_99_test.v $(STORE_DIR)/vcx/store/store_bulk_gc_99_test.v $(STORE_DIR)/vcx/store/store_put_docs_pool_99_test.v \
	) || rc=$$?; \
	if [ -n '$(STORE_TV_COLRC)' ]; then echo $$rc > '$(STORE_TV_COLRC)'; echo "cx-platform-store test-v: columnar batch exit $$rc (recorded; read beside the main batch)"; exit 0; fi; \
	exit $$rc
endif
