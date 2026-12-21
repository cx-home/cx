# ── v0.8.0 CX Data Language Guide ─────────────────────────────── BEGIN gen_guide
# Makes `make guide` first-class. Renders
# docs-src/canonical/manifest.cxd + sections/*.cxd into docs/guide/.
# When the v0.8.0 cx binary is not yet runnable, the target stages
# chrome + assets and falls back to source-as-body pages — see
# scripts/gen_guide/README.md for the full pipeline.
-include scripts/gen_guide/guide.mk
# ── v0.8.0 CX Data Language Guide ───────────────────────────────── END gen_guide

# ── LLM onboarding layer (#938) ──────────────────────────────────── BEGIN gen_docs
# Makes `make docs` / `make docs-check` first-class. Renders docs-src/llm/
# templates into docs/llm/ (primer.md, reference-*.md, llms.txt,
# llms-full.txt), pulling every example from a conformance fixture and
# re-recording its output from the live binary. `make docs-check` is the drift
# gate (in TEST_TARGETS + tools/release-verify.sh).
-include scripts/gen_docs/docs.mk
# ── LLM onboarding layer (#938) ────────────────────────────────────── END gen_docs

# ── cxhome.org, the one site (RULED: RS-28, D57a, D58a, RS-30, D86b) ─── BEGIN gen_site
# `make site` assembles site/ from the guide, the landing page and the LLM layer;
# `make site-check` lists it against docs-src/site/manifest.cxd (in TEST_TARGETS);
# `make site-index` renders the landing page, docs/index.html, which `make docs`
# and `make docs-check` also run. .github/workflows/site.yml deploys site/.
-include scripts/gen_site/site.mk
# ── cxhome.org, the one site ─────────────────────────────────────────── END gen_site

# Prefer the patched V toolchain (third_party/v/v) for EVERY recipe that
# invokes `v`. It carries the macOS hardened-runtime libgc / -prod fixes and
# the picoev shared-listener patch (`new_with_listen_fd`) the http
# multi-reactor code needs to compile. Without this, recipes that invoke a
# bare `v` (e.g. `make test-vcx-suite`) pick whatever is first on PATH — under
# devbox that is the unpatched /usr/local/bin/v, which fails to compile the
# `code` module on the http branch. Prepending the submodule dir makes bare
# `v` resolve to the patched binary; if the submodule isn't built yet the dir
# simply contains no `v` and PATH falls through to the system V (the
# documented degraded fallback). Mirrors vcx/Makefile's `V := …/third_party/v/v`.
export PATH := $(CURDIR)/third_party/v:$(PATH)

# #1227 — the nixpkgs clang wrapper's `fortify` hardening PREPENDS -O2 to any
# compile that carries no -O of its own. V's dev builds carry none, so under
# devbox every non-prod build here (the `v test` steps, the *-dev libraries,
# the harness runners) was a full -O2 optimisation of a multi-MB generated TU:
# 22.3 s vs 3.6 s on the SAME generated file with fortify off — the undiagnosed
# cause of dead-end D3 in ledger/dead_ends_700_test_duration.md. -prod builds
# pass -O3/-Os explicitly and an explicit -O wins, so they are unaffected; the
# linux step (plain gcc) was already -O0. Same compiler, same nix store, same
# lockfile — one flag. Guarded on the variable being DEFINED so a non-nix shell
# is untouched (to the wrapper an EMPTY value means "all hardening off").
# HARDEN-1 (owner 2026-10-13, cx-private#1928): the WHOLE set is off, not only
# fortify. The wrapper also added -fzero-call-used-regs=used-gpr,
# -fstrict-flex-arrays=1 and stack-clash protection to every compile, so the
# loop's binary on box-2 was a different (slower) binary than the ep-2 pin and
# the Linux release, and the 10 % bars judged two binaries against one bar.
# The soundness instruments are the oracle gate and the sanitizer builds.
ifneq ($(origin NIX_HARDENING_ENABLE),undefined)
export NIX_HARDENING_ENABLE :=
endif

# V's test harness prints a heartbeat (">>>>> running 1/1 … started … ago")
# every VTEST_REPORT_RUNNING_PERIOD_MS (300000 by default) into a step's log.
# The loop's liveness watch (#1787, flows/load.cxd [liveness stall-minutes=30])
# reads a growing log as work, so a test hung at 0 % CPU was never quiet: the
# ea3f6ea6c tick sat 1 h 29 min in test-vcx-suite until a person killed it,
# and only the 4-hour budget would have. Off under make (WATCH-1): a hung test
# is quiet, the watch kills it by group and its tree names the test binary.
# A person who wants the report sets the variable; `make print-vtest-beat`
# answers what a recipe sees (flows/sim/premerge/probe-stall-beat.cx).
export VTEST_REPORT_RUNNING_PERIOD_MS ?= 0

# Explicit handle on the patched V toolchain. The PATH export above is meant to
# make a bare `v` resolve to third_party/v/v, but `v test` recipes have been
# observed re-resolving to the system V (e.g. /usr/local/bin/v) — under which
# the http branch's `code` module fails to compile (it calls the patched
# builtin's cx_region_* / picoev helpers). Recipes that MUST use the patched
# toolchain reference $(V) directly. Mirrors vcx/Makefile's V definition; falls
# back to a bare `v` when the submodule binary isn't built yet.
V := $(if $(wildcard $(CURDIR)/third_party/v/v),$(CURDIR)/third_party/v/v,v)

# #1344 — CLOSE THE JOBSERVER BEFORE RUNNING A TEST BINARY.
#
# Under `-j`, make hands its jobserver pipe to every recipe as fds 3/4 (plus
# dups 5/6), and ANYTHING a recipe spawns inherits them. The process tests
# background `sh -c 'sleep 3600'` as their hung-child fixture and the http
# steps background `cx-dev` servers; when one outlives its step it keeps the
# jobserver open, and the next parallel make in the gate blocks at make's exit
# -- alive, 0% CPU, no children, no output, no timeout. It reads as a slow
# suite. Measured 2026-09-06: a full gate sat wedged AFTER `vcx/tests` had
# reported 62/62 green; profile_gate.v records a 3.5-hour instance.
#
# Verified with a toy Makefile: a backgrounded child inheriting the fds wedges
# `make -j4` even with its stdout on /dev/null and every target already built;
# the SAME leak with fds 3-6 closed completes rc=0. Closing them is a complete
# fix, not a mitigation -- the child may still leak, it just cannot hold make
# hostage.
#
# ONLY for recipes that run a test BINARY. A recipe that invokes a sub-make
# must KEEP fds 3/4, or that make drops to -j1 with "jobserver unavailable"
# and the parallel build silently serializes.
# JS_CLOSE — close GNU make's jobserver descriptors before running a TEST
# BINARY, so a child the test leaks cannot hold them.
#
# #1344 established the mechanism: fd INHERITANCE ALONE is sufficient to wedge
# a later parallel make at 0% CPU with no children and no timeout — no lost
# token, no killed job and no stray signal are needed. #1057 is the same wedge
# on the FAILURE path, and it reproduces in 40 seconds with a four-line toy: a
# `-j4` make with one failing step plus one leaked fd-inheriting child hangs on
# "Waiting for unfinished jobs...." until a timeout kills it, while the
# identical toy with these fds closed exits 2 promptly with the real red.
# Measured 2026-09-07, both directions.
#
# NEVER put this on a recipe that invokes a SUB-MAKE: that make would drop to
# -j1 with "jobserver unavailable" and the parallel build would silently
# serialize.
#
# Applied to every step that runs a test binary, not only the three that had a
# known leak, because the wedge's victim is the NEXT make rather than the step
# that leaked — so "this step has no server fixture today" is not a property
# worth betting a 90-minute gate on.
# #1542: the `2>/dev/null` is SCOPED to the closes with a brace group. Written
# as `exec 3<&- … 2>/dev/null`, a bare `exec` with only redirections applies
# them to the SHELL, permanently — so every recipe carrying JS_CLOSE ran with
# its stderr pointed at /dev/null for the rest of the line, and every
# diagnostic after it was lost. Measured:
#
#   sh -c 'exec 3<&- 4<&- 5<&- 6<&- 2>/dev/null || true; echo x >&2'   → nothing
#   sh -c '{ exec 3<&- 4<&- 5<&- 6<&- ; } 2>/dev/null || true; echo x >&2' → x
#
# The group's redirect lasts only for the group, while `exec`'s fd closes are
# the shell's and outlive it — so the "bad file descriptor" noise the redirect
# exists to swallow is still swallowed, and the recipe keeps its stderr. Under
# `SHELL='sh -x'` the difference is the whole trace of every test step: the
# nested-make hunt of #1520 could see nothing past this line.
JS_CLOSE := { exec 3<&- 4<&- 5<&- 6<&- ; } 2>/dev/null || true;

# cx-core-data's pinned checkout (RULED: RS-7, RS-12): its V modules are
# compiled from here through -path (CX_V_SEARCH, beside DEPS_CX) and its
# data-language corpus, fixtures/ and the vcx/cx and vcx/fixtures in-module
# tests are graded from here. None of it is tracked in this tree; deps.cxd
# names the sha and deps-present refuses a tree without it.
CXD := deps/cx-core-data
CONFORMANCE_CORE := $(CXD)/conformance/core.cxd
CONFORMANCE_EXT := $(CXD)/conformance/extended.cxd
CONFORMANCE_XML := $(CXD)/conformance/xml.cxd
CONFORMANCE_MD := $(CXD)/conformance/md.cxd

LIB_NAME := libcx
VCX_DYLIB := deps/cx-core-code/vcx/target/$(LIB_NAME).dylib
VCX_SO := deps/cx-core-code/vcx/target/$(LIB_NAME).so
DIST_DIR := dist
PREFIX ?= /usr/local

UNAME_S := $(shell uname -s)

# ── Python / Go toolchain paths ──────────────────────────────────────────────
# Python: prefer a modern interpreter when the default python3 is too old
# (Xcode ships 3.9; the binding + emscripten need >= 3.10).
PYTHON ?= $(shell if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then echo python3; elif [ -x /opt/homebrew/bin/python3 ]; then echo /opt/homebrew/bin/python3; else echo python3; fi)

.PHONY: all build build-wasm build-playground build-vcx build-vcx-pgo build-vcx-dev build-lib build-lib-arrow \
 build-vscode \
 publish-org \
 release-all \
 dist install uninstall install-cli uninstall-cli verify-cli promote-cli \
 test test-no-parallel test-vcx \
 test-vcx-stream \
 test-xpath-parity test-xpath-parity-cx \
 abi-c-test \
 conform conform-vcx conform-md bench bench-streaming bench-cxparse \
 bench-code-pattern-compile bench-code-streaming bench-code-http bench-code-gates \
 bench-lazy-ceiling \
 bench-streamed-alloc \
 clean

all: build

# ── Build ──────────────────────────────────────────────────────────────────────

# The four active bindings (V, Python, Go, Rust) left cx-private whole
# (RULED: RS-12, RS-8; #1591 item K3): cx-home/cx-binding-{python,go,rust,v}.
# cx does not consume them (no deps.cxd row), so their build/test targets
# retire from this Makefile with them; only libcx/the V build stay.
build: build-vcx


# ── Gate lock (#1339 follow-up, owner-authorized 2026-09-06) ─────────────────
#
# "No builds anywhere while a gate runs" was a standing rule and it was broken
# on 2026-09-06 by a session that had NO WAY TO KNOW a gate was running: two
# `make build-vcx` runs in sibling worktrees landed inside a full `make test`,
# which then deadlocked. Etiquette cannot carry a machine-wide invariant across
# independent sessions, so this makes it mechanical.
#
# MACHINE-wide, not repo-wide, deliberately: every worktree shares one V
# toolchain and one CPU budget, so a build in ANY of them perturbs a gate in
# ANY other. /tmp is the only location all of them agree on.
#
# The lock records the owning PID. `make test` exports CX_GATE_OWNER, which
# recursive sub-makes INHERIT — that is what lets the gate's own hundreds of
# `build-vcx` calls through while blocking every build from outside it. No
# ancestry walk needed.
#
# Fails OPEN on anything it cannot establish (unreadable lock, dead owner):
# a lock bug that blocks every build in every worktree would be worse than the
# problem it solves. Override with CX_GATE_LOCK_OVERRIDE=1.
CX_GATE_LOCK := /tmp/cx-gate.lock

# ── QUEUE, don't refuse (#1346) ──────────────────────────────────────────────
# A blocked caller WAITS for the lock instead of failing. Refusing is right for
# a person at a keyboard and wrong for an unattended session, which then needs
# somebody to notice and retry — and retrying is exactly the poll-and-hand-nurse
# loop the lock exists to remove. Observed twice on 2026-09-06: a session queued
# behind a sibling gate by hand, and the moment that gate exited a THIRD one
# started, because nothing was holding a place in line. A gate is ~90 minutes
# and the caller behind it wants a quiet box anyway, so waiting is not a
# failure here.
#
#   CX_GATE_LOCK_WAIT unset  wait as long as it takes (the default: queue)
#   CX_GATE_LOCK_WAIT=0      the pre-#1346 fail-fast, for a person at a keyboard
#   CX_GATE_LOCK_WAIT=N      wait at most N seconds, then refuse as before
#
# The budget is spent in SHORT steps with the last one clamped to what is left,
# not checked once per poll interval: the implementation this replaces waited
# 10 s for `CX_GATE_LOCK_WAIT=6` because the check sat next to a `sleep 10`.
# Nothing about the lock FILE changes — same path, same two lines (pid, cwd),
# same stale-pid reclaim, same CX_GATE_LOCK_OVERRIDE — so gate-lock-status and
# every existing reader still read it.
CX_GATE_LOCK_WAIT ?=
CX_GATE_LOCK_POLL := 2
CX_GATE_LOCK_ANNOUNCE := 300

# GATE_LOCK_WAIT_LOOP — block until $(CX_GATE_LOCK) is free (or reclaimable),
# then fall through; refuse with exit 1 when the budget runs out. Shared by
# check-gate-lock and by the acquisition in `test` / `test-docs`, which is why
# it is a define and not three copies: the three copies it replaces had already
# drifted (only one of them cleared a stale lock).
#
# $(1) is the caller's name, used in every message so a queued session says who
# it is and who it is waiting for.
#
# An EMPTY owner line means an acquirer is between create and write. The
# pre-#1346 code failed open there, which would let a waiter start inside a run
# that was a millisecond from holding the lock; here it is a short GRACE — the
# gap is one `printf` wide — and only a lock that stays unreadable past the
# grace still fails open, which is the property that keeps a lock bug from
# blocking every build on the box.
define GATE_LOCK_WAIT_LOOP
	gl_waited=0; gl_said=0; gl_blank=0; gl_budget='$(CX_GATE_LOCK_WAIT)'; \
	while :; do \
	  if [ ! -f "$(CX_GATE_LOCK)" ]; then break; fi; \
	  gl_owner=$$(sed -n 1p "$(CX_GATE_LOCK)" 2>/dev/null); \
	  gl_where=$$(sed -n 2p "$(CX_GATE_LOCK)" 2>/dev/null); \
	  if [ -z "$$gl_owner" ]; then \
	    gl_blank=$$((gl_blank + 1)); \
	    if [ $$gl_blank -gt 2 ]; then \
	      echo "$(1): lock file unreadable after $$gl_blank looks — proceeding (fails open)"; \
	      break; \
	    fi; \
	    sleep 1; continue; \
	  fi; \
	  gl_blank=0; \
	  if [ "$$gl_owner" = "$(CX_GATE_OWNER)" ]; then break; fi; \
	  if ! kill -0 "$$gl_owner" 2>/dev/null; then \
	    rm -f "$(CX_GATE_LOCK)" 2>/dev/null || true; \
	    echo "$(1): cleared a stale lock (pid $$gl_owner gone)"; \
	    break; \
	  fi; \
	  if [ "$$gl_budget" = "0" ] || { [ -n "$$gl_budget" ] && [ $$gl_waited -ge $$gl_budget ]; }; then \
	    echo "$(1): a post-merge run is active (pid $$gl_owner, $$gl_where)."; \
	    echo "  A step started now perturbs it — the http/pty steps fail under"; \
	    echo "  concurrent load and a -j storm can deadlock. Wait for it, or run"; \
	    echo "  your step under the pre-merge runner:"; \
	    echo "    CX_BUILD_SLOT=\$$HOME/git-repos/cx/.build-slot-impl cx --allow-all scripts/build_slot.cx make <target>"; \
	    echo "  If you are certain the run is dead:  make gate-lock-status"; \
	    echo "  To QUEUE instead of refusing, leave CX_GATE_LOCK_WAIT unset."; \
	    exit 1; \
	  fi; \
	  if [ $$gl_said -eq 0 ]; then \
	    echo "$(1): queued behind the post-merge run (pid $$gl_owner, $$gl_where) — waiting$$(if [ -n "$$gl_budget" ]; then printf ' up to %ss' "$$gl_budget"; fi)."; \
	    gl_said=1; \
	  fi; \
	  gl_step=$(CX_GATE_LOCK_POLL); \
	  if [ -n "$$gl_budget" ]; then \
	    gl_left=$$((gl_budget - gl_waited)); \
	    if [ $$gl_left -lt $$gl_step ]; then gl_step=$$gl_left; fi; \
	  fi; \
	  sleep $$gl_step; \
	  gl_waited=$$((gl_waited + gl_step)); \
	  if [ $$((gl_waited % $(CX_GATE_LOCK_ANNOUNCE))) -lt $$gl_step ]; then \
	    echo "$(1): still queued behind pid $$gl_owner after $$gl_waited s."; \
	  fi; \
	done
endef

# GATE_LOCK_TAKE — queue for the lock, then claim it ATOMICALLY. `set -C`
# (noclobber) makes the create O_EXCL, so two sessions that leave the wait loop
# in the same instant cannot both believe they hold it; the loser goes back to
# waiting. The pre-#1346 acquisition was a plain `>` redirection after a
# separate existence test, which is a check-then-act race — rare, and its
# consequence is two concurrent gates, the exact thing the lock is for.
# $(1) is the caller's name.
define GATE_LOCK_TAKE
	while :; do \
	  $(call GATE_LOCK_WAIT_LOOP,$(1)); \
	  if ( set -C; printf '%s\n%s\n' "$(CX_GATE_OWNER)" "$(CURDIR)" > "$(CX_GATE_LOCK)" ) 2>/dev/null; then break; fi; \
	  gl_o=$$(sed -n 1p "$(CX_GATE_LOCK)" 2>/dev/null); \
	  if [ "$$gl_o" = "$(CX_GATE_OWNER)" ]; then break; fi; \
	  if [ -z "$$gl_o" ] || ! kill -0 "$$gl_o" 2>/dev/null; then \
	    rm -f "$(CX_GATE_LOCK)" 2>/dev/null || true; \
	  fi; \
	done
endef

# GATE_LOCK_TRAP — release the lock ON SIGNAL, not only on the last recipe line
# (#1346 part 2). A gate stopped with Ctrl-C left the lock sitting until the
# next caller happened to look and reclaim it in passing (twice on 2026-09-06);
# the reclaim is a safety net, not a release. Prefixed to every long-running
# line of `test` / `test-docs`, because each recipe line is its own shell and a
# single header trap would not reach the lines below it.
#
# INT TERM HUP only — deliberately NOT EXIT. An intermediate line finishing
# NORMALLY must leave the lock in place for the lines after it; trapping EXIT
# here would hand the box away in the middle of the gate, which is the opposite
# of what this lock is for.
GATE_LOCK_TRAP := trap 'rm -f "$(CX_GATE_LOCK)"' INT TERM HUP;

# the harness heartbeat period a recipe sees (WATCH-1; 0 = off).
.PHONY: print-vtest-beat
print-vtest-beat:
	@printf '%s\n' "$${VTEST_REPORT_RUNNING_PERIOD_MS-unset}"

.PHONY: gate-lock-status
gate-lock-status:
	@if [ -f "$(CX_GATE_LOCK)" ]; then \
	  owner=$$(sed -n 1p "$(CX_GATE_LOCK)" 2>/dev/null); \
	  where=$$(sed -n 2p "$(CX_GATE_LOCK)" 2>/dev/null); \
	  if kill -0 "$$owner" 2>/dev/null; then \
	    echo "gate-lock: HELD by pid $$owner in $$where"; \
	  else \
	    echo "gate-lock: stale (pid $$owner gone) — next build clears it"; \
	  fi; \
	else \
	  echo "gate-lock: free"; \
	fi

# check-gate-lock refuses a step that would start inside somebody else's
# post-merge run.
#
# EXEMPT: a step running under the PRE-MERGE RUNNER (RULED: INT-1, 2026-09-12).
# The delivery grammar's §6 protects the MAIN CHECKOUT from a merge while a run
# is active; it does not ask a worktree to stop building. The two runners are
# separate by design — the post-merge run holds ~/git-repos/cx/.build-slot, a
# pre-merge run holds ~/git-repos/cx/.build-slot-impl — so a pre-merge step has
# already serialized against everything the lock was written to protect. Before
# INT-1 the lock refused every `make` in every worktree with an EXIT=2 that
# never named the caller's branch; four pre-merge runs were lost to it on
# 2026-09-12. The test is on the runner directory the caller is holding, which
# scripts/build_slot.cx exports as CX_BUILD_SLOT: anything but `.build-slot`
# itself is a pre-merge runner and passes.
#
# Since #1346 a step that is NOT exempt QUEUES rather than exiting 1 — see
# GATE_LOCK_WAIT_LOOP above for the budget and its spellings. The two early
# exits (override, pre-merge runner) are unchanged and still cost nothing.
.PHONY: check-gate-lock
check-gate-lock:
	@if [ -n "$(CX_GATE_LOCK_OVERRIDE)" ]; then exit 0; fi; \
	if [ -n "$(CX_BUILD_SLOT)" ] && [ "$(notdir $(CX_BUILD_SLOT))" != ".build-slot" ]; then exit 0; fi; \
	if [ ! -f "$(CX_GATE_LOCK)" ]; then exit 0; fi; \
	$(call GATE_LOCK_WAIT_LOOP,check-gate-lock)

# ── deps-present (RULED: RS-7, RS-12, #1591 item 11) ────────────────────────
# A BUNDLED SOURCE THAT IS NOT IN THIS REPOSITORY. Since the first extraction,
# `cx-platform/sso`'s module source is `deps/cx-platform-sso/stdlib/sso.cx` —
# the checkout `deps.cxd` pins and `make deps-sync` fetches — and
# deps/cx-core-code/vcx/code/stdlib_bundle.v embeds it into all four profile builds from there.
#
# So the build has a precondition it never had, and this is where it is stated.
# `$embed_file` would refuse the missing path on its own, loudly enough, but
# five hundred lines into a V compile and in V's words, not ours; and the
# failure a reader must never see is the OTHER one — a `cx` that came out of a
# tree with no `deps/` and quietly does not answer `[?lib 'cx-platform/sso']`.
# That build cannot happen: the embed is a compile-time constant, so there is
# no arm in which the module is dropped. This target is the sentence that says
# which pin is missing and what to run, before V starts.
#
# It is DERIVED, not a second list: every `repo=` row of registry/modules.cxd
# names its own pinned paths, and a row added there is covered here the day it
# lands. The derivation is `grep`, not `cx`, on purpose — this runs BEFORE the
# binary that would read the registry exists.
#
# It is the BUILD-TIME half of one mechanism (#1589 item 23): embed from
# deps/, nothing copied. The pin-time half is scripts/bundle_check.cx at the
# end of `deps-sync` and `deps-check`, which applies the table
# conformance/bundle_sources.cxd grades — the same `missing-pinned-source`
# class, plus the questions only a cx can answer (is the repository pinned at
# all; is its source committed here by mistake). This half stays `grep` so a
# `make clean` tree with its deps/ still rebuilds with no cx present
# (scripts/reproduce_release.cx does exactly that).
#
# THE V HALF (RULED: RS-7, RS-12). A V repository's modules are not embedded,
# they are COMPILED from the pin through -path (CX_DEPS_VPATH, beside
# DEPS_CX). V has no `$embed_file` to fail on here: a module missing from the
# search path is "cannot import module", or worse, a like-named module found
# somewhere else. So for every deps.cxd row carrying a v-fork= this refuses,
# before V starts, a tree whose deps/<repo>/vcx/ holds no module, a search path
# that does not name that root, and — the silent case — a directory under vcx/
# named like a pinned module that tracks no file: a copy left behind by the
# module's own leave, which V would find first (vcx/ is its v.mod folder).
# sync-cmd-split — `module main` is split across two physical trees now that
# cx-core-code owns cmd/'s anchor (main.v) while this repository keeps the
# platform-profile and flow companions that never leave it (flow.v,
# flow_serve.v, platform_verbs_d_cx_platform.v, the xap_*.v module-main
# stay-files, RS-8, D73a): `v` refuses two directory targets ("Too many
# targets"), so the pinned checkout's own vcx/cmd/ gains a SYMLINK per
# stay-file instead of a second compile root — deps/ is gitignored, so this
# never touches a tracked byte of the pin. It is IDEMPOTENT (#1616): a link
# already pointing at this tree's file is left alone, only a missing or wrong
# one is made, and only a stale one (a stay-file this tree no longer has, or a
# link to anywhere else) is removed — deleting and re-making every link on
# every build left the pin's cmd/ newer than the artifact, so every build
# relinked (check-sync-cmd-split holds it).
#
# sync-cmd-links is the link half alone, over SYNC_CMD_DIR (the pin's vcx/cmd/
# by default): check-sync-cmd-split points it at a scratch directory, so the
# self-test never plants a stale link in, or touches, the cmd/ that the steps
# running beside it build from (two landing-gate reds 2026-10-05, 18:44Z and
# 23:08Z: a parallel build's sync and relink touched the pin's cmd/ between the
# check's stamp and its third run, and the check's own planted link made every
# build running beside it relink).
.PHONY: sync-cmd-split sync-cmd-links
SYNC_CMD_DIR ?= deps/cx-core-code/vcx/cmd
sync-cmd-links:
	@[ -d "$(SYNC_CMD_DIR)" ] || exit 0; \
	for l in "$(SYNC_CMD_DIR)"/*.v; do \
	  [ -L "$$l" ] || continue; \
	  b=$$(basename "$$l"); \
	  [ -f "vcx/cmd/$$b" ] && [ "$$(readlink "$$l")" = "$(CURDIR)/vcx/cmd/$$b" ] || rm -f "$$l"; \
	done; \
	for f in vcx/cmd/*.v; do \
	  l="$(SYNC_CMD_DIR)/$$(basename $$f)"; \
	  [ -L "$$l" ] && [ "$$(readlink "$$l")" = "$(CURDIR)/$$f" ] || ln -sfn "$(CURDIR)/$$f" "$$l"; \
	done

sync-cmd-split: sync-cmd-links
	@# Every artifact this recipe (or an ordinary build) leaves untracked in the
	@# pin checkout -- the stay-file symlinks just made, this repository's own
	@# nested deps/ mirror (already covered by the pin's OWN tracked .gitignore,
	@# named here anyway so this file is a complete account), vcx/target/ (build
	@# output; 0 files under it are ever tracked there) and a test's
	@# __snapshots__/ -- goes in deps/cx-core-code/.git/info/exclude, a
	@# per-checkout, never-committed ignore list (RULED: RS-7, RS-8). `git status`
	@# of the pin is then clean by construction after this target runs, so
	@# `deps-sync`'s checkout-drift refusal (which the spec's "has local changes"
	@# means literally -- any uncommitted change, not only a tracked one, #1591's
	@# Risks) never fires on the front door's OWN byproducts; a genuine edit to a
	@# TRACKED file still shows in `git status` and still refuses, unchanged.
	@if [ -d deps/cx-core-code/.git ]; then \
	  exf=deps/cx-core-code/.git/info/exclude; \
	  mkdir -p "$$(dirname "$$exf")"; \
	  [ -f "$$exf" ] || : > "$$exf"; \
	  awk '/^# BEGIN sync-cmd-split$$/{skip=1} /^# END sync-cmd-split$$/{skip=0; next} !skip' "$$exf" > "$$exf.tmp"; \
	  { cat "$$exf.tmp"; \
	    echo "# BEGIN sync-cmd-split"; \
	    for f in vcx/cmd/*.v; do echo "vcx/cmd/$$(basename $$f)"; done; \
	    echo "deps/"; \
	    echo "vcx/target/"; \
	    echo "__snapshots__/"; \
	    echo "# END sync-cmd-split"; \
	  } > "$$exf"; \
	  rm -f "$$exf.tmp"; \
	fi
	@# cx-core-code's own test helpers (testenv.cx_bin() and friends) compute
	@# "my own repo root" from @VMODROOT (correct: deps/cx-core-code is its own
	@# git checkout) and then reach OTHER pins — deps/cx-core-data's corpus, most
	@# often — by walking UP AND BACK DOWN into "deps/<repo>/...", exactly the
	@# nested layout a STANDALONE build of this repository has (its own deps.cxd
	@# pins cx-core-data too). The front door's assembled build keeps every pin
	@# as a SIBLING of deps/cx-core-code instead (one fetch, not two), so this
	@# nested deps/ is populated with symlinks to those siblings -- never itself,
	@# which would loop.
	@if [ -d deps/cx-core-code ] && [ ! -L deps/cx-core-code/deps ]; then \
	  mkdir -p deps/cx-core-code/deps; \
	  for d in deps/*/; do \
	    r=$$(basename "$$d"); \
	    [ "$$r" = cx-core-code ] && continue; \
	    [ -e "deps/cx-core-code/deps/$$r" ] || ln -sfn "$(CURDIR)/deps/$$r" "deps/cx-core-code/deps/$$r"; \
	  done; \
	fi
	@# extraction_gate_probe (and CX_CORPUS_MERGED below) walk ONE directory
	@# recursively, no -path-style search list -- a MERGED view, symlinks only,
	@# never the real conformance/ (other steps' `git ls-files`-based counts
	@# must not see it): cx-core-code's moved corpus PLUS whatever conformance/
	@# still carries directly. `ln -sfn`, never `-sf`: two builds at once (a
	@# parallel gate) can both pass the -delete, and the second `ln -sf` over the
	@# first's link to a DIRECTORY follows it and writes the link inside the
	@# pin's own tree — deps/cx-core-code/conformance/stdlib/stdlib, a loop that
	@# made the next deps-sync refuse the pin as drifted (2026-10-06 01:1xZ).
	@# REFRESHED IN PLACE, never emptied first (#1917, gate-1011f): every make
	@# that reaches deps-present ran this, and it deleted EVERY link before
	@# re-making them, so a reader in a parallel step (extraction_gate_cli's
	@# shards, the probe) opened conformance-merged/code.cxd inside that window
	@# and panicked "cannot read …/code.cxd". Now a link already pointing
	@# where it should is left alone; a wrong one is replaced (ln -sfn); a link
	@# whose source is gone is removed. The later source wins a basename, as
	@# the old loop's last ln did (walked in reverse, the first seen kept).
	@mkdir -p deps/cx-core-code/vcx/target/conformance-merged
	@m=deps/cx-core-code/vcx/target/conformance-merged; rev=''; want='/'; \
	for e in conformance/*.cxd conformance/*.md conformance/llm deps/cx-core-code/conformance/*; do \
	  [ -e "$$e" ] && rev="$$e $$rev"; \
	done; \
	for e in $$rev; do \
	  b=$$(basename "$$e"); case "$$want" in *"/$$b/"*) continue ;; esac; want="$$want$$b/"; \
	  [ "$$(readlink "$$m/$$b" 2>/dev/null)" = "$(CURDIR)/$$e" ] || ln -sfn "$(CURDIR)/$$e" "$$m/$$b"; \
	done; \
	for l in "$$m"/* "$$m"/.[!.]*; do \
	  [ -L "$$l" ] || continue; case "$$want" in *"/$$(basename "$$l")/"*) ;; *) rm -f "$$l" ;; esac; \
	done
.PHONY: deps-present
deps-present: sync-cmd-split
	@missing=""; \
	for f in $$(grep '\[module ' registry/modules.cxd | grep -v 'status=planned' | grep -oE 'source=deps/[^] ]+' | sed 's/^source=//' | sort -u); do \
	  [ -f "$$f" ] || missing="$$missing $$f"; \
	done; \
	if [ -n "$$missing" ]; then \
	  echo "deps-present: FAILED — a pinned repository's bundled source is not in this tree:" >&2; \
	  for f in $$missing; do echo "    $$f" >&2; done; \
	  echo "  registry/modules.cxd declares it under a repo= row and deps.cxd pins that repository." >&2; \
	  echo "  Run \`make deps-sync\` (or \`make union\`, which does it first). The build does NOT" >&2; \
	  echo "  continue without it: a cx binary missing a bundled module is not a smaller cx." >&2; \
	  exit 1; \
	fi; \
	vbad=""; \
	for r in $$(grep -oE '\[dep [^]]*v-fork=[0-9a-f]+' deps.cxd | grep -oE 'repo=[^] ]+' | sed 's/^repo=//' | sort -u); do \
	  root="deps/$$r/vcx"; \
	  if ! ls "$$root"/*/*.v >/dev/null 2>&1; then \
	    vbad="$$vbad~$$root is not there -- deps.cxd pins $$r as a V repository (v-fork=) and its modules are compiled from it"; \
	  else case "|$(CX_DEPS_VPATH)|" in *"|$(CURDIR)/$$root|"*) ;; \
	    *) vbad="$$vbad~$$root is not on the V search path [$(CX_DEPS_VPATH)] -- the Makefile did not derive this row from deps.cxd";; esac; \
	  fi; \
	  for m in "$$root"/*/; do m=$$(basename "$$m"); \
	    [ -n "$$(git -C "deps/$$r" ls-files "vcx/$$m" 2>/dev/null | head -1)" ] || continue; \
	    if [ -d "vcx/$$m" ] && [ -z "$$(git ls-files "vcx/$$m" 2>/dev/null | head -1)" ] && git rev-parse --git-dir >/dev/null 2>&1; then \
	      vbad="$$vbad~vcx/$$m is on disk and tracks nothing -- a stale copy of a module that left this tree; V searches vcx/ before the pin, so it would compile in place of $$root/$$m (remove it)"; \
	    fi; \
	  done; \
	done; \
	if command -v "$(DEPS_CX)" >/dev/null 2>&1; then \
	  cxv=$$( { $(call DEPS_SYNC_RUN,--vpath --dir "$(CURDIR)/deps"); } 2>/dev/null); \
	  if [ -n "$$cxv" ] && [ "$$cxv" != "$(CX_DEPS_VPATH)" ]; then \
	    vbad="$$vbad~the V search path this Makefile derives [$(CX_DEPS_VPATH)] is not what \`cx deps sync --vpath\` answers [$$cxv] -- spec §3.3 read two ways"; \
	  fi; \
	fi; \
	if [ -n "$$vbad" ]; then \
	  echo "deps-present: FAILED — a pinned V repository cannot be compiled from its pin:" >&2; \
	  echo "$$vbad" | tr '~' '\n' | sed '/^$$/d; s/^/    /' >&2; \
	  echo "  Run \`make deps-sync\` first. A build that compiled an older in-tree copy, or nothing, in" >&2; \
	  echo "  place of the pinned module is the failure this refusal exists to prevent (RULED: RS-7)." >&2; \
	  exit 1; \
	fi

# check-sync-cmd-split (cx-private issue 1616, the front door's half): the
# recipe above is idempotent — a run over links already right touches
# nothing in the pin's vcx/cmd/ (it deleted and re-made every link, so every
# build relinked), and a stale link is still removed.
.PHONY: check-sync-cmd-split
check-sync-cmd-split: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-sync-cmd-split:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/sync_cmd_split_selftest.cx

# check-gitconfig-home (cx-private issue 1601, from #1594 D5a): `devbox run
# setup` rewrites a copied global gitconfig's paths under another user's home
# (core.excludesfile, commit.template, tool paths) to $HOME with
# scripts/gitconfig_home.cx; the self-test proves it on planted configs under
# a temp HOME and never reads or writes the user's own.
.PHONY: check-gitconfig-home
check-gitconfig-home: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-gitconfig-home:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/gitconfig_home_selftest.cx

# The pinned V compiler binary is rebuilt when its sources moved (#1899). The
# third_party/v gitlink moves with a fork bump; the binary beside it is an untracked
# artifact nothing rebuilt, so the loop's checkout compiled under the 2c38b21acf pin
# with a 2026-09-24 compiler and cx-home/v#9's cgen fix never reached its wasm bundle.
# Every recipe that compiles with $(V) through the builds below now proves the binary
# no older than cmd/v + vlib/v first (scripts/v_pin_fresh.cx: the fork's `v self` into a
# side file, atomic rename), once per checkout under the v-pin tree lock.
.PHONY: v-pin-fresh
v-pin-fresh:
	@if [ -x "$(TOOL_CX)" ] || command -v "$(TOOL_CX)" >/dev/null 2>&1; then \
	  $(TOOL_CX) --allow-all $(CURDIR)/scripts/tree_lock.cx v-pin third_party/v/v $(TOOL_CX) --allow-all $(CURDIR)/scripts/v_pin_fresh.cx $(CURDIR)/third_party/v; \
	else echo "v-pin-fresh: no cx to run it with (TOOL_CX=$(TOOL_CX)); skipped — deps-sync needs one too"; fi

# check-v-pin-fresh (https://github.com/cx-home/cx-private/issues/2175): the guard above decides
# by content — a stamp beside the binary (vstamp: the hash of the compiler sources it was built
# from + the hash of the binary) — not by file times, which a door made by copying defeated
# (cx-home/v#120). The self-test drives scripts/v_pin_fresh.cx over fake V trees under a temp
# dir (a `v` that is a shell script; no real compiler is built) on the same TOOL_CX the build uses.
.PHONY: check-v-pin-fresh
check-v-pin-fresh:
	@$(TOOL_CX) --allow-all $(CURDIR)/scripts/v_pin_fresh_selftest.cx $(CURDIR)/scripts/v_pin_fresh.cx

# CX_STAMP_ROOT=$(CURDIR) (D91a, #1591 item K14, on every recursive call into
# the cx-core-code pin below): `commit` in `cx --version` names the tree the
# binary was BUILT FROM, which is this front door — the tag CO-4/#979's
# invariant reads (tag == VERSION == artifact commit) lives here, not in the
# pin. cx-core-code's own HEAD stays visible as the `core` line beside
# `V fork` (its vcx/Makefile's CX_CORE_COMMIT, unconditional on this).
# The SQLite the product links (cx-private#1923, the sql-roundtrips row). cx-core-code's
# vcx/Makefile links the upstream archive CX_SQLITE_A names, else the devbox profile's under
# DEPS_THIRD_PARTY_PATH, else Homebrew's keg, else the system library (cx-platform-db#8). A git
# worktree — every train, gate and measurement tree — has no .devbox of its own, so its build
# fell through to Homebrew's sqlite (3.54.1, built with ENABLE_MEMORY_MANAGEMENT: one page
# cache shared by every connection behind one mutex) and `[par]` workers, each on its own
# connection, read one at a time: sql-roundtrips at k = 8, 1,000,000 statements, box-2, 2.65 s
# wall and 12.4 s system CPU on that link against 0.67 s and 1.2 s on the devbox archive the
# main checkout links. A worktree now names the main checkout's devbox archive (the same
# devbox.json), and every build-vcx / build-vcx-pgo checks that the cx it made carries the
# archive's SQLITE_SOURCE_ID (scripts/sqlite_link_check.cx). CX_SQLITE_A given on the command
# line or in the environment wins (CX_SQLITE_A=none keeps the system link, not checked).
DEVBOX_MAIN_TREE := $(patsubst %/.git,%,$(shell git rev-parse --path-format=absolute --git-common-dir 2>/dev/null))
DEVBOX_SQLITE_A := $(firstword $(wildcard $(CURDIR)/.devbox/nix/profile/default/lib/libsqlite3.a $(DEVBOX_MAIN_TREE)/.devbox/nix/profile/default/lib/libsqlite3.a))
ifeq ($(origin CX_SQLITE_A),undefined)
ifneq ($(DEVBOX_SQLITE_A),)
export CX_SQLITE_A := $(DEVBOX_SQLITE_A)
endif
endif
SQLITE_LINK_CHECK = $(CURDIR)/deps/cx-core-code/vcx/target/cx --allow-read --allow-subprocess $(CURDIR)/scripts/sqlite_link_check.cx $(CURDIR)/deps/cx-core-code/vcx/target/cx '$(CX_SQLITE_A)'

# embed-label (cx-core-code#390 K4, design-core390a T2): a by-name row (`[?lib 'cx-platform/connector']`)
# runs the module text the cx embedded at compile time, from the deps/ checkouts as they stood at the
# build; a checkout moved afterwards changes nothing in the binary. The 466 kit embedded connector
# ae5e355 (the pin, 183 commits behind connector main) and every by-name connector row of record was
# labelled by a by-path sha it never ran. Every build-vcx / build-vcx-dev / build-vcx-pgo now asks the
# binary it made for each module it carries (`cx stdlib list` / `cx stdlib source`) and writes
# <cx>.embed beside it: `<module> <repo>@<sha>[+dirty] <sha256 of the text> <deps path>`, headed by
# the binary's own sha256. The STREAMS row harnesses run `--check <cx> <program.cx>...` before a row:
# a by-name row on a cx with no label of its own is REFUSED (exit 3); a by-path row owes none.
# A cx that answers `cx version --embedded` (cx-private#2166: each module, the sha256 of its text, its
# repository@sha stamped at build time) answers for itself: --check reads that and owes no label.
EMBED_LABEL = $(CURDIR)/scripts/embed_label.cx
EMBED_LABEL_WRITE = --allow-read --allow-write --allow-subprocess $(EMBED_LABEL)
.PHONY: embed-label check-embed-label check-embed-label-selftest
embed-label:
	@$(CURDIR)/deps/cx-core-code/vcx/target/cx $(EMBED_LABEL_WRITE) $(CURDIR)/deps/cx-core-code/vcx/target/cx $(CURDIR)/deps
check-embed-label:
	@$(CURDIR)/deps/cx-core-code/vcx/target/cx --allow-read --allow-subprocess $(EMBED_LABEL) --check $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-embed-label-selftest:
	@$(CURDIR)/deps/cx-core-code/vcx/target/cx $(EMBED_LABEL_WRITE) --self-test

.PHONY: check-sqlite-link check-sqlite-link-selftest
check-sqlite-link:
	@$(SQLITE_LINK_CHECK)
check-sqlite-link-selftest:
	@$(CURDIR)/deps/cx-core-code/vcx/target/cx --allow-read --allow-write --allow-subprocess $(CURDIR)/scripts/sqlite_link_check.cx --self-test

# vcx-cli: cx-core-code's `cli` alone into TARGET=$(VCX_TARGET) (relative to deps/cx-core-code/vcx),
# the helpers run as $(VCX_TOOL_CX) like every build entry point here — the build path
# check-fresh-box-build drives into a scratch target.
VCX_TARGET ?= target
.PHONY: vcx-cli
vcx-cli: deps-present vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx TARGET=$(VCX_TARGET) cli

# check-fresh-box-build (cx-private#2066): the first build on a box with NO cx — a new runner box,
# CI from scratch, a new developer. CXMACH-1 (d804137ab) moved cx-core-code's two build helpers,
# check_archive_alignment and portable_links, to cx and removed their shell forms; the pin's
# vcx/Makefile runs the cx form only when it is handed TOOL_CX, so with no cx at all the build
# stopped at the re2 shim rule ('scripts/check_archive_alignment.sh: No such file', rc 127;
# box-d3, 17:22 ET 11-18). The check hides every cx (CX_BIN names a path with nothing at it)
# and builds the cli into a scratch target, then runs it; both scratch targets are removed.
FRESH_BOX := deps/cx-core-code/vcx/target/fresh-box
.PHONY: check-fresh-box-build
check-fresh-box-build:
	@rm -rf $(FRESH_BOX) $(FRESH_BOX)-boot $(FRESH_BOX)-tool
	@$(MAKE) --no-print-directory vcx-cli CX_BIN=$(CURDIR)/vcx/target/no-cx-on-this-box VCX_TARGET=target/fresh-box VCX_BOOT_DIR=target/fresh-box-boot VCX_TOOL_COPY=$(CURDIR)/$(FRESH_BOX)-tool/cx
	@$(FRESH_BOX)/cx version > /dev/null || { echo "check-fresh-box-build: the cli built with no cx does not run" >&2; exit 1; }
	@rm -rf $(FRESH_BOX) $(FRESH_BOX)-boot $(FRESH_BOX)-tool
	@echo "check-fresh-box-build: OK — a box with no cx builds the cli, every build helper run (cx-private#2066)"

# vcx-bootstrap (cx-private#2066): every build entry point's last prerequisite. With a cx on the box
# (TOOL_CX resolves) or a bootstrap cx already built, it does nothing. With none, it builds one cli
# into deps/cx-core-code/vcx/$(VCX_BOOT_DIR) with the two build helpers OFF (CHECK_AR_ALIGN=true
# PORTABLE=true on the pin's vcx/Makefile — the only build that skips them, and it ships nowhere);
# VCX_TOOL_CX then falls back to that cx, so the build that follows runs every helper as cx, as on
# any other box. No shell form of a helper comes back (CXMACH-1, LANG-1).
VCX_BOOT_DIR ?= target/bootstrap
VCX_BOOT_CX = $(CURDIR)/deps/cx-core-code/vcx/$(VCX_BOOT_DIR)/cx
.PHONY: vcx-bootstrap
vcx-bootstrap: deps-present
	@c="$$(command -v "$(TOOL_CX)" 2>/dev/null)"; \
	if { [ -n "$$c" ] && [ -x "$$c" ]; } || [ -x "$(VCX_BOOT_CX)" ]; then exit 0; fi; \
	echo "vcx-bootstrap: no cx on this box (cx-private#2066): building one at $(VCX_BOOT_CX) with the build helpers off, to run them for the build that follows"; \
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX= CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx TARGET=$(VCX_BOOT_DIR) CHECK_AR_ALIGN=true PORTABLE=true cli

build-vcx: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx build
	@$(SQLITE_LINK_CHECK)
	@$(MAKE) --no-print-directory embed-label

# The CLI link kit for `cx build --native` (cx-private#1934 s2b, RULED: CXBLD-1934):
# cx-core-code's cli-kit — the CLI built once more through tools/cc_kit.sh, which
# keeps cx's C compiled as deps/cx-core-code/vcx/target/native-kit/libcx-cli.a +
# link.args beside target/cx, where `cx build --native` looks for it, and the
# kit's own cx, the image every `cx build` makes OUT from (it embeds no module
# source; cx-private#2008). test-vcx-suite needs it for the cx build tests; the
# guard skips the build when nothing changed.
.PHONY: build-vcx-kit
build-vcx-kit: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx cli-kit

# The product with profile-guided optimization (FLAGS-1, #1928): cx-core-code's build-pgo —
# an instrumented build, its training run over the conformance corpus and the Benchmarks
# Game, the profile-use build. What the release and cx-examples' pin build; the loop's
# steps stay on build-vcx (-O2) except perf-pair, which measures this binary (LOOPBIN-1,
# build-vcx-perf below). A training run that writes no profile fails it.
build-vcx-pgo: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx build-pgo
	@$(SQLITE_LINK_CHECK)
	@$(MAKE) --no-print-directory embed-label

# Unoptimised dev build of libcx + cx (no -prod/-Os). Functionally
# identical for tests but compiles far faster; the test path depends on
# this instead of the -prod `build-vcx`. Shipped artifacts use `build-vcx`.
build-vcx-dev: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx build-dev CX_DFLAGS='$(CX_DFLAGS)'
	@$(CURDIR)/deps/cx-core-code/vcx/target/cx-dev $(EMBED_LABEL_WRITE) $(CURDIR)/deps/cx-core-code/vcx/target/cx-dev $(CURDIR)/deps

# build-re2-shim (cx-private#1946, SELRUN): the one vcx artifact every build
# shares. lib, cli, lib-dev, cli-dev, each profile artifact and db-real-cx all
# depend on re2-shim, and its rule writes cx_re2_shim.o and the archive in
# place. The post-merge run's prebuild (scripts/postmerge_steps.cx) builds
# build-vcx, build-vcx-dev, the profile matrix and db-real-cx side by side,
# each in its own vcx sub-make. So it runs this first and alone (with
# v-pin-fresh), and no two sub-makes can find the shim stale at once.
.PHONY: build-re2-shim
build-re2-shim: check-gate-lock deps-present v-pin-fresh vcx-bootstrap
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx re2-shim

# ── The §4 PROFILE MATRIX as ordinary build steps (#1449, RULED: 1449-a) ─────
# These used to be built nowhere: `test-profile-gate` built the whole matrix
# from scratch inside the SERIAL TAIL of `make test`, after the -j block had
# drained, and `test-extraction-gate` and `abi-gc-gate` each ran their own
# `$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx build-data-dev` inside the block — two concurrent recursive
# sub-makes writing the same two artifacts, with nothing sequencing them.
#
# Both halves are fixed by naming the builds ONCE, here, as targets that
# depend on `build-vcx` and on nothing else. Inside any single make invocation
# the DAG then has exactly one node per artifact, so the data profile is built
# once and both gates wait on it; and the profile matrix runs inside the -j
# block, where it is ordinary parallel work, instead of at the head of the
# serial tail. The vcx recipes carry the same relink guard `build-vcx` does
# (#1449 at LIB_CORE_BUILD_ID), so the tail's own recursive build finds every
# artifact current and skips it — make's freshness, not a second copy of the
# list.
#
# `build-profiles-dev` re-enters vcx for the FULL matrix rather than naming the
# embed/cli half here: the data half hits its guard and costs two `find`s, and
# a hand-copied list one recipe away from vcx's own is exactly the drift the
# roster gates exist to stop.
#
# CONCURRENT profile builds (#1590). The five dev artifacts are independent —
# distinct output paths under target/profiles/, distinct `-d` sets, a build-id
# guard each (#995, #1449) — and inside the storm they already build side by
# side under the storm's `-j`. Outside it (a pre-merge `make test-profile-gate`,
# `make test-extraction-gate`, `devbox run baseline`'s first build) the two
# recipes below re-entered vcx SERIALLY: measured on box-2 (28 cores, VJOBS=14),
# the five builds took 51 s one after another. So each re-entry carries `-j`
# when — and only when — no jobserver is already in force: under the storm,
# MAKEFLAGS carries the parent's jobserver and the sub-make joins it, which is
# what it did before; forcing `-j` there would detach it from the storm's
# budget and print `warning: -jN forced in submake`. PROFILE_BUILD_JOBS caps
# the fan-out (five is the artifact count; there is nothing to gain above it).
# The DAG is unchanged: build-profile-data is still one node, so the two gates
# and the matrix never write the data artifacts concurrently (the #1449 rule).
PROFILE_BUILD_JOBS ?= 5
PROFILE_BUILD_J = $(if $(findstring jobserver,$(MAKEFLAGS)),,-j$(PROFILE_BUILD_JOBS))
.PHONY: build-profile-data build-profiles-dev build-profiles
build-profile-data: build-vcx
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx $(PROFILE_BUILD_J) build-data-dev

build-profiles-dev: build-profile-data
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx $(PROFILE_BUILD_J) build-profiles-dev

# build-profiles (PROD, no -dev) — the release flow's package act (phase 2, the
# R2.2 staging; flows/ci-acts.cx, scripts/release.sh's until RFLOW-1) calls
# this to produce the data/embed/cli release profile tarballs alongside the
# platform default. #1670 measurement: this target did not exist here (only
# its -dev sibling did) and release.sh still spelled the call as `make -C vcx
# build-profiles`, a path RS-12's extraction removed (vcx/ itself has no
# Makefile any more; the sub-make lives at deps/cx-core-code/vcx). A cut run
# on this tree would have failed at this exact step before ever reaching R2.2's
# per-profile install verification -- named here rather than silently patched
# only in release.sh, since the -dev/non-dev pair should stay symmetric.
build-profiles: build-vcx
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx $(PROFILE_BUILD_J) build-profiles

# v0.7.5 — build libcx.wasm + libcx.js (emscripten
# loader) + cxlib.js (hand-written wrapper). Produces dist/wasm/.
# Opt-in: not invoked by the default `build` target so contributors
# without emcc on PATH aren't blocked. The guide CI step invokes
# this before scripts/gen_guide/scaffold.sh so the playground page
# bundles the WASM artifacts. Depends on the patched V at
# third_party/v/v (carries the wasm32-emcc vmemcpy fix); falls back
# to system V at the cost of broken Option payloads — see
# the patched-V README at third_party/v/README.md (P1).
build-wasm: v-pin-fresh
	CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh

# Gate 17 — stage the playground bundle under dist/playground-preview/
# so scripts/test_playground_smoke.cx has a docroot to boot Python's
# http.server against. The layout matches the URL probes the smoke
# script issues: playground.{html,js,css} at the root, wasm artifacts
# under dist/wasm/ (nested), so a `cd dist/playground-preview &&
# python3 -m http.server` exposes /playground.html, /playground.js,
# /playground.css, /dist/wasm/libcx.js, /dist/wasm/cxlib.js — the
# exact set the smoke check curl-probes. Depends on build-wasm so the
# wasm artifacts exist before we copy. When emcc is unavailable,
# build-wasm fails noisily upstream and this target is never reached;
# scripts/test_playground_smoke.cx then reports its documented
# "playground-preview not built" failure.
build-playground: v-pin-fresh
	@echo "[build-playground] (re)building libcx-async + libcx-pthreads variants"
	@# Two wasm variants — cxlib.js dynamically loads one or the other
	@# at runtime based on crossOriginIsolated + SharedArrayBuffer
	@# availability (cxlib.js §init, ~line 47-70):
	@#   - libcx-async (SINGLE_FILE=1 ASYNCIFY=1 PTHREADS=0) — generic
	@#     HTTP + file:// + GitHub Pages. SINGLE_FILE inlines the wasm
	@#     so file:// double-click works (Chrome blocks sibling fetch
	@#     on null-origin pages).
	@#   - libcx-pthreads (SINGLE_FILE=0 ASYNCIFY=1 PTHREADS=1) — when
	@#     COOP+COEP headers permit SharedArrayBuffer; real parallel
	@#     :par via Web Workers. Needs separate .wasm for pthread
	@#     workers to share the module instance via SAB.
	@# ASYNCIFY=1 lets wall-clock [?sleep DUR] yield through the JS
	@# event loop on the main thread without freezing the UI. The
	@# default `make build-wasm` keeps ASYNCIFY=0 so CLI/binding
	@# consumers don't pay it.
	@# ASYNCIFY_MODE=2 selects JSPI (-sASYNCIFY=2) instead of the
	@# classic binaryen Asyncify rewriter (#930): the classic rewriter
	@# under emcc 5.0.7 costs ~7x host stack per CX eval level, which
	@# shrank the recursion window to ~10-11 levels and broke the
	@# diagram walkers on stock example [64]. JSPI removes the
	@# instrumentation entirely — sync exports get full depth (the
	@# #319 guard trips catchably at ~40 levels) and the single-file
	@# bundle drops 36MB → 13MB. Requires a JSPI-capable browser
	@# (Chromium 137+); cxlib.js routes the async calls through
	@# WebAssembly.promising wrappers when Module.cxAsyncifyMode == 2.
	@# Build recipe mirrors scripts/gen_guide/guide.mk (build-playground-
	@# wasm-for-guide) so `build-playground` and `guide` stay consistent.
	@# libcx-sync: plain (ASYNCIFY=0) compatibility bundle for hosts
	@# WITHOUT the JSPI API (Safari; Firefox where still flag-gated).
	@# The JSPI bundles abort at instantiation there, so cxlib.js
	@# selects this one when WebAssembly.Suspending is absent — full
	@# recursion window, wall-clock [?sleep] raises catchable CXER0270
	@# (mock sleeps work). No pthreads.
	@SINGLE_FILE=1 ASYNCIFY=1 ASYNCIFY_MODE=2 PTHREADS=0 OUT_NAME=libcx-async    CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@SINGLE_FILE=0 ASYNCIFY=1 ASYNCIFY_MODE=2 PTHREADS=1 OUT_NAME=libcx-pthreads CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@SINGLE_FILE=1 ASYNCIFY=0                 PTHREADS=0 OUT_NAME=libcx-sync     CX_BUILD_VERSION="$(GUIDE_TREE_VERSION)" DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/build_libcx_wasm.sh
	@echo "[build-playground] staging dist/playground-preview/"
	@rm -rf dist/playground-preview
	@mkdir -p dist/playground-preview/playground
	@mkdir -p dist/playground-preview/playground/vendor
	@mkdir -p dist/playground-preview/wasm
	@mkdir -p dist/playground-preview/dist/wasm
	@cp scripts/gen_guide/playground/playground.html dist/playground-preview/
	@cp scripts/gen_guide/playground/playground.js dist/playground-preview/playground/
	@cp scripts/gen_guide/playground/playground.css dist/playground-preview/playground/
	@cp scripts/gen_guide/playground/playground.examples.js dist/playground-preview/playground/
	@cp scripts/gen_guide/playground/playground.primer.js dist/playground-preview/playground/
	@cp scripts/gen_guide/playground/playground.datasets.js dist/playground-preview/playground/
	@cp scripts/gen_guide/playground/jspi_probe.html dist/playground-preview/playground/
	@# highlight/ + assets/ make the preview docroot FAITHFUL to the shipped
	@# page (#1007's offline run surfaced two ERR_FILE_NOT_FOUND here that
	@# docs/guide does not have — the smoke gate must test the real layout).
	@mkdir -p dist/playground-preview/highlight dist/playground-preview/assets
	@cp scripts/gen_guide/highlight/*.js dist/playground-preview/highlight/ 2>/dev/null || true
	@cp -R scripts/gen_guide/assets/. dist/playground-preview/assets/ 2>/dev/null || true
	@# The vendored diagram renderer (#1007) — mermaid at a pinned version,
	@# no longer a jsDelivr <script>. It is staged like any other playground
	@# asset because it IS one now; the license travels with it, the way
	@# third_party/re2's does into every release tarball. Copied, not
	@# symlinked, so the preview docroot is self-contained.
	@cp scripts/gen_guide/playground/vendor/mermaid.min.js dist/playground-preview/playground/vendor/
	@cp scripts/gen_guide/playground/vendor/LICENSE-mermaid.txt dist/playground-preview/playground/vendor/
	@cp dist/wasm/cxlib.js dist/playground-preview/wasm/cxlib.js
	@cp dist/wasm/libcx-async.js dist/playground-preview/wasm/libcx-async.js
	@cp dist/wasm/libcx-sync.js dist/playground-preview/wasm/libcx-sync.js
	@if [ -f dist/wasm/libcx-pthreads.js ]; then cp dist/wasm/libcx-pthreads.js dist/playground-preview/wasm/libcx-pthreads.js; fi
	@if [ -f dist/wasm/libcx-pthreads.wasm ]; then cp dist/wasm/libcx-pthreads.wasm dist/playground-preview/wasm/libcx-pthreads.wasm; fi
	@# Smoke-test compatibility: also stage flat copies under dist/wasm/
	@# so scripts/test_playground_smoke.cx (which queries dist/wasm/*
	@# directly) keeps working alongside the absolute-URL layout that
	@# matches docs/guide/ deployment.
	@cp dist/wasm/cxlib.js dist/playground-preview/dist/wasm/cxlib.js
	@cp dist/wasm/libcx-async.js dist/playground-preview/dist/wasm/libcx-async.js
	@cp dist/wasm/libcx-sync.js dist/playground-preview/dist/wasm/libcx-sync.js
	@if [ -f dist/wasm/libcx-pthreads.js ]; then cp dist/wasm/libcx-pthreads.js dist/playground-preview/dist/wasm/libcx-pthreads.js; fi
	@if [ -f dist/wasm/libcx-pthreads.wasm ]; then cp dist/wasm/libcx-pthreads.wasm dist/playground-preview/dist/wasm/libcx-pthreads.wasm; fi
	@# Staleness gate (#992). The three builds above are unconditional, so
	@# reaching here with a stale artifact means one of them silently did
	@# not produce what it claimed — which is exactly the failure that
	@# shipped a 0.13.0 engine into a v0.17 playground for five releases.
	@# The gate refuses rather than staging it.
	@$(MAKE) --no-print-directory wasm-fresh-gate
	@# cx-private#2053: the bundle just built names this tree's head (refused when it
	@# does not); a tree with no built cx has no headline to compare, and says so.
	@if [ -x "$(CURDIR)/deps/cx-core-code/vcx/target/cx" ]; then $(MAKE) --no-print-directory guide-engine-version-check; else echo "[build-playground] NOTE: no deps/cx-core-code/vcx/target/cx — engine version check skipped (make build-vcx)"; fi
	@echo "[build-playground] OK — dist/playground-preview/ ready (libcx-async + libcx-pthreads + libcx-sync staged)"

# ── playground engine staleness gate (#992) ───────────────────────────────────
# Two signals, either of which means the playground would run an engine that is
# not this tree's: an artifact older than vcx/ + stdlib/ + VERSION + the build
# script, or an artifact whose own cx_version() export disagrees with VERSION.
# Run it directly to ask "is my playground current?"; `build-playground` runs it
# as a post-condition, and `guide` runs it in --warn mode (guide reuses the
# existing bundle by design, but must never do so silently).
.PHONY: wasm-fresh-gate
wasm-fresh-gate:
	@OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/check_wasm_fresh.sh

# One shared prerequisite for every step that RUNS the playground bundle: build
# it when stale, prove it fresh, once. Two steps each doing "check || build"
# under -j raced on 2026-09-14 (run on 226a4ae27): one built, the other read
# dist/wasm/cxlib.js mid-write and its shard died on "Unexpected end of
# input". A prerequisite serializes the build ahead of both — inside ONE make.
# The post-merge flow runs each step as its own make (#1817), so on a645cd136
# test-playground-mermaid and test-playground-wasm-traps each found the bundle
# stale and each ran build-playground; the other's build_libcx_wasm.sh removed
# libcx-sync.js before it relinked it, and mermaid, its own build and freshness
# proof done, read "no node-loadable wasm bundle under dist/wasm/". The check and
# the build now run under scripts/tree_lock.cx (vcx/target/wasm-bundle.lock): the
# second step waits, finds the first one's bundle fresh, and does not rebuild.
.PHONY: wasm-bundle-fresh wasm-bundle-fresh-locked
wasm-bundle-fresh:
	@$(TOOL_CX) --allow-all $(CURDIR)/scripts/tree_lock.cx wasm-bundle dist/wasm/ $(MAKE) --no-print-directory wasm-bundle-fresh-locked
# check_wasm_fresh.sh compares the bundle with vcx/ + stdlib/ + VERSION, not with the
# compiler: a V binary newer than the bundle (v-pin-fresh rebuilt it after a fork bump,
# #1899) means the bundle was compiled by the previous compiler and is rebuilt too.
wasm-bundle-fresh-locked: v-pin-fresh
	@if [ -x "$(CURDIR)/third_party/v/v" ] && [ -f dist/wasm/libcx-sync.js ] && [ "$(CURDIR)/third_party/v/v" -nt dist/wasm/libcx-sync.js ]; then \
	  echo "[wasm-bundle-fresh] third_party/v/v is newer than dist/wasm/libcx-sync.js — rebuilding the bundle with the current compiler (#1899)"; \
	  $(MAKE) build-playground || exit $$?; \
	fi
	@OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/check_wasm_fresh.sh >/dev/null 2>&1 || $(MAKE) build-playground
	@OUTDIR=$(CURDIR)/dist/wasm ./deps/cx-core-code/scripts/wasm/check_wasm_fresh.sh

# Optional Apache Arrow C-Data interop library (libcx_arrow per ADR
# 0015 D9 / spec/03-approved/core/abi.md §2.11). Separate from libcx; a binding dlopens
# this library independently — none is built from this tree any more
# (RULED: RS-12, RS-8; #1591 item K3: the four active bindings left whole).
build-lib-arrow: build-vcx
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx lib-arrow

build-lib: build-vcx

# Copy vcx dylib + header into dist/ (V implementation is primary)
dist: build-vcx
	mkdir -p $(DIST_DIR)/lib $(DIST_DIR)/include
	cp -f deps/cx-core-code/include/cx.h $(DIST_DIR)/include/
	@if [ -f $(VCX_DYLIB) ]; then cp -f $(VCX_DYLIB) $(DIST_DIR)/lib/libcx.dylib; fi
	@if [ -f $(VCX_SO) ]; then cp -f $(VCX_SO) $(DIST_DIR)/lib/libcx.so; fi
	@echo "dist: $(DIST_DIR)/include/cx.h $(DIST_DIR)/lib/"

# Install libcx system-wide (default: /usr/local; override with PREFIX=...)
install: dist
	install -d $(PREFIX)/lib $(PREFIX)/include $(PREFIX)/lib/pkgconfig
	@if [ -f $(DIST_DIR)/lib/libcx.dylib ]; then install -m 755 $(DIST_DIR)/lib/libcx.dylib $(PREFIX)/lib/; fi
	@if [ -f $(DIST_DIR)/lib/libcx.so ]; then install -m 755 $(DIST_DIR)/lib/libcx.so $(PREFIX)/lib/; fi
	install -m 644 $(DIST_DIR)/include/cx.h $(PREFIX)/include/
	sed "s|@PREFIX@|$(PREFIX)|g" cx.pc.in > $(PREFIX)/lib/pkgconfig/cx.pc
	@echo "installed libcx → $(PREFIX)/lib/ header → $(PREFIX)/include/ pkg-config → $(PREFIX)/lib/pkgconfig/cx.pc"

uninstall:
	rm -f $(PREFIX)/lib/libcx.dylib $(PREFIX)/lib/libcx.so
	rm -f $(PREFIX)/include/cx.h
	rm -f $(PREFIX)/lib/pkgconfig/cx.pc
	@echo "uninstalled libcx from $(PREFIX)"

# ── release-build-cli (cx-private#1934 s2a, RULED: CXBLD-1934) — an internal
# testing build of ONE program, not the cut: `cx build` packs PROG and this
# head's cx into dist/<prog>-v<major.minor>-pre-<commit>-<os>-<arch> (the
# commit is the one `cx --version` names, the same one the CXBLD001 trailer
# records and `OUT --version` prints) and writes dist/README-internal.md beside
# it (same OS/arch only; the files the program reads are not embedded; the
# quarantine flag after a browser download).
#   make release-build-cli PROG=path/to/prog.cx [RUN_FLAGS='--allow-read'] [NATIVE=1]
# The image is the link kit's (build-vcx-kit), which embeds no module source:
# OUT carries its program's import closure and no other module (cx-private#2008).
# NATIVE=1 passes --native (s2b): the hot pure defs a training run reached are
# linked in as machine code.
.PHONY: release-build-cli
release-build-cli: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
release-build-cli: build-vcx build-vcx-kit
	@test -n "$(PROG)" || { echo 'release-build-cli: PROG=<path to a .cx program> is required' >&2; exit 2; }
	@test -f "$(PROG)" || { echo 'release-build-cli: no file $(PROG)' >&2; exit 2; }
	@set -e; \
	  sha=$$("$(CX_BIN)" --version | awk '$$1 == "commit" { print $$2 }'); \
	  ver=$$("$(CX_BIN)" --version | head -1 | awk '{ print $$2 }'); \
	  mm=$$(cut -d. -f1,2 VERSION); \
	  os=$$(uname -s | sed -e 's/^Darwin$$/macos/' -e 's/^Linux$$/linux/'); \
	  arch=$$(uname -m); \
	  prog=$$(basename "$(PROG)" .cx); \
	  out="$$prog-v$$mm-pre-$$sha-$$os-$$arch$(if $(filter 1,$(NATIVE)),-native)"; \
	  flags='$(strip $(RUN_FLAGS))'; \
	  mkdir -p "$(DIST_DIR)"; \
	  "$(CX_BIN)" build $(if $(filter 1,$(NATIVE)),--native) $(RUN_FLAGS) "$(PROG)" -o "$(DIST_DIR)/$$out"; \
	  sed -e "s|@PROG@|$$prog|g" -e "s|@OUT@|$$out|g" -e "s|@SHA@|$$sha|g" \
	      -e "s|@VERSION@|$$ver|g" -e "s|@OS@|$$os|g" -e "s|@ARCH@|$$arch|g" \
	      -e "s|@FLAGS@|$${flags:+ $$flags}|g" -e "s|@FLAGS_TEXT@|$${flags:-none}|g" \
	      scripts/release_build_cli/README-internal.md.in > "$(DIST_DIR)/README-internal.md"; \
	  echo "release-build-cli: $(CURDIR)/$(DIST_DIR)/$$out"; \
	  echo "release-build-cli: $(CURDIR)/$(DIST_DIR)/README-internal.md"

# Install the verified CLI separately from the libcx shared library.
install-cli: build-vcx
	install -d $(PREFIX)/bin
	install -m 755 deps/cx-core-code/vcx/target/cx $(PREFIX)/bin/cx
	@echo "installed cx CLI → $(PREFIX)/bin/cx"

uninstall-cli:
	rm -f $(PREFIX)/bin/cx
	@echo "uninstalled cx CLI from $(PREFIX)/bin/cx"

# Smoke-test the staged CLI before promotion.
verify-cli: build-vcx
	./deps/cx-core-code/vcx/target/cx --help >/dev/null
	./deps/cx-core-code/vcx/target/cx --json examples/config.cx >/dev/null
	@echo "verified staged CLI at deps/cx-core-code/vcx/target/cx"

promote-cli: verify-cli install-cli
	@echo "promoted verified cx CLI to $(PREFIX)/bin/cx"

# ── Experience gate (the evaluation-experience checklist) ──────────────────────────

.PHONY: smoke-eval verify-examples verify-readme-blocks \
 verify-doc-blocks verify-doc-links bump-version-check release-verify

# F1, F2, F4, F5, F6, F7, F9 — the experience-gate hard-fail checks.
smoke-eval: build-vcx
	@tools/smoke-eval.sh

# F4 — every example must compile and round-trip cleanly.
# IN THE GATE MATRIX (TEST_TARGETS). It used to run only from
# tools/release-verify.sh, which meant examples/ was graded once per release
# cut and not once per landing — and examples/platform/ raises the stake,
# because its scenarios are the only thing in the tree that RUNS the
# platform command lines (`cx flow validate|diagram|run --ephemeral`,
# `cx xap check-surface`, an SSO login end to end) and compares the whole
# output. A step that only a release cut sees is where a broken example
# lives for a week.
#
# It is offline and deterministic, which is what earns it the place: no
# port, no clock read, no network, no store. Measured at the landing:
# 26 per-file readings and 8 platform scenarios, seconds in total.
verify-examples: build-vcx
	@tools/verify-examples.sh
	# #1477 — the readiness wait and the daemon-start-under-load retry
	# classifier, on planted servers. It runs BESIDE the step rather than as a
	# TEST_TARGETS entry of its own because it is a test of this step's own
	# harness, and the one scenario that binds a port (the sso deployment) is
	# the only thing either piece serves.
	@sh tools/scenario_wait_ready_selftest.sh

# F6 — README's runnable code blocks must run.
verify-readme-blocks: build-vcx
	@tools/verify-readme-blocks.sh

# F7 — per-binding quickstart blocks — RETIRED (RULED: RS-12, RS-8; #1591 item
# K3): the four active bindings left whole, so tools/verify-binding-quickstarts.sh's
# LIVE_BINDINGS table would check zero rows — its own header calls that the
# vacuous-gate failure mode ("no skip branch" was the point). Its own header
# also says removing a binding's row is "the same commit that unwires its test
# target", so the target retires here rather than being kept as a pass-on-nothing.
# The script stays tracked (registry/repos.cxd: repo=cx) but unwired — see
# RESULTS.md's LETTER for what would re-enable it.

# Documentation hygiene — every fenced ```cx block parses. No args =
# the script's defaults (spec/ docs-src/ docs/ README.md).
verify-doc-blocks: build-vcx
	@tools/verify-doc-blocks.sh

# V2 — V FORK divergence inventory (RULED: VC-1). CX builds against a
# permanent fork of the V compiler, so there is no pending-upstream state
# to track: this gate asserts that every commit third_party/v carries
# beyond its upstream base has a documented row in the register, and that
# no register row names a commit the fork has dropped. Red on undocumented
# divergence, in either direction.
#
# It replaced check-v-upstream, which queried the GitHub API for two
# tracked issues — a network dependency that made it advisory-only (CI ran
# it under continue-on-error, so it could never fail anything). This one is
# OFFLINE and deterministic, which is what earns it a place in TEST_TARGETS.
.PHONY: check-v-fork
# #1214: in a git WORKTREE third_party/v is a gitlink with no checkout (the
# worktree recipe symlinks only the built v binary), so the fork check has no
# submodule to inventory — it used to run the ancestry test against the
# SUPERPROJECT's HEAD and red every worktree gate with a bogus verdict, and
# under -j that red truncated the steps after it. The register is a property
# of the TREE (the same pin every worktree shares), proven in the checkout
# that has the submodule populated; in a worktree the step says so and passes.
check-v-fork: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-v-fork: build-vcx
	@if [ ! -e third_party/v/.git ]; then \
	  echo "check-v-fork: SKIP — third_party/v is not a populated submodule here (a worktree); the fork register is proven in the main checkout"; \
	else \
	  "$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_v_fork_patches.cx; \
	fi

# V module-cache soundness gate (#700 wave 2, VC-23) — adversarial proof of
# the -usecache key: for every input that can change a cached object's bytes,
# mutate it -> MISS; byte-identical rerun -> HIT; planted/poisoned objects ->
# detected, never linked. Behavioral assertions (built binaries are RUN and
# compared against current sources), so it stays red-capable against future
# mechanism regressions; `--prove-red` (run manually) forges a provenance
# manifest and requires the gate to catch it. ~2 min wall. CADENCE: run on
# every third_party/v change (alongside check-v-fork), before a release cut,
# and before widening -usecache to more steps — it proves the COMPILER, not
# the tree, so it is not in the default TEST_TARGETS ring. Audit + evidence:
# ledger/audit_2026_08_24_vcache_key_soundness.md.
# IN THE GATE MATRIX since #1337, and FIRST in TEST_TARGETS. The gate already
# existed and already went red on the invalidation class — `sound=10 red=6` on
# the worktree that filed #1337 — but nothing in the matrix ran it, so a stale
# cache surfaced as `address-baseline-gate` dying on an undeclared
# `string_runes` on a branch that adds no `.runes()` call anywhere. A
# prio:high landing was held for a full verification cycle to establish that a
# red gate was a toolchain artifact.
#
# Ordered first deliberately: the point is that a stale cache NAMES ITSELF
# before another step fails on a symbol that has nothing to do with the
# change under test. 81 s against a ~90-minute matrix.
#
# This is #1337 ask 2, taken at its second option ("or add
# check-vcache-soundness to the gate matrix so the real cause is named
# first"). The first option — give every `$(V) run` gate the
# CACHE_ESCAPE_PROBE reclassifier — was NOT taken, and the reason is that
# `VFLAGS_VCX` carries no `-usecache`, so a "cache-free re-run" of those gates
# would differ from the cached run in nothing and the classifier would print a
# verdict it had not earned.
# The build-failure classifier decides whether a failed `$(V) ... run` gate is
# worth a -no-skip-unused re-run (see SKIP_UNUSED_ESCAPE_PROBE). A classifier
# that silently stops matching disables the diagnosis while the gate looks
# unchanged — the vacuous-gate class check-serial-retry-rosters exists for —
# so its matcher is red-proofed from both ends over canned logs, including the
# verbatim \#1337 failure. Every alternative in the signature carries its own
# sample, so deleting one reds and adding one without a sample reds too.
# A cx program over canned logs (CXMACH-1): it compiles nothing and needs no build slot.
.PHONY: check-build-failure-classifier
check-build-failure-classifier:
	@$(TOOL_CX) --allow-all scripts/classify_v_build_failure.cx --self-test

.PHONY: check-vcache-soundness
# #1903: the gate proves the V COMPILER's cache and reads nothing of cx, so its SOUND verdict is
# remembered per set of inputs (compiler, fork vlib + diff, cc, OS, V's environment, the
# scripts; 12 h at most) by scripts/vcache_soundness_memo.cx. A red is never remembered.
# CX_VCACHE_MEMO=0 forces the proof.
check-vcache-soundness:
	@log=deps/cx-core-code/vcx/target/vcache-soundness.log; \
	$(TOOL_CX) --allow-all scripts/vcache_soundness_memo.cx check-vcache-soundness bash scripts/vcache_soundness_gate.sh > $$log 2>&1; rc=$$?; \
	grep -E '^PROBE|^vcache-soundness|: MEMO' $$log; \
	echo "full log: $$log; GATE-RC=$$rc"; exit $$rc

# ── check-vcache-soundness-selftest (#1675, RULED: RUN-1, AGENTS-1, CXF-8) ──
# Beside check-verification-budget-selftest's shape: the fixture that proves
# check-vcache-soundness's per-run WORK root holds under concurrency — two
# gates started together must both end SOUND and neither may collide.
.PHONY: check-vcache-soundness-selftest
check-vcache-soundness-selftest:
	@$(TOOL_CX) --allow-all scripts/vcache_soundness_memo_selftest.cx
	@$(TOOL_CX) --allow-all scripts/vcache_soundness_memo.cx check-vcache-soundness-selftest sh scripts/vcache_soundness_selftest.sh

# V6 — pre-commit lint rules over .cx files. Catches the retired
# v0.7.x syntax forms the v0.8.0 parser rejects, plus the
# cxl-version=/cx-eval-version= rename window deprecation.
check-lint-rules: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-lint-rules:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_lint_rules.cx

# V6 — install the .githooks/ scripts as repo-local git hooks
# (idempotent). Sets core.hooksPath rather than symlinking each
# hook individually so a new hook script lands without re-running
# the install target.
install-hooks:
	@git config core.hooksPath .githooks
	@echo "[install-hooks] git core.hooksPath set to .githooks"
	@ls -1 .githooks/ | sed 's/^/  - /'

# stdlib documentation freshness gate — CX-native (dog-food), run as
# `cx <file>`. Verifies the co-located [module-doc]/[fn-doc] in stdlib/*.cx:
# presence parity (every public [?def] has a [fn-doc] and vice-versa),
# purity agreement, and that every [fn-doc] example is backed verbatim by
# the module's conformance corpus (conformance/stdlib/<m>.cxd, run green by
# `make test-vcx-suite`). Nonzero exit on drift propagates through make.
# Module-set parity is owned by `make stdlib-catalog-gate`.
# Override the binary with CX_BIN=path (default deps/cx-core-code/vcx/target/cx).
.PHONY: guide-check
guide-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
guide-check: build-vcx
	@"$(CX_BIN)" --allow-all scripts/gen_guide/stdlib_docs_check.cx

## guide-render-gate  Run the guide GENERATOR itself and assert it produced the
##                  site. guide-check above grades the doc SOURCES under
##                  --allow-all; it says nothing about whether `make guide`
##                  still runs. #1412: it did not, for a day — the renderer
##                  gained a subprocess spawn at a893c5583 and the recipe's
##                  grants did not, so every `make guide` died on CXER0271
##                  while every gate stayed green, because the generator sat
##                  in no gate at all. tools/release-verify.sh has had a row
##                  since #989, but that runs at the TAG; a generator can be
##                  red for any number of commits before it.
##
## Renders the REAL docs/guide/ (gitignored, so no tree side effect and no
## DIRTY): guide_build.cx hardcodes its output root and takes no output-dir
## argument, and #1412 is not licence to add one. GUIDE_SKIP_CX_BUILD=1 is the
## other half of "no side effect": the build-vcx prerequisite has already put
## the prod binary in place, and without the skip the guide rule would drop a
## DEV binary at deps/cx-core-code/vcx/target/cx in the middle of a gate.
##
## Cost, measured at the #989 row: 27.3-27.8 s wall / 26.5 CPU-s, single
## process — absorbed under -j against a ~3 h gate.
.PHONY: guide-render-gate
## #1663: "written by THIS run" was an mtime test against a stamp touched just
## before the render, and macOS sh compares mtimes at one-second resolution, so
## a page the render wrote in the stamp's own second read as stale (measured:
## stamp and index.html both 15:10:45, a false red). The proof is now that the
## page did not exist before the render: both are removed first, and both must
## exist after it. No mtime comparison is left.
## #1418: the rendered site then passes theme_check.cx — style.css carries the
## light palette on :root and the dark one under both the prefers-color-scheme
## guard and :root[data-theme="dark"], every colour token in each, no colour
## literal outside a token; every sheet-bar page carries the theme toggle, the
## head script that applies a stored choice before paint, and the color-scheme
## meta. Its self-test runs first.
## The post-merge flow runs guide-render-gate, site-check and docs-check (via
## site-index-check) each as its own make (#1817), and each renders docs/guide/
## before it reads it: on 73a02bbd4 site-check's render removed index.html under
## this one. The docs-tree lock (scripts/tree_lock.cx) holds one render-and-read per checkout;
## the *-locked target is the body, run under the lock (re-entrant for the
## nested site-check -> guide-render-gate-locked path). The prerequisites stay on
## the outer target so the lock is never held across a build.
DOCS_TREE_LOCK = $(TOOL_CX) --allow-all $(CURDIR)/scripts/tree_lock.cx docs-tree "docs/guide/ and site/"
guide-render-gate: build-vcx
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory guide-render-gate-locked
.PHONY: guide-render-gate-locked
guide-render-gate-locked: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
guide-render-gate-locked:
	@rm -f docs/guide/index.html docs/guide/codec-xml.html
	@$(MAKE) --no-print-directory guide GUIDE_SKIP_CX_BUILD=1
	@for p in docs/guide/index.html docs/guide/codec-xml.html; do \
	  if [ ! -f "$$p" ]; then \
	    echo "guide-render-gate: FAILED — the render exited 0 but $$p does not exist; it was removed before the render, so this run did not write it"; exit 1; \
	  fi; \
	done
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/gen_guide/theme_check.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/gen_guide/theme_check.cx --pages docs/guide
	@echo "guide-render-gate OK — the generator rendered docs/guide/, index page and the synthesized codec-xml module page both written by THIS run; both palettes and every page's theme toggle read (#1418)"

# Directive + syntax reference drift gate — every code.md §4.1 registry
# directive has a [directive-doc], no orphans, and each example is backed
# verbatim by the conformance corpus (mirrors guide-check for the stdlib).
.PHONY: directive-docs-check
directive-docs-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
directive-docs-check: build-vcx
	@"$(CX_BIN)" --allow-all scripts/gen_guide/directive_docs_check.cx

# Playground example drift gate (#92) — every entry in
# scripts/gen_guide/playground/playground.examples.js must still run clean on
# the current binary, and the committed file must match a fresh render. The
# generator audits the *composed* form (input + the `[; … ]` note comment) with
# NO capability flags, mirroring the file:// wasm sandbox: a top-level parse/
# eval error fails the gate, an unbalanced bracket in a note (→ unterminated
# comment) fails the gate, and examples needing a wasm-unavailable capability
# carry runnable:false (exempt). --check verifies without rewriting the file.
#
# Since #1170 (RULED: 1170-a) it also gates the ANSWER, not just the run.
# Proving each entry RUNS is not enough: R-A1 retired the bare `[name …]`
# builtin call on 2026-08-25 and fourteen examples silently stopped computing
# what their note claims — `[concat "a" "b"]` builds a data element and echoes
# it, exit 0, gate green, for three release windows. The generator now records
# every audited answer in scripts/gen_guide/playground/examples.out.cxd and
# --check compares it, so a semantics change that retires an example's MEANING
# is a diff a human has to accept instead of a silence. The two claims are
# reported separately, because "the bundle is stale" and "an example computes
# something else" need different fixes.
.PHONY: verify-playground-examples
verify-playground-examples: build-vcx build-vcx-kit
	@deps/cx-core-code/vcx/target/cx --allow-read --allow-write --allow-subprocess --allow-env \
	  --allow-clock \
	  scripts/gen_guide/playground/gen_examples.cx --check
	@# #1170 §C4 (RULED: 1170-g) — the [expect] check must RED on a wrong
	@# expectation: the fixture corpus carries one right, one wrong and one
	@# absent [expect]; the lint-only run has to exit 1 naming the wrong one,
	@# or the check above is vacuous. Output captured; shown only on failure.
	@#
	@# RULED: CXF-2 (#1522) adds the [grants] pair, and it is asserted in both
	@# directions. 04 names grants and a WRONG expectation: §C4 must red on it
	@# too, so a granted child is graded like any other. 05 names the SAME
	@# grants and the RIGHT expectation, so it must NOT be named: it can only
	@# pass if the child really received `--allow-read --allow-write`, and a
	@# silently dropped [grants] field would make that program answer CXER0271
	@# and land 05 in this list. Green-05-beside-red-04 is the proof.
	@#
	@# #1620 adds the silent-failure pair, asserted by MESSAGE, not by key
	@# alone: the post-merge run on a3b6593e5 printed a FAIL row with nothing
	@# after the key. 06 exits 3 with both streams empty — its FAIL line must
	@# carry `exit 3` and `stderr empty`; 07 answers an err value against a
	@# success [expect] — its EXPECT line must carry the expectation and
	@# `exit 1`. And no row may reach the report as `FAIL with no message`.
	@#
	@# #1625: the run gets a FRESH TMPDIR and must leave it empty — the
	@# generator's per-run scratch dir is removed on every exit path (this run
	@# exits 1 through the lint verdict).
	@gtmp=$$(mktemp -d); \
	out=$$(TMPDIR="$$gtmp" deps/cx-core-code/vcx/target/cx --allow-read --allow-write --allow-subprocess --allow-env \
	  --allow-clock \
	  scripts/gen_guide/playground/gen_examples.cx --lint-only \
	  scripts/gen_guide/playground/tests/expect_red.cxd 2>&1); rc=$$?; \
	left=$$(ls -A "$$gtmp"); rm -rf "$$gtmp"; \
	if [ -n "$$left" ]; then \
	  echo "verify-playground-examples: gen_examples left its scratch behind under TMPDIR: $$left"; exit 1; fi; \
	if [ "$$rc" -ne 1 ] || ! printf '%s' "$$out" | grep -q 'EXPECT 02-expect-wrong'; then \
	  echo "verify-playground-examples: the [expect] check is VACUOUS (rc=$$rc; expected 1 naming 02-expect-wrong)"; \
	  printf '%s\n' "$$out" | tail -8; exit 1; fi; \
	if ! printf '%s' "$$out" | grep -q 'EXPECT 04-expect-wrong-under-grants'; then \
	  echo "verify-playground-examples: the [expect] check does not grade a GRANTED entry (expected it to name 04-expect-wrong-under-grants)"; \
	  printf '%s\n' "$$out" | tail -8; exit 1; fi; \
	if printf '%s' "$$out" | grep -q 'EXPECT 05-expect-right-under-grants'; then \
	  echo "verify-playground-examples: [grants] did not reach the audited child (05-expect-right-under-grants red; its program needs --allow-read --allow-write)"; \
	  printf '%s\n' "$$out" | tail -8; exit 1; fi; \
	l06=$$(printf '%s\n' "$$out" | grep 'FAIL  06-silent-nonzero-exit'); \
	if ! printf '%s' "$$l06" | grep -q 'exit 3' || ! printf '%s' "$$l06" | grep -q 'stderr empty'; then \
	  echo "verify-playground-examples: a silent non-zero exit is not reported WITH a message (expected a FAIL line for 06-silent-nonzero-exit carrying 'exit 3' and 'stderr empty'; got: '$$l06')"; \
	  printf '%s\n' "$$out" | tail -12; exit 1; fi; \
	l07=$$(printf '%s\n' "$$out" | grep 'EXPECT 07-err-answer-vs-expect'); \
	if ! printf '%s' "$$l07" | grep -q 'exit 1' || ! printf '%s' "$$l07" | grep -q "delivery accepted='true'"; then \
	  echo "verify-playground-examples: an err answer against an [expect] is not reported with the expectation and the exit code (expected an EXPECT line for 07-err-answer-vs-expect; got: '$$l07')"; \
	  printf '%s\n' "$$out" | tail -12; exit 1; fi; \
	if printf '%s' "$$out" | grep -q 'FAIL with no message'; then \
	  echo "verify-playground-examples: a FAIL row reached the report with an EMPTY message"; \
	  printf '%s\n' "$$out" | tail -12; exit 1; fi; \
	echo "verify-playground-examples: [expect] red-proof OK (fixture corpus reds exactly 02-expect-wrong and 04-expect-wrong-under-grants; 05 proves [grants] reaches the child; 06 and 07 are named with their exit codes and streams)"
	@# cx-private#2117 — the guide page "Interpreted and native" says a program is
	@# one source in two forms with the same answer in each, so every example the
	@# page shows is run in both: `cx prog.cx`, and `cx build --native` then the
	@# file it writes (scripts/gen_guide/forms_check.cx; the link kit is the
	@# prerequisite, and a missing kit fails the step, never skips it). First the
	@# planted page: one example that holds and three the step has to name, each
	@# for its own reason (the forms differ; the answer is not the recorded one;
	@# the native build compiled nothing) — a step that names another set, or
	@# none, is vacuous and stops here. Then the page itself.
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/forms_check.cx \
	  --page=scripts/gen_guide/forms_check_cases/page.cxd \
	  --suite-file=scripts/gen_guide/forms_check_cases/cases.cxd \
	  --expect-named=forms-planted-differs,forms-planted-wrong-output,forms-planted-no-def > /dev/null || { \
	  echo "verify-playground-examples: the two-forms check is VACUOUS (it did not name exactly the three planted cases of scripts/gen_guide/forms_check_cases/)"; exit 1; }
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/forms_check.cx
	@# cx-private#2122 — the guide page "SQL tools over a cx store" shows SQL
	@# statements and what a SQL tool prints for each, so every statement the page
	@# shows is run on the store repository's sample store and held to the table
	@# or the refusal the page prints (scripts/gen_guide/sql_tools_check.cx; a
	@# missing sample fails the step, never skips it). First the planted page:
	@# statements that hold and four the step has to name (a wrong cell; a refusal
	@# the store does not give; two refusals with the wrong message) — a step
	@# that names another set, or none, is vacuous and stops here. Then the page.
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/sql_tools_check.cx \
	  --page=scripts/gen_guide/sql_tools_check_cases/page.cxd \
	  --expect-named=q2,q3,q4,r2 > /dev/null || { \
	  echo "verify-playground-examples: the SQL tools check is VACUOUS (it did not name exactly the four planted statements of scripts/gen_guide/sql_tools_check_cases/page.cxd)"; exit 1; }
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/sql_tools_check.cx
	@# cx-private#2129 — the guide section "Write a library and share it" shows a
	@# library, the programs that load it by file path, by a pinned https address
	@# and as a signed package, and the commands that run each one interpreted and
	@# built, so every file is written and every command run as the page shows
	@# them, in page order, and held to the output the page prints
	@# (scripts/gen_guide/library_check.cx; a missing link kit fails the step,
	@# never skips it). First the planted page: two command blocks that hold and
	@# five the step has to name (another answer; a refused command; a refusal cx
	@# does not give; a hash that is not the file's; a native build that compiles
	@# nothing) — a step that names another set, or none, is vacuous and stops
	@# here. Then the page.
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/library_check.cx \
	  --page=scripts/gen_guide/library_check_cases/page.cxd \
	  --expect-named=c2,c3,c4,c6,c7 > /dev/null || { \
	  echo "verify-playground-examples: the library check is VACUOUS (it did not name exactly the five planted command blocks of scripts/gen_guide/library_check_cases/page.cxd)"; exit 1; }
	@deps/cx-core-code/vcx/target/cx --allow-all scripts/gen_guide/library_check.cx

# ── playground diagram validity gate (#992) ───────────────────────────────────
# Every diagram the playground can put on screen must PARSE:
#   example × {auto, instance} × {source, output} × {min, compact, full}
# checked against the very mermaid bundle the page loads — since #1007 that is
# the vendored scripts/gen_guide/playground/vendor/mermaid.min.js, not a CDN
# range and not the gate's own npm copy, so gate and page cannot pin different
# renderers. The emitters are reached where they really live — the `auto` graphs
# from the built wasm engine, the `instance` graphs from playground.js's own
# builder — so the gate cannot go green over a shipped file that has rotted.
#
# Opt-in, like `build-wasm`: it needs `make build-playground` to have produced
# dist/wasm/, plus one npm install for jsdom. Both preconditions FAIL
# LOUD (exit 2) rather than skipping, so this step can never report a vacuous
# pass. It is deliberately NOT in TEST_TARGETS — that step must not require
# emcc or a network fetch — and belongs with scripts/test_playground_smoke.cx as
# the playground release step.
.PHONY: test-playground-mermaid
# RULED: 1170-e / 1170-f. The step grades a bundle it BUILDS or PROVES FRESH,
# never one it finds: `wasm-fresh-gate` (#992) refuses an artifact older than
# vcx/ + stdlib/ + VERSION or whose cx_version() disagrees, so the bundle is
# rebuilt (`build-playground`: both wasm variants the freshness gate names,
# ~2 min) only when that gate says stale (in a gate that is every run; in a
# developer loop usually not), and the step REFUSES if it still reports stale
# or missing. Before this the gate read an untracked, gitignored dist/wasm —
# a two-week-stale bundle produced one false red and could have hidden a real
# one. In TEST_TARGETS since 1170-f, after #1349 landed every constant id.
test-playground-mermaid: wasm-bundle-fresh
	@node scripts/test_playground_mermaid.mjs

# ── playground NAVIGATION gate (#1380) ───────────────────────────────────────
# The shipped page in jsdom, no wasm: every picker option keeps its authored
# [NNN] number, the arrow keys step examples / subcategories FROM THE PICKER
# (where focus sits after a choice) and never from the editor, and the crumb
# names the number. Needs jsdom (scripts/playground-gate), nothing else.
.PHONY: test-playground-nav
test-playground-nav:
	@node scripts/test_playground_nav.mjs

# ── playground SEARCH step (RULED: PLAY-3, #1742) ─────────────────────────────
# The full-text search beside the picker must find, for "flow", "for" and
# "sequence" (the owner's own words), AT LEAST as many examples as a plain
# grep of the term over every offered example's own source text — the search
# also matches id, title, output and reading, so it can only ever find more.
# Needs jsdom (scripts/playground-gate), nothing else.
.PHONY: test-playground-search
test-playground-search:
	@node scripts/test_playground_search.mjs

# ── playground READINGS step (RULED: PLAY-3, amending PLAY-2; DOCS-51 §4) ────
# The picker the page serves files every example by WHAT IT IS — data or
# code — under reading.cx's rule over the example's own text; this step holds
# the projected file to that rule, refuses an example filed against its shape
# by name, prints the two counts and names every example the page cannot
# run with its reason. Red-proofed on PLAY-1's file (a [?match] over a literal
# beside a [doc] stub, filed under the old Query grouping).
.PHONY: test-playground-readings
test-playground-readings: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-playground-readings: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_guide/playground/readings_check.cx

# ── playground WASM TRAP sweep (#1374) ───────────────────────────────────────
# Every example evaluated in the shipped engine under node; a wasm TRAP
# (`table index is out of bounds` — what a V closure does when wasm32 calls
# it — memory out of bounds, unreachable) is a FAIL regardless of any
# wasm-unsupported marker. Refusals and the single-threaded bundle's aborts
# are counted, not failed: parity is test-playground-wasm-eval's (Chrome).
# Same bundle discipline as test-playground-mermaid: build or prove fresh.
.PHONY: test-playground-wasm-traps
test-playground-wasm-traps: wasm-bundle-fresh
	@node scripts/test_playground_wasm_traps.mjs

# ── site PHONE-WIDTH step (RULED: PLAY-3, #1740) ──────────────────────────────
# The landing, the guide home, the playground and three reference/repository
# pages, rendered in a real headless Chromium at 375x812 and 390x844
# (portrait): refuses page-level horizontal scroll, a main-column gutter
# under 16px, a sidebar/nav tap target under 44px, or running prose under
# 16px — a code block or table's own contained `overflow-x: auto` is not a
# page-level scroll and is not refused. Red-proofed against the pre-#1740
# tree: 4 of 5 non-playground pages scrolled horizontally (672-873px against
# a 375/390px viewport) and the header's own "About" link read 41x18px.
# In the serial tail after the storm (`test:`; SERIAL_TAIL in
# scripts/test_changed.sh; #1762): `site` removes and rewrites site/ and
# docs/guide/, which site-check and guide-render-gate rewrite in the storm.
.PHONY: test-site-phone-width
test-site-phone-width:
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory test-site-phone-width-locked

.PHONY: test-site-phone-width-locked
test-site-phone-width-locked: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-site-phone-width-locked: site
	@node scripts/test_site_phone_width.mjs

# ── playground wasm EVALUATION sweep (#1033) ──────────────────────────────────
# Every example in the corpus, evaluated in the engine A READER GETS, either
# produces the same value native cx produces for the same source under the same
# (zero) grants, or is explicitly marked wasm-unsupported in examples.cxd with a
# reason the page shows. A marker that is not justified — marked, but it works —
# is a FAILURE too, so the gate cannot be defeated by marking the corpus
# wholesale.
#
# WHY THIS IS NOT COVERED ELSEWHERE. verify-playground-examples replays the whole corpus
# through NATIVE cx; test-playground-mermaid checks that the DIAGRAMS parse (it
# calls evalCode for its `output` subject but swallows the result into a SKIP).
# So nothing evaluated the corpus in the shipped wasm engine, and 10 examples
# that the engine refuses outright shipped green through two release cuts.
#
# WHY IT DRIVES A BROWSER. Measured, not assumed: node cannot load the bundle
# the page loads. libcx-async/-pthreads are JSPI builds that abort under node,
# and node 22 exposes no JSPI under any flag — so a node harness must use
# libcx-sync, which DISAGREES with the reader's engine (18 refusals vs 10; it
# would have demanded false markers on 8 working examples). The gate asserts it
# got a JSPI bundle rather than quietly measuring the weaker one.
#
# Opt-in like build-wasm and the mermaid gate: it needs `make build-playground`
# to have staged dist/playground-preview/, plus a Chromium-family browser
# (CX_CHROME overrides). Both preconditions FAIL LOUD (exit 2) rather than
# skipping, so this step can never report a vacuous pass. Deliberately NOT in
# TEST_TARGETS — that step must not require emcc or a browser — and belongs with
# test-playground-mermaid and scripts/test_playground_smoke.cx as the playground
# release step. Every wait is bounded (WASM_EVAL_DEADLINE, default 900s); the
# server and browser are reaped on every exit path.
.PHONY: test-playground-wasm-eval
test-playground-wasm-eval:
	@node scripts/test_playground_wasm_eval.mjs

# ── playground TREE PANE gate (#1049) ─────────────────────────────────────────
# A pinned set of examples is loaded into the real page THROUGH THE PAGE'S OWN
# CONTROLS — the picker's `change`, the Detail select's `change`, the Source and
# Tree tabs — and the Tree it draws at each Detail rung is read back out of the
# DOM and compared with scripts/playground-gate/tree_expectations.json: row
# counts, chip counts, the exact `(+K more attrs)` note, the one-row value-leaf
# rule, directives spelled `?name`, and the click bridge round-tripped in both
# directions.
#
# WHY THIS IS NOT COVERED ELSEWHERE. NOTHING RENDERS THE TREE. The mermaid gate
# parses diagrams; the wasm-eval sweep evaluates the corpus; the smoke step
# checks assets. That is exactly how #1001's element branch — reading
# `node.attrs`/`node.items`, fields the cxlib.tree() contract does not carry —
# sat inert as dead code through the whole #992 quality package, with `Detail`
# having no observable effect on the Tree at any rung. #1001's own close-out
# (TD-7) recorded the gap as open rather than glossing it; this closes it.
#
# THE EXPECTATIONS ARE PINNED, NOT DERIVED, and unlike the wasm sweep that is
# forced: there is no second Tree renderer to derive truth from. They live in
# ONE reviewable fixture so a deliberate Tree change re-pins in one place with
# the diff visible (`node scripts/test_playground_tree.mjs --pin`). The raw-JSON
# -walk check is SHAPE-based rather than count-based on purpose — re-pinning the
# counts cannot make the #1001 defect shape pass.
#
# Opt-in like build-wasm and the other two playground gates: it needs `make
# build-playground` staged plus a Chromium-family browser (CX_CHROME overrides),
# and both preconditions FAIL LOUD (exit 2) rather than skipping, so this step
# can never report a vacuous pass. Deliberately NOT in TEST_TARGETS — that step
# must not require emcc or a browser — and belongs with test-playground-mermaid,
# test-playground-wasm-eval and scripts/test_playground_smoke.cx as the
# playground release step. Every wait is bounded (TREE_GATE_DEADLINE, default
# 600s); server and browser are reaped on every exit path.
.PHONY: test-playground-tree
test-playground-tree:
	@node scripts/test_playground_tree.mjs

# ── playground PRIMER gate (PLAY-1) ───────────────────────────────────────────
# The page as a reader gets it, in headless Chrome: the engine loads (the
# JSPI bundle, asserted), the page prints an answer on load, the picker is
# the primer's fixtures (playground.primer.js, byte for byte what the docroot
# serves), every primer example opened through the page's own controls
# answers what its fixture records — or is listed in primer_wasm.cxd with the
# reason, a listing the gate also grades — the readings are the page's own
# tabs (PLAY-3: data and code) and each shows its editors, an error prints as
# an [err …] value, and share-by-URL round-trips.
#
# PLAYGROUND_ROOT is the docroot it serves: `site` (the default) — cxhome.org
# as `make site` assembles it, the tree the Site workflow uploads and runs
# this step over — or docs/guide (rendered here first). Either docroot is
# rebuilt after the engine (wasm-bundle-fresh) so it serves the bundle just
# proved fresh; `make site` writes the same bytes again after the Site
# workflow's own docs flow assembled it. A TEST_TARGETS step since #1758 —
# PLAY-3 changed the readings, this reader of the page was missed, and only
# the Site workflow ran it, so cxhome.org's build went red with every local and
# post-merge run green; selected by scripts/test_changed.sh's row, and in the
# serial tail after the storm (`test:`; SERIAL_TAIL there) because it rewrites
# site/ and docs/guide/, which site-check and guide-render-gate rewrite in the
# storm. A Chromium-family browser is its precondition (exit 2 when absent —
# never a skip), as for test-site-phone-width. Every wait is bounded
# (PRIMER_GATE_DEADLINE, default 600 s).
#
# SITE_WASM_LISTING (#1758): a step that re-assembles site/ after the engine
# is built lists the tree it leaves with the engine REQUIRED — site-check's
# listing under CX_SITE_REQUIRE_WASM=1, the one the Site workflow's docs flow
# ran before this step re-assembled the tree it then uploads — so the
# uploaded site/ is never one the required-wasm listing did not see.
SITE_WASM_LISTING = CX_SITE_REQUIRE_WASM=1 "$(CURDIR)/deps/cx-core-code/vcx/target/cx" --allow-read --allow-write --allow-env scripts/gen_site/site_assemble.cx --check
PLAYGROUND_ROOT ?= site
.PHONY: test-playground-primer
test-playground-primer: build-vcx wasm-bundle-fresh
	@if [ "$(PLAYGROUND_ROOT)" = docs/guide ]; then $(MAKE) --no-print-directory guide GUIDE_SKIP_CX_BUILD=1; fi
	@if [ "$(PLAYGROUND_ROOT)" = site ]; then $(MAKE) --no-print-directory site GUIDE_SKIP_CX_BUILD=1 && $(SITE_WASM_LISTING); fi
	@CX_PLAYGROUND_ROOT="$(PLAYGROUND_ROOT)" node scripts/test_playground_primer.mjs

# ── landing RUN gate (HOME-1, RULED: DOCS-51 §4, PLAY-1's on-load rule) ────────
# The landing page as a reader gets it, in headless Chrome against the
# ASSEMBLED site (index.html lives at the site root, not under docs/guide):
# the engine loads (the JSPI bundle, asserted), the running example prints
# its answer on load without a click and the answer is the fixture's, the
# page's own bytes carry the recorded answer and the fixture line before any
# script runs (a browser without the engine is never blank), the sidebar is
# the guide's five groups with Home active, and the three doors and the four
# journey cards each name a file the site serves. Opt-in like the other
# browser gates (a Chromium-family browser is its precondition, exit 2 when
# absent — never a skip); not in TEST_TARGETS. Every wait is bounded
# (LANDING_GATE_DEADLINE, default 600 s).
.PHONY: test-landing-run
test-landing-run: build-vcx wasm-bundle-fresh
	@$(MAKE) --no-print-directory site GUIDE_SKIP_CX_BUILD=1
	@$(SITE_WASM_LISTING)
	@node scripts/test_landing_run.mjs

# stdlib catalog drift gate — verifies the single invariant
#   SPEC_SET == (BUNDLE_SET union DISPATCH_SET)
# i.e. every status=current [module-meta] in the spec pages
# registry/modules.cxd declares (both ring directories since #1427-a)
# is implemented (stdlib/*.cx bundle and/or a *_stdlib_builtin entry in
# deps/cx-core-code/vcx/code/stdlib_dispatch.v), and there are no orphan impls/bundles
# without a current spec. The gate is itself written in CX (dog-food) and
# run as `cx <file>`; its nonzero exit on drift propagates through make.
# Override the binary with CX_BIN=path (default deps/cx-core-code/vcx/target/cx).
# macOS artifact portability gate (#1102) — CX-native, run as `cx <file>`.
# Every SHIPPED Mach-O must load only from /usr/lib and /System, and every
# dylib must carry an @rpath install name. The shipped v0.17.0 artifacts
# carried an absolute /nix/store path from the BUILD MACHINE and died in
# dyld before main on anything else; scripts/portable_links.cx repairs that
# at link time, and this is what stops it coming back. SKIPs off macOS,
# where linking is by soname.
.PHONY: check-portable-links
check-portable-links: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-portable-links: build-vcx
	@"$(CX_BIN)" --allow-all scripts/check_portable_links.cx

# check-release-asset-links (#1670) — the staged-tarball sibling of
# check-portable-links above: that gate reads vcx/target/ (the build), this
# one reads whatever is currently staged under dist/public/ (the actual
# tarballs a `curl | sh` extracts), darwin AND linux. It is a normal
# TEST_TARGETS member so a plain `make check`/`make test-changed` always
# runs it — SKIPping cleanly when nothing is staged (the common case outside
# a release), and blocking for real inside the release flow's package act (R2.2)
# and scripts/release_profile_gate.cx (both call it directly; this target
# is the ad hoc / CI entry point onto the same script). See RESULTS.md
# _gate_evidence/pipeline_1670 for the red proof against v0.17.0's real
# darwin asset and the green proof against this tree's own staged build.
.PHONY: check-release-asset-links
check-release-asset-links: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-release-asset-links: build-vcx
	@"$(CX_BIN)" --allow-all scripts/release_asset_links_gate.cx

.PHONY: stdlib-catalog-gate
stdlib-catalog-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
stdlib-catalog-gate: build-vcx
	@"$(CX_BIN)" --allow-all scripts/stdlib_catalog_gate.cx

# ── ledger-index / ledger-index-check (#1438, RULED: CFG-1) ───────────────────
# Every commit subject ends `(RULED: <id>)` and `ledger/` is the decision store
# those ids point into, but nothing mapped an id to the page and heading that
# carry it — resolving one meant grepping 265 files. `ledger-index` regenerates
# `ledger/README.md` from the store; `ledger-index-check` is the drift step and
# fails when the committed index no longer matches the pages, the same shape as
# `docs-check`. Both need `--allow-write`: the generator writes the index, and
# `write-line` to a standard stream is itself a write capability.
.PHONY: ledger-index ledger-index-check
ledger-index: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ledger-index: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/ledger_index.cx

# `--check` is also the SUBJECT rule (#1447): every id-shaped token in a
# `(RULED: …)` clause on release/0.18 must resolve to a page, because a token
# with no decision behind it dresses a choice nobody took in the store's
# authority. Eleven did on 2026-09-19. `--allow-subprocess` is the `git log`
# that reads the subjects; `--allow-env` is CX_LEDGER_SUBJECTS_FILE, which is
# how the selftest plants subjects without a repository.
ledger-index-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ledger-index-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/ledger_index.cx --check
	@CX_BIN="$(CX_BIN)" $(TOOL_CX) --allow-all scripts/ledger_subject_ids_selftest.cx

# ── ledger-edit-map-check / ledger-edit-map-status (#1329, RULED: 1329-a,
# EDMAP-1) ────────────────────────────────────────────────────────────────────
# A decision's edit map is a ledger table headed exactly `| path | edit | state |`,
# each row `landed`, `pending` or `sequenced=<issue or decision id>` (1329-a).
# The check reads every one against the history of the repository that owns
# the path — this tree's, or a pinned repository's under deps/<repo>/ at its
# pin (EDMAP-1) — and fails a `landed` row with no commit touching the path
# whose subject cites the map's decision id, a path no repository owns, and an
# unknown state; `pending` and `sequenced=` rows are listed and never failed,
# except that `AT_CUT=1` (the release-process.md checklist row) refuses every
# `pending` one. The selftest runs HERE, the way ledger-index-check runs its
# own: it plants each verdict on a temporary front door with a full and a
# shallow pin, and mutates the real store with one uncited `landed` row.
# `--allow-subprocess` is git; `--allow-write` is `write-line` to a stream.
# `ledger-edit-map-status` lists the owed rows and verifies nothing.
.PHONY: ledger-edit-map-check ledger-edit-map-status
ledger-edit-map-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ledger-edit-map-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/ledger_edit_map_check.cx $(if $(AT_CUT),--at-cut)
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-all scripts/ledger_edit_map_check_selftest.cx

ledger-edit-map-status: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ledger-edit-map-status: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/ledger_edit_map_check.cx --status

# ── primer-platform / primer-platform-check (#1487, RULED: COMP-1) ────────────
# `cx primer` is the door an adopter's agent walks through before it writes a
# line, and its PLATFORM chapter is the material two specifications already
# own: the seam table and the closed set of composition patterns
# (spec/03-approved/platform/composition.md §1-§3) and the runtimes, the
# carrier rule and what changes across a boundary
# (spec/03-approved/platform/deployment-topology.md §1-§4). Transcribed by
# hand it would drift the first time either page moved, so it is PROJECTED:
# `primer-platform` regenerates docs-src/llm/primer-platform.chapter.md, which
# docs-src/llm/primer.md.tmpl carries as its `{{PLATFORM-CHAPTER}}`
# placeholder; `make docs` then folds it into docs/llm/primer.md and
# `make build-vcx` embeds that.
#
# `primer-platform-check` is the drift step, the same shape as
# `ledger-index-check` and `docs-check`: it re-projects in memory and fails
# when the committed chapter and the two pages disagree. A spec change under
# those sections lands with `make primer-platform && make docs` and the
# regenerated files in the same commit. Both need `--allow-write`:
# `write-line` to a standard stream is itself a write capability, and the
# check writes no file.
.PHONY: primer-platform primer-platform-check
primer-platform: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
primer-platform: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_docs/primer_platform.cx

primer-platform-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
primer-platform-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_docs/primer_platform.cx --check

# ── placement-gate (RULED: 1427-f, OL-15) ─────────────────────────────────────
# registry/modules.cxd is where a module's RING is DECLARED. This step refuses
# a tree where the spec's directory, the corpus's directory, the corpus's
# `ring=` header, or the directory of the V code disagrees with the row — and a
# spec or suite under the ring directories that no row claims. OL-15's "no more
# placement mistakes" is this check: the four places that used to state a
# placement by implication are now compared, on every run, against one that
# states it outright.
.PHONY: placement-gate
placement-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
placement-gate: build-vcx
	@"$(CX_BIN)" --allow-all scripts/placement_gate.cx --self-test
	@"$(CX_BIN)" --allow-all scripts/placement_gate.cx

# ── the repo allocation (#1589, #1591 item 4) ──────────────────────────────
# registry/repos.cxd assigns every tracked path to the repository it moves to
# under the approved multi-repo shape; the step refuses a tree where a tracked
# file has no home, a rule is dead or duplicated, a rule names an undeclared
# repo, a declared repo receives nothing, or a registry module would be torn
# across repos. Reads `git ls-files`, so it needs the exec grant.
repos-allocation-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
repos-allocation-gate: build-vcx
	@"$(CX_BIN)" --allow-all scripts/repos_allocation_gate.cx --self-test
	@"$(CX_BIN)" --allow-all scripts/repos_allocation_gate.cx

# ── the product import graph (RULED: RS-24, owner D28a) ──────────────────────
# vcx/platform splits into one V module per V product, and registry/repos.cxd
# declares, once, which repository compiles each module (`vmodule=`) and which
# repositories it builds on (`pins=`, the Pins column of the #1589 table). The
# step refuses an import under a product directory that runs against a pin, a
# cycle in the pins, a product directory with no repository row, a file
# allocated away from its product directory, and a vmodule that would shadow a
# vlib module. The self-test runs first and carries the planted violation the
# gate was red-proofed on (`import store` in a net file).
.PHONY: product-import-gate
product-import-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
product-import-gate: build-vcx
	@"$(CX_BIN)" --allow-all scripts/product_import_gate.cx --self-test
	@"$(CX_BIN)" --allow-all scripts/product_import_gate.cx

# ── the store→session dependency check (RULED: RS-6, #1591 item 8) ─────────
# RS-6 puts the store SERVER's authentication on the Ring-1 trust primitives
# (did/vc verify, the authz decision) and the daemon's own `[grants]`, so the
# store↔session cycle that would otherwise tear `cx-platform-store` and
# `cx-platform-identity` apart no longer exists. Both surfaces are `module
# platform` today, so no import contract can state the rule and
# `ring-import-gate` (which works on directories) cannot see it: this step
# states it at the file level, with the session symbol set DERIVED from
# stdlib_session.v and deny-by-default on anything session-shaped it does not
# know. The self-test runs first, the way placement-gate's does — a rule that
# has never been red is not a rule.
.PHONY: store-session-dep-gate
store-session-dep-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
store-session-dep-gate: build-vcx
	@"$(CX_BIN)" --allow-all scripts/store_session_dep_gate.cx --self-test
	@"$(CX_BIN)" --allow-all scripts/store_session_dep_gate.cx

# ── the repository dependency pins (#1591 item 10, RULED: RS-7) ────────────
# RS-7 rules the pin transport of the multi-repo shape: "a CX lock document
# plus a CX-written `cx deps sync` (shallow fetch at SHA into an ignored
# `deps/`, read by the V build via `-path`)". `deps.cxd` is the document,
# scripts/deps_sync.cx is the program, and
# spec/03-approved/process/repository-dependency-pins.md is the format.
#
# `deps-check` NEVER warns: a sha the remote no longer has, or a deps/
# checkout that is not at its pin, fails. #1589's Risks records why — the
# previous stale-copy arrangement in this project rotted within weeks because
# nothing failed when it did.
#
# NEITHER TARGET BUILDS `cx` FIRST, and that is not an optimisation. Since the
# first extraction (RULED: RS-12) a pinned repository carries a BUNDLED SOURCE
# the profile builds embed, so `build-vcx` needs `deps/` — and `deps-sync` is
# what makes `deps/`. A `deps-sync: build-vcx` edge is therefore a cycle, and
# it would fail in the one situation the target exists for: a tree that has not
# synced yet. So these two resolve a cx the way a COMPONENT repository's gate
# does (cx-tooling's tooling/repo-template/Makefile, `cx-present`): the one this tree built
# if it is there, otherwise the one on PATH, and a named refusal if there is
# neither. `cx deps sync` reads a document and runs `git`; any released cx can
# do it, and that is the bootstrap.
#
# WHERE IT LOOKS (#1643). A fresh worktree has no deps/cx-core-code/vcx/target/cx of its own, so
# every agent and developer worktree used to hit the refusal first and pass
# CX_BIN= by hand. It now looks where a developer already has one, in this
# order, and SAYS which it used: CX_BIN= when given; this tree's build; the MAIN
# checkout's build (the first row of `git worktree list`); a cx on PATH;
# ~/.local/bin/cx. The refusal stays for a box with none of them.
# scripts/deps_cx_selftest.cx (run by test-deps-pins) proves each place.
DEPS_CX_GIVEN := $(CX_BIN)
# DEPS_CX_MAIN is read ONCE per make run (:=), as the parent of the common .git directory: the
# same path as the first row of `git worktree list`, with no worktree list. That call walks every
# worktree (~100 s a call on box-2 with ~555 of them) and a recursive `=` re-ran it on every
# expansion (cx-private#2185).
DEPS_CX_MAIN := $(shell d="$$(git -C "$(CURDIR)" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && [ -n "$$d" ] && dirname "$$d")
DEPS_CX_FOUND = $(shell for c in "$(CURDIR)/deps/cx-core-code/vcx/target/cx" "$(DEPS_CX_MAIN)/vcx/target/cx" "$$(command -v cx 2>/dev/null)" "$(HOME)/.local/bin/cx"; do [ -n "$$c" ] && [ -x "$$c" ] && { echo "$$c"; break; }; done)
deps-sync deps-check deps-cx deps-present: CX_BIN ?= $(DEPS_CX_FOUND)

# TOOL_CX (CXMACH-1): the cx that runs this tree's tooling programs (scripts/*.cx) from a recipe
# that may run before build-vcx — the v-pin lock wraps the V compiler's own rebuild. CX_BIN when
# given, else the first executable of: this tree's build, the main checkout's build (its deps/), the
# main checkout's legacy vcx/target/cx, a cx on PATH, ~/.local/bin/cx. A released cx serves too
# (tree_lock.cx and v_pin_fresh.cx are checked on one).
TOOL_CX_FOUND = $(shell for c in "$(CURDIR)/deps/cx-core-code/vcx/target/cx" "$(DEPS_CX_MAIN)/deps/cx-core-code/vcx/target/cx" "$(DEPS_CX_MAIN)/vcx/target/cx" "$$(command -v cx 2>/dev/null)" "$(HOME)/.local/bin/cx"; do [ -n "$$c" ] && [ -x "$$c" ] && { echo "$$c"; break; }; done)
TOOL_CX = $(if $(CX_BIN),$(CX_BIN),$(if $(TOOL_CX_FOUND),$(TOOL_CX_FOUND),cx))

# VCX_TOOL_CX (CXMACH-1): the cx that runs cx-core-code's build helpers (scripts/check_archive_alignment.cx,
# scripts/portable_links.cx) through its vcx/Makefile cx_helper seam, passed down as TOOL_CX on every
# recursive call into the pin. portable_links repairs the artifact the build just linked IN PLACE, the
# cx binary among them, so the helper never runs as target/cx: VCX_TOOL_CX is a COPY of TOOL_CX taken
# when the recipe expands (vcx/target/tool-cx; a clonefile on APFS, renamed into place so a running
# copy keeps its inode). On a box with no cx at all it is the bootstrap cx vcx-bootstrap built
# (cx-private#2066), and empty only before that.
VCX_TOOL_COPY ?= $(CURDIR)/vcx/target/tool-cx
VCX_TOOL_CX = $(shell c="$$(command -v "$(TOOL_CX)" 2>/dev/null)"; { [ -n "$$c" ] && [ -x "$$c" ]; } || c="$(VCX_BOOT_CX)"; if [ -x "$$c" ]; then mkdir -p "$(dir $(VCX_TOOL_COPY))" && t="$(VCX_TOOL_COPY).$$$$" && { cp -c "$$c" "$$t" 2>/dev/null || cp "$$c" "$$t"; } && mv -f "$$t" "$(VCX_TOOL_COPY)" && echo "$(VCX_TOOL_COPY)"; fi)

.PHONY: deps-sync deps-check deps-cx
deps-cx:
	@if [ -n "$(DEPS_CX_GIVEN)" ] && [ -x "$(DEPS_CX_GIVEN)" ]; then echo "deps-sync: using $(DEPS_CX_GIVEN) (CX_BIN)" >&2; exit 0; fi; \
	if [ -z "$(DEPS_CX_GIVEN)" ] && [ -n "$(CX_BIN)" ] && [ -x "$(CX_BIN)" ]; then \
	  case "$(CX_BIN)" in \
	  "$(CURDIR)/deps/cx-core-code/vcx/target/cx") why="this tree's build" ;; \
	  "$(DEPS_CX_MAIN)/vcx/target/cx") why="the main checkout's build: git worktree list" ;; \
	  "$(HOME)/.local/bin/cx") why="~/.local/bin/cx" ;; \
	  *) why="cx on PATH" ;; \
	  esac; \
	  echo "deps-sync: using $(CX_BIN) ($$why)" >&2; exit 0; fi; \
	if [ -n "$(CX_BIN)" ]; then \
	  echo "deps-sync: CX_BIN=$(CX_BIN) is not an executable cx" >&2; exit 2; fi; \
	echo "deps-sync: no cx to run the pin transport with — none in this tree, the main checkout, on PATH or at ~/.local/bin/cx." >&2; \
	echo "  This tree cannot build one first: deps.cxd pins a repository whose bundled source the" >&2; \
	echo "  profile builds embed (registry/modules.cxd, repo=), so the build needs deps/ and deps/" >&2; \
	echo "  needs this. Install a released cx, or pass CX_BIN=<path to one>." >&2; \
	exit 2

DEPS_CX = $(if $(CX_BIN),$(CX_BIN),$(if $(wildcard $(CURDIR)/deps/cx-core-code/vcx/target/cx),$(CURDIR)/deps/cx-core-code/vcx/target/cx,cx))

# THE VERB (RULED: DEPSV-1, RS-7, K7c). `cx deps sync [--check] [--verbose]` is
# the program above as a verb of the binary: vcx/cmd/deps.v carries
# scripts/deps_sync.cx and scripts/deps_pins.cx embedded and runs them with the
# binary's own evaluator under the grants these targets gave the file
# (--allow-all), so the lines and the exit status are the file's and the file
# stays the one implementation. These targets are its thin callers.
#
# THE BOOTSTRAP STAYS HONEST. The cx these targets find is often not one this
# tree built — a released one, the main checkout's, a sibling's — and the verb
# is only in a cx built from a pin that carries its row. So DEPS_SYNC_RUN asks
# the cx first (`cx deps --help` exits 0 only where the verb exists; an older
# cx answers "unknown subcommand" or tries to read ./deps, non-zero either way)
# and, when it has no verb, runs this checkout's scripts/deps_sync.cx with the
# same flags and SAYS so on stderr — the same program, read from the disk
# instead of from the binary. A box with no cx at all seeds deps/ with
# scripts/deps_bootstrap.sh, builds, and syncs with the cx it built (#1673).
# The verb runs the program the binary was BUILT with: an edit to
# scripts/deps_sync.cx reaches `make deps-sync` at the next `make build-vcx`,
# as an edit to docs/llm/primer.md reaches `cx primer`; test-deps-pins grades
# the file itself, so a change is graded the day it is made.
DEPS_SYNC_RUN = if "$(DEPS_CX)" deps --help >/dev/null 2>&1; then "$(DEPS_CX)" deps sync $(1); else echo "deps-sync: $(DEPS_CX) has no \`cx deps\` verb (it predates DEPSV-1) -- running this checkout's scripts/deps_sync.cx, the program the verb embeds" >&2; "$(DEPS_CX)" --allow-all scripts/deps_sync.cx $(1); fi

# ── the V search path the pins produce (RULED: RS-7, RS-12) ─────────────────
# RS-7: pins are "read by the V build via `-path`". CX_DEPS_VPATH is the value
# `cx deps sync --vpath` prints for deps.cxd — deps/<repo>/vcx for every V
# repository row, in document order, then @vmodules|@vlib (spec §3.3) — with
# absolute roots, so a V compile started from any directory reads the same ones.
# A pin added to deps.cxd with a v-fork is on every V compile's path with
# nothing else edited. (This branch's cx-platform-net row is what resolves
# cxnet/transport from the pin; core-data's is what resolves cx/cli/fixtures.)
#
# IT IS DERIVED HERE WITHOUT A cx, by the same grep deps-present uses, because a
# `make clean` tree with its deps/ must still build with no cx present
# (scripts/reproduce_release.cx; deps-present's own rule): asking cx at parse
# time made the first build of a fresh tree need one. It is not a second
# reading of §3.3 that can drift: deps-present asks `cx deps sync --vpath`
# whenever a cx is there and refuses a tree where the two disagree.
#
# CX_V_SEARCH puts this tree's vcx/ FIRST, the pinned roots next and V's
# library last. That is the order V itself applies to a file under vcx/ (its
# v.mod folder is searched before any -path entry); spelling it out makes a
# compile of lang/v/ or tools/ resolve `import cx` exactly as vcx/cmd does. A
# module that has LEFT this tree is found in its pin; a stale, untracked copy
# left behind under vcx/ would win, and deps-present refuses that tree.
#
# CX_NATIVE_DEFINES — where the C archives module `cx` links are. vcx/cx/
# regex_re2.v used to reach them as @VMODROOT/target and
# @VMODROOT/../third_party/re2: THIS tree's layout. V resolves @VMODROOT
# from the nearest v.mod above the file and stops at a .git, so inside a pinned
# checkout it names nothing and V refuses the file (measured: "To use
# @VMODROOT, you need to have a v.mod file"). The module now spells both
# archives as $d() values whose defaults are @DIR-relative (its own
# repository's layout), and the build that made them says where they are:
# the same two files as before, vcx/Makefile's re2-shim and re2-static.
# Module `arrow`'s file-I/O build names its shim archive the same way
# (cx_arrow_shim_lib), read only when -d cx_arrow_files compiles that file.
#
# VFLAGS is how both reach every V compile this Makefile starts, including
# `v test`'s per-file compiles and the V programs scripts/ build: V reads it
# ahead of its own arguments.
CX_EMPTY :=
CX_SPACE := $(CX_EMPTY) $(CX_EMPTY)
CX_DEPS_V_REPOS := $(shell grep -oE '\[dep [^]]*v-fork=[0-9a-f]+' deps.cxd 2>/dev/null | grep -oE 'repo=[^] ]+' | sed 's/^repo=//')
export CX_DEPS_VPATH := $(subst $(CX_SPACE),|,$(strip $(foreach r,$(CX_DEPS_V_REPOS),$(CURDIR)/deps/$(r)/vcx) @vmodules @vlib))
export CX_V_SEARCH := $(CURDIR)/vcx|$(or $(CX_DEPS_VPATH),@vmodules|@vlib)
export CX_NATIVE_DEFINES := -d cx_re2_lib_dir=$(CURDIR)/deps/cx-core-code/vcx/target -d cx_re2_static=$(CURDIR)/third_party/re2/obj/libre2.a -d cx_arrow_shim_lib=$(CURDIR)/deps/cx-core-code/vcx/target/libcx_arrow_shim.a
export VFLAGS := -path "$(CX_V_SEARCH)" $(CX_NATIVE_DEFINES)

# CX_LIB_ENTRY (cx-core-code#72 step 3, RULED: STREAM-1) — the entry libcx and
# the wasm playground bundle build FROM: vcx/composed, which imports xap (the
# platform's V products) AND vcx/platform_sources (the package repositories'
# bundled stdlib sources, which this front door registers and `code` no longer
# embeds). Exported, so every `make -C deps/cx-core-code/vcx` (LIB_ENTRY) and
# every build_libcx_wasm.sh run below reads it.
export CX_LIB_ENTRY := $(CURDIR)/vcx/composed

# CX_GATES_CXD / CX_FRONT_DOOR_ROOT (K7a crossing 2a, RULED: D68a) —
# conformance/gates.cxd, scripts/*.cx, examples/, tooling/ and VERSION are all
# repo=cx; none of them travel with cx-core-code's pin. grader.v's
# gates_path() and profile_gate.v's load_gate_policy() each read the former
# through their own narrow env-var override (pre-existing convention); every
# cx-core-code V test reaching for one of the latter reads
# testenv.front_door_root(), which is CX_FRONT_DOOR_ROOT with an
# @VMODROOT-relative fallback that only ever resolved correctly while vcx/
# sat directly under this repository's own root (i.e. never once cx-core-code
# became its own checkout) — set both so every V test/runner compiled against
# the pin reaches this repository's real copies instead of a path under
# deps/cx-core-code/ that does not exist.
export CX_GATES_CXD := $(CURDIR)/conformance/gates.cxd
export CX_FRONT_DOOR_ROOT := $(CURDIR)

# BOTH END ON THE BUNDLED SOURCES (#1589 item 23): once the pins are fetched
# or verified, scripts/bundle_check.cx judges every bundled CX module against
# them — the table conformance/bundle_sources.cxd grades — and refuses a pinned
# checkout that does not carry the source its registry/modules.cxd row names
# (`missing-pinned-source`), a row naming a repository deps.cxd does not pin
# (`unpinned`), and a pinned source committed into this tree (`tracked-pin`).
#
# A SOURCE SNAPSHOT (https://github.com/cx-home/cx-private/issues/2131). The
# published tree carries each pinned repository's source under deps/<repo>/ as
# tracked files, named in deps/SNAPSHOT.cxd. Its reader has this one repository:
# there is nothing to fetch and no cx yet to fetch with. Both targets then
# verify the carried source against deps.cxd (sha, and the git tree the
# snapshot was cut with) with scripts/deps_snapshot_check.sh and fetch nothing;
# a carried source that is not the pinned one is still a refusal, never a
# warning. bundle_check.cx's `tracked-pin` refusal is the development tree's
# rule and is not asked of a snapshot, whose whole point is the carried pin.
ifneq ($(wildcard deps/SNAPSHOT.cxd),)
deps-sync deps-check:
	@sh scripts/deps_snapshot_check.sh deps.cxd deps
else
deps-sync: deps-cx
	@$(call DEPS_SYNC_RUN,)
	@"$(DEPS_CX)" --allow-all scripts/bundle_check.cx

deps-check: deps-cx
	@$(call DEPS_SYNC_RUN,--check)
	@"$(DEPS_CX)" --allow-all scripts/bundle_check.cx
endif

# ── test-bundle-sources — the bundled-source table's corpus ───────────────
# conformance/bundle_sources.cxd pins the two legal states and every refusal
# of scripts/bundle_sources.cx — the table scripts/bundle_check.cx applies to
# the real tree at the end of `deps-sync` and `deps-check`;
# scripts/check_bundle_sources_fixtures.cx grades it and runs its own comparator self-test first — #1591: "Every moved gate is
# red-proofed on a synthetic violation before its row moves."
#
# BOTH GRANTS ARE LOAD-BEARING, for the reason test-deps-pins below records:
# a denied write bound to an unused [?let] binding is dropped silently (#1608),
# so under --allow-read alone the grader prints nothing at all.
.PHONY: test-bundle-sources
test-bundle-sources: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-bundle-sources: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_bundle_sources_fixtures.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_bundle_sources_fixtures.cx
	@# cx-core-code#72 step 3: every cx-platform/* source answers from a
	@# registration (a product's init() or vcx/platform_sources), byte-for-byte.
	@$(V) -cc cc $(CX_GC) test vcx/tests/platform_sources_test.v

# ── test-docs-fragment — the per-repository documentation fragment ────────
# conformance/docs_fragment.cxd pins the contract a component repository's
# release meets when it publishes docs/llm/manifest-fragment.cxd, and the
# union's collision refusal (RULED: RS-9: "the closed [output] list of
# docs-src/llm/manifest.cxd becomes the union of per-repository doc
# manifests"). scripts/docs_fragment.cx is the contract;
# scripts/gen_docs/primer_build.cx runs the same functions over every fragment
# under deps/ when `make docs` regenerates. The grader runs its comparator
# self-test first. Both grants load-bearing, as for test-bundle-sources.
.PHONY: test-docs-fragment
test-docs-fragment: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-docs-fragment: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_docs_fragment_fixtures.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_docs_fragment_fixtures.cx

# ── test-deps-pins — the deps.cxd corpus ──────────────────────────────────
# conformance/deps_pins.cxd pins the wire form, its canonical bytes and every
# refusal the format names; scripts/check_deps_pins_fixtures.cx grades it, and
# runs its own comparator self-test first — #1591: "Every moved gate is
# red-proofed on a synthetic violation before its row moves."
#
# BOTH GRANTS ARE LOAD-BEARING. Writing to stdout needs --allow-write, and a
# denied write bound to an unused [?let] binding is DROPPED SILENTLY (#1608):
# under --allow-read alone this step graded 13 of 13 cases, exited 0, and
# printed nothing — a step that says nothing on a pass says nothing on a
# failure either. Measured on this branch, 2026-09-22.
# --allow-subprocess (#1617): the deps-02x cases are scenarios run against
# scripts/deps_sync.cx itself — git and the sync as subprocesses, over a
# throwaway remote under a temporary root the grader removes.
# The third line (#1643) is which cx `deps-sync` bootstraps with, on synthetic
# trees: scripts/deps_cx_selftest.cx runs this Makefile's `deps-cx` step under a
# cleared environment, one scenario per place a developer keeps a cx. Its own
# file, not a deps_pins.cxd case: it grades a Makefile step, not the document.
# The fourth (#1921) grades scripts/deps_sync.cx and scripts/deps_pins.cx on the
# cx DEPS_SYNC_RUN falls back to -- one with no `cx deps` verb, the 0.17 release
# (CX_OLD=<path>, or the release asset fetched once into ~/.cache/cx/release/,
# sha256-checked): the corpus with --with-cx that binary, and --vpath equal.
.PHONY: test-deps-pins
test-deps-pins: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-deps-pins: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_deps_pins_fixtures.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_deps_pins_fixtures.cx
	@"$(CX_BIN)" --allow-all scripts/deps_cx_selftest.cx
	@"$(CX_BIN)" --allow-all scripts/deps_old_cx_selftest.cx

# ── check-deps-bootstrap-token (SITE-1, ledger/rulings_2026_09_26_owner_decisions_l35_l39.md,
# RULED: SITE-1, D83a, RS-33) ─────────────────────────────────────────────
# scripts/deps_bootstrap.sh's CX_DEPS_TOKEN handling — the public Site
# workflow's fresh clone on GitHub's runner cannot fetch the private pinned
# component repositories over SSH the way box-2 does; a fine-grained token,
# set as the CX_DEPS_TOKEN Actions secret, is honoured through a git
# `insteadOf` rewrite when present, byte-identical to today when absent.
# scripts/deps_bootstrap_selftest.cx (its own `--selftest` case, precedent:
# check-public-history-replace/#1675) proves RED (unset — the reported bug's
# exact refusal) then GREEN (set — a different, authenticated-attempt
# refusal, the token in no captured line either way). Pure shell, no cx: the
# same AGENTS.md rule 6 exception deps_bootstrap.sh itself already carries
# (#1670) — fully offline and deterministic, so this step needs no build.
.PHONY: check-deps-bootstrap-token
check-deps-bootstrap-token:
	@sh scripts/deps_bootstrap.sh --selftest
	@sh scripts/deps_snapshot_check.sh --selftest

# ── test-migrate-namespace (RULED: RS-4, 1427-i) ─────────────────────────
# conformance/migrate_namespace.cxd pins `cx --migrate-namespace --retired`:
# the file each case's input becomes, the one line per rewritten site the
# run prints, and a second run that changes nothing and says so. The grader
# runs the binary running it, so the step grades the tool this tree builds.
# Its self-test runs first and must see a synthetic case FAIL that rewrites a
# retired name written as a word in a string, and one that leaves a raw
# block's import alone -- the two sites this corpus exists to tell apart.
# All three grants are load-bearing: it writes each case's temporary file and
# stdout, and runs the tool as a subprocess.
.PHONY: test-migrate-namespace
test-migrate-namespace: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-migrate-namespace: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_migrate_namespace_fixtures.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/check_migrate_namespace_fixtures.cx

# ── make union (#1591 item 10, RULED: RS-7) ───────────────────────────────
# The front door's union: SYNC THE PINS, THEN RUN THE SUITE — in that order and
# in one step, so a stale pin fails before a single test compiles rather than
# as a confusing failure an hour in. #1589's integration model: "`cx` is a
# migration path, not a gate. When any repo releases, `cx` tries the newest
# mutually green set; green ⇒ the pins advance; red ⇒ the pins stay and the
# finding lands on the repo that moved." This target is that attempt.
#
# It is NOT a TEST_TARGETS step and takes no selection-manifest row: it RUNS
# the union rather than being part of it. `make test` remains what a step
# roster grades.
#
# ITS MEANING IS UNCHANGED by #1589 item 23: `deps-sync` then `make test`, in
# that order. `deps-sync` now also judges the bundled CX sources against the
# pins it fetched (scripts/bundle_check.cx), so a pinned checkout missing the
# source a module row names fails here, before a single test compiles.
.PHONY: union
union: deps-sync
	@$(MAKE) test

# ── tools-export golden gate (stream 18, #690) ────────────────────────────────
# `cx tools export` over the M5 module must reproduce its golden byte-for-byte
# — the offline registration step pinned end-to-end (cx-platform/tools
# descriptors → cx-platform/mcp-server adapter → JSON emission). A projection
# change that moves these bytes is deliberate and regenerates the golden via
# the verb itself in the same commit.
#
# THE FIXTURE MOVED AND THE STEP DID NOT (RULED: RS-12, #1591 item 12). The
# module and its golden are cx-platform-agent's now; the VERB is this tree's
# (`vcx/cmd/tools_verb.v`), so the step runs it over the pinned checkout
# deps.cxd names, the test-sso-interop shape. It refuses with exit 2 and
# names `make deps-sync` when the checkout is absent — never a skip.
TOOLS_EXPORT_DIR := deps/cx-platform-agent/conformance/tools-export
.PHONY: tools-export-gate
tools-export-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
tools-export-gate: build-vcx
	@test -f $(TOOLS_EXPORT_DIR)/refund_order.cx || { \
	  echo "tools-export-gate: $(TOOLS_EXPORT_DIR)/ is not there — the fixture lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@out=$$("$(CX_BIN)" tools export $(TOOLS_EXPORT_DIR)/refund_order.cx) || { echo "tools-export-gate: the verb FAILED"; exit 1; }; \
	want=$$(cat $(TOOLS_EXPORT_DIR)/refund_order.tools.json); \
	if [ "$$out" != "$$want" ]; then \
	  echo "tools-export-gate: OUTPUT DIVERGES from $(TOOLS_EXPORT_DIR)/refund_order.tools.json"; \
	  echo "--- got:"; echo "$$out"; echo "--- want:"; echo "$$want"; \
	  exit 1; \
	fi; \
	echo "tools-export-gate OK — refund_order.tools.json reproduced byte-for-byte"

# Format-companion regeneration (#424) — the derived companions under
# examples/ (books.*, config.*, doc.md, comparisons/table_block.csv) are
# GENERATED from their .cx sources; regenerate them here so they cannot
# drift from what the live binary actually emits (gen-docs discipline:
# never hand-edit a companion). Run after any change to the sources or
# to a conversion path, then commit the results.
# Override the binary with CX_BIN=path (default deps/cx-core-code/vcx/target/cx).
#
# ── CONVERSION NOTES ─────────────────────────────────────────────────────
#   * books.json/books.xml use the explicit --from=cx conversion.
#     Since #443 the `--json FILE` shorthand no longer drops table rows,
#     but it renders the AST-JSON projection (the eval-render shape,
#     "table": {cols, rows}), NOT the semantic JSON image the companion
#     pins — so books.json stays on that conversion by design.
.PHONY: examples-regen
examples-regen: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
examples-regen:
	@test -x "$(CX_BIN)" || { echo "examples-regen: no cx binary at $(CX_BIN); run 'make build-vcx' or pass CX_BIN=/path/to/cx"; exit 1; }
	@echo "==> regenerating examples/ format companions with $(CX_BIN)"
	"$(CX_BIN)" --json examples/config.cx > examples/config.json
	"$(CX_BIN)" --yaml examples/config.cx > examples/config.yaml
	"$(CX_BIN)" --toml examples/config.cx > examples/config.toml
	"$(CX_BIN)" --xml  examples/config.cx > examples/config.xml
	"$(CX_BIN)" --yaml examples/books.cx  > examples/books.yaml
	"$(CX_BIN)" --toml examples/books.cx  > examples/books.toml
	"$(CX_BIN)" --from=cx --to=json examples/books.cx > examples/books.json
	"$(CX_BIN)" --from=cx --to=xml  examples/books.cx > examples/books.xml
	"$(CX_BIN)" --md   examples/doc.cx    > examples/doc.md
	"$(CX_BIN)" --csv  examples/comparisons/table_block.cx > examples/comparisons/table_block.csv
	@echo "==> done; review with 'git diff examples/' and commit"

# V7 — bench harness JSON runner. Drives bench-streaming and emits
# a stable JSON shape consumable by scripts/compare_bench.cx.
bench-json: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
bench-json:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-clock --allow-env scripts/run_bench_json.cx

# V7 — bench regression comparison. Pass BASELINE= and CURRENT= as
# paths to JSON files produced by bench-json. Default threshold is
# 30%; pass STRICT=1 for the 10% threshold.
bench-compare: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
bench-compare:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/compare_bench.cx \
	  $(or $(BASELINE),bench/baseline.json) \
	  $(or $(CURRENT),bench/current.json) \
	  $(if $(STRICT),--strict,)

# #1249 (RULED: 1249-Q1a) — the perf RATCHET the release cut runs after the
# gate: measure (bench-json → bench/current.json) and compare against the
# committed floor (bench/baseline.json) at the STRICT 10% threshold. Red
# aborts the cut like a red gate; on green tag_release.cx promotes
# bench/current.json to bench/baseline.json in the bump commit, so every cut
# re-pins the floor to its own measurement. Wall-clock and machine-bound, so
# NOT a TEST_TARGETS member — a decision instrument the cut invokes.
#
# #1450 — the ISOLATION guard. Holding the runner is not enough: it serialises
# what goes through it, not the box. With `.build-slot-impl` HELD and six
# pre-merge pipelines compiling beside it, `tooling.fmt_8k_ms` read 1902.1 ms
# against a hot 1304 and four unrelated rows regressed 36-457 %
# (impl/cx-A-1433 run 4, 2026-09-14). Both halves answer the load now:
# run_bench_json.cx REFUSES TO MEASURE over CX_BENCH_MAX_LOAD (default 8 on this
# 12-core box) and records the load either side of the run in the artifact, and
# compare_bench.cx REFUSES TO JUDGE a current reading taken over that bound.
# Both refusals exit 3, which is neither a pass nor a regression — and
# scripts/tag_release.cx WAITS for the box rather than aborting a cut on one.
.PHONY: perf-ratchet
perf-ratchet: build-vcx
	@"$(CURDIR)/deps/cx-core-code/vcx/target/cx" --allow-read --allow-write --allow-subprocess --allow-clock --allow-env scripts/run_bench_json.cx -o bench/current.json
	@$(MAKE) bench-compare STRICT=1 CX_BIN=$(CURDIR)/deps/cx-core-code/vcx/target/cx

# #1884 (the owner's rule of 2026-10-08: performance never at the cost of
# memory) — the PAIRED step. This tree's bench rows against a recorded
# artifact of the head it lands on (PERF_HEAD=, written by `make perf-record`
# on the head), every key judged on its own at the strict 10 %, so a time row
# that improved never excuses its peak-RSS twin that grew. It measures with
# --memory-under-load: on a box over the #1450 load bound the time rows are
# refused and the peak-RSS / arena rows — which the load cannot move — are
# still judged; compare_bench's exit 3 (time unjudged, memory clean) passes,
# exit 1 (a row regressed) fails. Wall-clock and machine-bound, so NOT a
# TEST_TARGETS member: the landing gate and the loop call it (patch on #1884).
# The head's record lives in the checkout's vcx/target: the loop promotes its
# tick's rows after a GREEN verdict (`make perf-promote`), so the next tick —
# or a landing gate pointed at the loop checkout's file — judges against the
# last green head. With no record yet, perf-pair records and judges nothing — except under
# PERF_HEAD_REQUIRED=1 (a merge's gate: the box-1 OFFLOAD cell seeds its base's rows), where that is a
# FAILED check (RULING (DISPATCHER, DECIDE-1) 02:31 ET 12-12: a check that judged nothing is hollow).
PERF_HEAD ?= vcx/target/bench-head.json
PERF_OUT  ?= vcx/target/bench-pair.json
# LOOPBIN-1 = (a) (owner 10-14): the pair measures the SHIPPED binary — the PGO build
# (build-vcx-pgo, #1928) — built into its own target directory so the -O2 cx every other
# step uses is never relinked under them. Its training record (pgo_train's line and
# build-pgo's "built with the profile") lands in this step's log.
PERF_PGO_TARGET := target/perf-pgo
PERF_CX := $(CURDIR)/deps/cx-core-code/vcx/$(PERF_PGO_TARGET)/cx
.PHONY: perf-record perf-pair perf-promote build-vcx-perf
build-vcx-perf: check-gate-lock deps-present v-pin-fresh
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx TARGET=$(PERF_PGO_TARGET) build-pgo
	@echo "perf-record: the pair measures $(PERF_CX) ($$("$(PERF_CX)" --version | head -1), profile-guided)"
# cx-private#2004 (owner 2026-10-21, (b)): the fmt peak row's judged twin reads the plain -O2 cx
# (build-vcx's), whose peak does not move with the PGO build's layout; the PGO reading is recorded.
perf-record: build-vcx-perf build-vcx
	@mkdir -p $(dir $(PERF_OUT))
	@"$(PERF_CX)" --allow-read --allow-write --allow-subprocess --allow-clock --allow-env scripts/run_bench_json.cx --memory-under-load --plain-cx $(CURDIR)/deps/cx-core-code/vcx/target/cx -o $(PERF_OUT)
perf-pair: perf-record
	@if [ ! -f "$(PERF_HEAD)" ]; then if [ "$(PERF_HEAD_REQUIRED)" = 1 ]; then echo "perf-pair: FAILED — no head record at $(PERF_HEAD): nothing judged (a merge's perf-pair judges against its base's rows; RULING (DISPATCHER, DECIDE-1) 02:31 ET 12-12, QUAL-1)"; exit 1; fi; echo "perf-pair: no head record at $(PERF_HEAD) — this tree's rows recorded in $(PERF_OUT), nothing judged (make perf-promote seeds it)"; exit 0; fi; \
	  "$(PERF_CX)" --allow-read --allow-write --allow-env scripts/compare_bench.cx $(PERF_HEAD) $(PERF_OUT) --strict; \
	  rc=$$?; if [ $$rc -eq 3 ]; then echo "perf-pair: memory rows judged clean; time rows unjudged on a loaded box (#1450)"; exit 0; fi; exit $$rc
perf-promote:
	@[ -f "$(PERF_OUT)" ] || { echo "perf-promote: no $(PERF_OUT) (run make perf-pair first)"; exit 1; }
	@cp "$(PERF_OUT)" "$(PERF_HEAD)" && echo "perf-promote: $(PERF_OUT) is the head record $(PERF_HEAD)"

# cx-private#1915: the post-merge verdict seeds and promotes the head record on a GREEN perf-pair
# STEP, not only on an all-green tick, which had never happened, so perf-pair judged nothing. The
# fixture plants a checkout and runs the verdict act the loop runs (flows/private-acts.cx).
.PHONY: check-perf-settle-selftest
check-perf-settle-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-perf-settle-selftest:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env --allow-clock scripts/perf_settle_selftest.cx > /dev/null
	@echo "check-perf-settle-selftest OK — a green perf-pair step seeds or promotes the head record on any tick; a red one or none keeps it (cx-private#1915)"

# Documentation hygiene — every relative markdown link resolves.
# Source markdown lives in docs-src/ (docs/ is the GENERATED HTML guide /
# Pages site, which has no .md files — pointing the check there made the
# target exit 2 on an empty target list). Coverage includes EVERY published
# root doc (the #426 audit found ROADMAP/SECURITY/CONTRIBUTING rotting
# precisely because only docs-src/ + README were gated) and the approved
# spec tree (#499/#503 found spec/03-approved/ links rotting invisibly
# because the gate never looked there).
verify-doc-links:
	@# A TEST_TARGETS row since INT-11 (#1475), so the step has to be
	@# SELF-SUFFICIENT: it must not need a docs build to have happened first.
	@# The .cxd sources under docs-src/ render into docs/guide/, and the checker
	@# resolves their relative links from THAT directory — which is generated and
	@# gitignored. In a fresh worktree it does not exist, and all 194 of those
	@# links read as broken for that reason alone (measured on this branch: the
	@# step failed before this line, 230 passed / 0 failed after it). The
	@# directory's EXISTENCE is the whole dependency; nothing here reads what a
	@# docs build would put in it.
	@mkdir -p docs/guide
	@tools/verify-doc-links.sh docs-src/
	@tools/verify-doc-links.sh spec/03-approved/
	@tools/verify-doc-links.sh README.md CONTRIBUTING.md ROADMAP.md \
	  SECURITY.md CODE_OF_CONDUCT.md CHANGELOG.md RELEASE_NOTES_v*.md \
	  AGENTS.md $(wildcard CLAUDE.md)
	@# CLAUDE.md is cx-private's (RULED: D82a): the public cx the same filter
	@# makes from this tree does not carry it, and the checker refuses a named
	@# file that is absent, so it is checked where it exists.
	@# docs/llm/ (#938) is the GENERATED LLM layer. It is expected to carry
	@# ZERO relative links: it is served from the published SITE ROOT, where a
	@# repo-relative path resolves to nothing. So this row's job is to stay at
	@# "0 failed" as the layer grows — the moment a template starts emitting
	@# `](…)` paths, they have to resolve in the checkout too.
	@tools/verify-doc-links.sh docs/llm/
	@# The reference connectors (RULED: 1430-f; reference/connectors/README.md
	@# §5.1 item 3): the design document and the packages' docs, read from the
	@# cx-platform-connector pin's tree (RS-12), where their relative links
	@# resolve against that repository's own layout. A fresh worktree has no
	@# deps/ until `make deps-sync`; the checker then exited 2 on a usage line
	@# naming nothing, so the row says what to run first (cx-private#2126
	@# item 5).
	@if [ ! -d deps/cx-platform-connector/reference ]; then \
	  echo "verify-doc-links: deps/cx-platform-connector/reference/ is absent -- this tree has no pinned checkouts yet; run \`make deps-sync\` first, then this step again" >&2; \
	  exit 1; \
	fi
	@tools/verify-doc-links.sh deps/cx-platform-connector/reference/

# Pre-tag version-string consistency. VERSION (the repo-root file) is the
# single source of truth; scripts/check_version_consistency.cx verifies every
# stamped manifest + derived code surface against it. An explicit
# VERSION=X.Y.Z arg additionally asserts the file holds the version you
# intend to release (catches "forgot to run scripts/bump_version.cx").
bump-version-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
bump-version-check: build-vcx
	@if [ -n "$(VERSION)" ] && [ "$(VERSION)" != "$$(cat VERSION)" ]; then \
	  echo "bump-version-check: VERSION file holds $$(cat VERSION), expected $(VERSION) — run $(TOOL_CX) --allow-all scripts/bump_version.cx $(VERSION)"; \
	  exit 1; \
	fi
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_version_consistency.cx

# RULED: PGL-1 (#741) — the R2.2 BLOCKING per-profile install gate, runnable
# WITHOUT a cut. It used to live only inside release.sh phase 2, in the arm
# that --dry-run skips, so its first execution was always the real cut.
.PHONY: release-profile-gate
release-profile-gate:
	@$(TOOL_CX) --allow-all scripts/release_profile_gate.cx

# Full pre-tag check — runs everything in the release process + §0.5.
# Defaults to the VERSION file (single source of truth).
release-verify:
	@tools/release-verify.sh $(or $(VERSION),$(shell cat VERSION))

# ── Test ───────────────────────────────────────────────────────────────────────

# Test fan-out — the C-ABI conformance harness plus every native gate.
# Listed once so `test` and `test-no-parallel` stay in sync.
# The four active bindings (V / Python / Go / Rust, per backlog
# d-2026-05-22-03) LEFT cx-private WHOLE as cx-home/cx-binding-{v,python,go,rust}
# (RULED: RS-12, RS-8; #1591 item K3): `test-v`, `test-python`, `test-go`,
# `test-rust` and `test-binding-api-parity` retired from this list with them —
# cx does not pin any binding, so nothing here can drive one any more. See
# RESULTS.md's LETTER for what (if anything) now covers per-binding testing.
# The six archived bindings (TypeScript / Java / Kotlin / C# / Ruby / Swift)
# moved to lang/_archived/ in v0.8.0 and were never wired into `test`.
TEST_TARGETS := check-contract-revision docs-voice-check docs-vocabulary-check nav-shape-check ring-svg-check check-no-ai-attribution check-no-fallback close-check-selftest precut-selftest check-fresh-box-build check-public-history-replace check-vcache-soundness check-vcache-soundness-selftest check-build-failure-classifier test-vcx-timing check-conformance-coverage check-shim-archives abi-c-test check-v-fork check-portable-links check-release-asset-links check-serial-retry-rosters check-fixture-shard-manifest check-consolidation-manifests check-bare-head-calls test-vcx-suite test-vcx-code test-vcx-cmd test-vcx-cx test-vcx-conform test-vcx-columnar check-prod-build check-no-legacy-try check-pipefail-pipes check-exec-redirect check-exit-status-probe check-build-slot check-bench-isolation check-no-infix-range check-no-cxl-token listener-bind-gate check-no-consumer-terms secrets-scan check-version-consistency check-effect-alignment check-null-absence-conflation check-docs-tier1-guardrail check-no-adr-citations check-no-stub-impl check-completions-drift check-editor-surface-parity guide-check guide-snippets-check guide-render-gate site-check directive-docs-check verify-doc-blocks verify-doc-links verify-examples verify-playground-examples docs-check primer-platform-check ring-import-gate gates-manifest-gate advisory-audit property-gate spec-invariant-gate ring-tag-gate cxer-registry-gate diagnostics-census-check spec-freeze-gate test-extraction-gate abi-gc-gate libcx-abi-gate test-profile-gate check-code-spec-consistency check-code-fixtures reader-parity stdlib-catalog-gate placement-gate repos-allocation-gate product-import-gate test-deps-pins check-deps-bootstrap-token test-bundle-sources test-docs-fragment test-migrate-namespace store-session-dep-gate flow-vocabulary-gate flow-dogfood-gate docs-flow-gate release-flow-gate test-flow-umbrella address-baseline-gate tools-export-gate test-code-diagram test-playground-mermaid test-playground-nav test-playground-search test-playground-readings test-oriel test-agent-real test-connector-real test-xap-umbrella test-fabric-umbrella test-mail-real test-net-real test-web-component-offline bench-code-pattern-compile test-db-real test-sso-interop test-xpath-parity-cx corpus-audit repr-guard repr-guard-selftest check-inmodule-test-roster check-build-input-roster check-sync-cmd-split check-gitconfig-home check-v-pin-fresh check-selection-manifest fmt-sweep-gate test-playground-wasm-traps test-site-phone-width test-playground-primer site-live-check site-links-selftest issue-label-gate conformance-suites ledger-index-check ledger-edit-map-check check-profile-gate-selection check-verification-budget check-verification-budget-selftest check-perf-settle-selftest premerge-record premerge-gate-selftest check-premerge-gate-manifest check-storm-keep-going check-verification-timings check-bench-runners-compile check-flow-doc-lines perf-pair test-vcx-sanitize unfaithful-check cost-shapes-train cost-shapes-train-selftest

# PRIVMK-1: the private flow targets add themselves to TEST_TARGETS from
# flows/private-targets.cxd (RULING LANG-1-FLOWS: it replaced flows/private.mk).
# That file is absent from the public tree, and the `ifneq` is what lets each
# tree grade exactly what it carries: this block names no target, it reads the
# rows (name, test=true, needs= — one row per line) and runs each target
# through flows/private-make.cx. It comes after the `:=` above so that its
# `+=` extends the list, and before any rule whose prerequisites expand
# TEST_TARGETS (test-no-parallel).
PRIVATE_TARGETS_CXD := flows/private-targets.cxd
ifneq ($(wildcard $(PRIVATE_TARGETS_CXD)),)
PRIVATE_TARGETS := $(shell sed -n "s/^ *\[target name='\([^']*\)'.*/\1/p" $(PRIVATE_TARGETS_CXD))
TEST_TARGETS += $(shell sed -n "s/^ *\[target name='\([^']*\)' test=true .*/\1/p" $(PRIVATE_TARGETS_CXD))
$(foreach t,$(PRIVATE_TARGETS),$(eval $(t): $(shell sed -n "s/^ *\[target name='$(t)' test=[a-z]* needs='\([^']*\)'.*/\1/p" $(PRIVATE_TARGETS_CXD))))
# the cx that runs flows/private-make.cx: the tree's build once it exists (a
# target's needs= built it), else the one on PATH
PRIVATE_CX = $(firstword $(wildcard $(CURDIR)/deps/cx-core-code/vcx/target/cx) cx)
PRIVATE_VARS := CX_BIN CI_FLOW_ENV EVIDENCE OWN N MERGE_RUN_STATE DIAGRAM_DIR DIAGRAM_FLAGS RECORD RUNNER_LABEL RUNNER_PLIST_SRC \
  RUNNER_RENDER_CX RUNNER_AGENTS_DIR RUNNER_PLIST_OUT RUNNER_CX RUNNER_SLOT RUNNER_CHECKOUT ALONE_FILE ALONE_SHARDS ALONE_LOGDIR \
  V CX_GC CX_ENGINES CX_CACHE HOME CURDIR
.PHONY: $(PRIVATE_TARGETS)
$(PRIVATE_TARGETS):
	@"$(PRIVATE_CX)" --allow-read --allow-write --allow-subprocess --allow-env --allow-clock flows/private-make.cx run $@ \
	  $(foreach v,$(PRIVATE_VARS),'$(v)=$($(v))')
endif

# ── test-changed (#700, ruled 1a 2026-08-09) — the step-input skip manifest ──
# THE DEVELOPMENT-LOOP ENTRY POINT. Runs only the TEST_TARGETS steps whose
# declared input globs intersect BASE..HEAD (+worktree). Deny-by-default: a
# step without a manifest row in scripts/test_changed.sh ALWAYS runs. The full
# `make test` union stays MANDATORY at wave/phase exits — this target never
# substitutes for an exit gate.
#
# BASE defaults to HEAD, i.e. "what I have not committed yet" — the loop a
# developer is actually in, and a ref that always resolves. Widen the window
# explicitly when the work is already committed:
#   make test-changed BASE=origin/release/0.17     # the whole branch's change set
#   make test-changed BASE=HEAD~3
# `make test-changed-dry` prints the SKIP/RUN decision and executes nothing.
# (#700 wave 1, 2026-08-24: BASE had no default, so the entry point AGENTS.md
# documents exited 2 with a usage message unless the caller already knew to
# pass BASE=.)
BASE ?= HEAD
.PHONY: test-changed
test-changed:
	@$(MAKE) deps-sync
	@bash scripts/test_changed.sh $(BASE)

.PHONY: test-changed-dry
test-changed-dry:
	@bash scripts/test_changed.sh $(BASE) --dry-run

# ── -prod strictness gate (#338) — shipped artifacts build with -prod
# (`build-vcx`), which enforces strict map-index checks (`or {}` required on
# sum-type / pointer-carrying map values) that the dev builds tolerate. This
# runs the V checker (no codegen, ~2s) over deps/cx-core-code/vcx/code/ with the `lib` -prod
# flags, wired into TEST_TARGETS so a -prod-only break surfaces on every
# `make test` (the release gate) instead of sitting dark until a cut.
.PHONY: check-prod-build
check-prod-build:
	@$(MAKE) -s -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx check-prod

# ── NO-LEGACY-TRY gate (SAP C3c) — the retired [?try]/[catch]/[on-error]
# surfaces must not reappear in conformance/ + docs-src/ + examples/ + lang/.
# Token-aware, not a raw grep ([?try-send]/[?try-receive] + the CSV dialect
# [on-error "…"] option + the retirement-pinning negatives are allowlisted).
.PHONY: check-no-legacy-try
# ── SIGPIPE-PIPE gate (RULED: SPG-1, #916) — `external cmd | grep -q P`
# inside a pipefail script fires FALSE failures: grep -q exits on the first
# match, the producer takes SIGPIPE (141), pipefail promotes it. Two
# instances existed before this gate, one of them inside the BLOCKING R2.2
# release gate, where it aborted a cut on a good artifact (PGL-1a). Landed
# green with ZERO annotated exceptions; that is the standard to hold.
.PHONY: check-pipefail-pipes
check-pipefail-pipes:
	@$(TOOL_CX) --allow-read --allow-env scripts/pipefail_pipe_gate.cx

# ── check-exec-redirect (#1542) ───────────────────────────────────────────────
# A bare `exec` carrying only redirections applies them to the SHELL, for the
# rest of the script — `$(JS_CLOSE)` was written that way, so every recipe line
# that opened with it ran with stderr at /dev/null and every diagnostic after it
# was lost, including the whole `SHELL='sh -x'` trace of `test-vcx-suite`. That
# is why #1520's nested `make test` could be reproduced for months and never
# read. Same family as check-pipefail-pipes: a timing-free, grep-able hazard
# whose damage is silence.
.PHONY: check-exec-redirect
check-exec-redirect:
	@$(TOOL_CX) --allow-read scripts/exec_redirect_gate.cx

# ── check-exit-status-probe (#1570) ──────────────────────────────────────────
# Third of the same family, and the quietest of the three: an exit status read
# out of an inner shell that `devbox run` wraps answers 0 for a program that
# exited non-zero. On 2026-09-18 that cost a wrong prio:high issue (#1569,
# withdrawn) in which [$$env:exit N] looked broken and a dozen TEST_TARGETS
# gates looked vacuous — both were fine. A pipeline script that captures the
# status in its OWN file is sound and the gate says so; only the ad-hoc probe
# is refused. The selftest runs beside it because a deny-on-match gate's own
# failure mode is matching nothing (#1542's note).
.PHONY: check-exit-status-probe
check-exit-status-probe:
	@$(TOOL_CX) --allow-read --allow-env scripts/exit_status_probe_gate.cx
	@$(TOOL_CX) --allow-all scripts/exit_status_probe_selftest.cx $(TOOL_CX)

# ── check-build-slot (#1749) ─────────────────────────────────────────────────
# The shared slot, .build-slot-impl, is taken only in a gap of the post-merge
# loop, and the wait for that gap is the CALLER's, before the slot is taken —
# a waiter inside the slot-held command deadlocked the loop's run on
# dfc9f12f9 for 95 minutes (2026-10-01). scripts/build_slot.cx refuses, exit 2,
# on the shared slot while the loop's last RUN line is RUN-START and for a
# shell reading the loop's log; the selftest proves it on planted logs and
# slots under a temp root, never the main checkout's, so the step grades the
# script whatever the live loop is doing.
.PHONY: check-build-slot
check-build-slot: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-build-slot: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/build_slot_selftest.cx

# ── check-gate-extra-steps / check-backend-equality (owner GATE-PG (a) + DIVERGE-1, 2026-10-18;
# RULED: GATEPG-1) ──────────────────────────────────────────────────────────────
# scripts/gate_extra_steps.cx BASE names the steps a landing gate adds by ruling: the four playground
# and site steps whenever the diff touches the wasm32 backend, the playground or docs-src, and
# check-backend-equality whenever it touches a backend (STREAMS/bin/landing_gate.cx runs them after
# its parallel set). check-gate-extra-steps is that selection's selftest on planted diffs.
# check-backend-equality is the walker == compiled == native check: the ten bench/game programs of
# cx-core-code, each answer byte-identical across the walker, the compiled backend, the native backend
# in process and the `cx build --native` image (the kit: build-vcx-kit) — scripts/backend_equality.cx.
.PHONY: check-gate-extra-steps check-backend-equality
check-gate-extra-steps: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-gate-extra-steps: build-vcx
	@"$(CX_BIN)" --allow-all scripts/gate_extra_steps_selftest.cx

check-backend-equality: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-backend-equality: build-vcx build-vcx-kit
	@"$(CX_BIN)" --allow-all scripts/backend_equality.cx "$(CX_BIN)"

# ── check-bench-isolation (#1450) ────────────────────────────────────────────
# `perf-ratchet` itself is wall-clock and machine-bound and is deliberately NOT
# a TEST_TARGETS member. Its ISOLATION GUARD is neither: it plants artifacts
# under mktemp and reads two exit codes, so it is held here like any other step.
# Without it the guard is a sentence in a recipe comment — the same argument
# VCOST-1 makes about a written bound.
.PHONY: check-bench-isolation
check-bench-isolation: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-bench-isolation:
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-all scripts/bench_isolation_selftest.cx

check-no-legacy-try: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-legacy-try:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_legacy_try.cx

# ── NO-INFIX-RANGE gate (generator-family reshape, C-gen-1) — the retired
# infix range operators `to`/`by` must not reappear in conformance/ + docs-src/
# + examples/ + lang/. Ranges are the prefix builtin [$range lo hi step?].
# Token-aware, not a raw grep (English to/by prose, to=/by= named args, and the
# colon slice-stride [a:b:s] are not matched; the negatives are allowlisted).
.PHONY: check-no-infix-range
check-no-infix-range: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-infix-range:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_infix_range.cx

# ── NO-CXL-TOKEN gate — the retired language name `CXL` must not reappear
# in conformance/ + docs-src/ + examples/ + scripts/ + tooling/ + top-level
# project prose. Token-aware, not a raw grep (live identifiers cxlib / cxl: /
# CXLS / CXLib are not matched; _archive*/_archived/_gate_evidence excluded).
# (Formerly mis-named `check-no-stale-version` — it never checked versions;
# version-number drift is now caught by check-version-consistency below.)
.PHONY: check-no-cxl-token
check-no-cxl-token: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-cxl-token:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_cxl_token.cx

# ── listener-bind-gate (cx-private issue 1784; RULED: CXF-1, FIX-1) — every
# listener a test binds is loopback: a V test file of this tree or of a pinned
# repository (`*_test.v`, and every file under a vcx/tests/ directory), a CX
# program under a pinned vcx/tests/, or a flow document that binds the empty
# host, 0.0.0.0 or [::] is refused by file and line, because macOS's
# application firewall asks the owner about every rebuilt cx that listens off
# loopback. A line that needs every interface carries the marker
# `listener-bind: every interface — <why>`. The --self-test over a planted
# table runs first, so the step cannot pass by matching nothing.
.PHONY: listener-bind-gate
listener-bind-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
listener-bind-gate:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/listener_bind_gate.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/listener_bind_gate.cx

# ── NO-CONSUMER-TERMS gate — downstream-consumer identity (names, products,
# business-domain vocabulary) must never appear in tracked content: the public
# release repos are CUT from this one, so anything here flows into them. The
# denylist lives in the script; extend it the day a new consumer engagement
# begins. Standing owner ruling 2026-07-24: all artifacts speak CX-generic
# workload language (users / tracked entities / events / deployments).
.PHONY: check-no-consumer-terms
check-no-consumer-terms:
	@$(TOOL_CX) --allow-read --allow-write --allow-subprocess --allow-env scripts/check_no_consumer_terms.cx

# ── SECRETS-SCAN gate (K13, RULED: D59a, RS-28, CXF-1) — the other
# public-flip precondition beside check-no-consumer-terms above: a component
# repository flips public at the v0.18.0 cut only after its own scan for
# private-key blocks, cloud/VCS/chat API tokens, key files and non-empty env
# files finds nothing unallowlisted. --self-test is fixture-first and wired
# in; scripts/secrets_scan_allow.cxd allowlists a known fixture by its exact
# content fingerprint, never by path.
#
# TRACKED FILES ONLY by default, deliberately: this target runs on every
# TEST_TARGETS selection, and --history walks every blob reachable from
# main — MEASURED on this tree's own ~40k-blob history and on
# cx-core-code's ~8k, minutes per run, growing without bound as history
# grows. A per-commit gate that gets slower forever is wrong. `--history` is
# still the tool's own flag, for the deep one-time audit a repository's
# public-flip actually needs (K13 ran it directly against each frozen
# clone, not through this target) — `make secrets-scan-history` below runs
# it against THIS tree when someone deliberately wants that.
.PHONY: secrets-scan
secrets-scan: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
secrets-scan:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/secrets_scan.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/secrets_scan.cx --root .

.PHONY: secrets-scan-history
secrets-scan-history: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
secrets-scan-history:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/secrets_scan.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/secrets_scan.cx --root . --history

# ── VERSION-CONSISTENCY gate — the repo-root VERSION file is the single source
# of truth for the release version. Every static manifest must equal it and the
# code surfaces (cabi.v/main.v) must DERIVE it from the build define. Catches the
# drift that previously went unnoticed (cx.pc.in at 0.6.1, C-ABI at 0.8.0 while
# the CLI said 0.10.0). Re-stamp with scripts/bump_version.cx.
.PHONY: check-version-consistency
check-version-consistency: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-version-consistency: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_version_consistency.cx

# ── check-null-absence-conflation gate (SAP C1 / spec/03-approved/core/code.md §9.1.2.1
# rule (b)) — the no-conflation guard: no builtin returns `null` to mean
# "absent." An optional read signals "nothing here" via the absence channel
# (the empty sequence `()`), never `null`. Token-aware: it flags the
# `[returns [or T null]]` declared-optional-return shape in the stdlib def
# surface (spec/03-approved/{stdlib,platform}/*.md + the vcx/code bundle sources); unit-null
# `[returns null]` and param-position `[or T null]` are deliberately not
# flagged. Permanent gate, not migration-only.
.PHONY: check-null-absence-conflation
check-null-absence-conflation: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-null-absence-conflation:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_null_absence_conflation.cx

# ── ALIGNMENT gate (SAP C2 / spec/03-approved/core/code.md §6.5.1) — the one-way
# capability-alignment invariant: (1) every capability-gated effect point is
# reached only through an `impure` builtin (gated ⇒ impure, by construction in
# builtin_purity_table); (2) every impure-without-capability builtin is in the
# closed, enumerated exception table. NOT symmetric. The V test owns both
# directions + drift canaries (process- prefix, env- minus pure prims, io
# read/write/open). Runs as part of `test-vcx` too; this dedicated target is
# the named gate.
# (#700: effect_alignment_test.v consolidated into the eval_semantics
# umbrella — the named target retargets to the umbrella like its siblings;
# cx-private#1917 folded eval_semantics into code_units_umbrella_test.v.)
.PHONY: check-effect-alignment
check-effect-alignment: build-vcx
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) test deps/cx-core-code/vcx/tests/code_units_umbrella_test.v

# ── check-code-spec-consistency (#707 item 4 / code.md §11.4.1 gates 1-3 +
# the clean-room no-impl-anchor / no-dangling-decision checks). The tool
# existed since v0.7.6 but was wired into NEITHER the Makefile NOR CI — its
# gate 3 (registry↔grammar [127e] parity) had been silently dead since the
# formal-files move and nobody noticed. Repaired + wired at I2. Gate 1 runs
# on the code.md bounded-freedom register (BF-* ids), not a blanket token ban.
.PHONY: check-code-spec-consistency
check-code-spec-consistency: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-code-spec-consistency: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_code_spec_consistency.cx > /dev/null && echo "check-code-spec-consistency OK — gates 1-3 + no-impl-anchor + no-dangling-decision green (run the script directly for the JSON report)"

# ── flow-vocabulary-gate (#1323) — the REFUSAL PROSE gate that was missing.
# check-code-spec-consistency compares signatures and stdlib-catalog-gate
# compares catalog rows; neither reads a refusal's REASON. So vocabulary
# round 2 (RULED: WF-18 … WF-26) landed in flow.md §2.3 ahead of its
# implementation and three shipped refusals in stdlib/flow.cx went on
# reciting rules the spec had withdrawn ON THE SAME BRANCH, while five more
# admitted tokens fell through to the generic unknown-attribute sweep naming
# no landing at all — and nothing was red. This is that red: it reads §2.3's
# word table and the module's four refusal/pending tables and holds (A) no
# word §2.3 ADMITS is refused from the register by a row that never cited
# the ruling admitting it, (B) no admitted word the module does not yet
# implement refuses in silence, (C) every pending refusal names its landing
# (cites its WF- ruling and says "not yet implemented" — the shape the W3
# performer-axis refusal already uses). It also fails when its own inputs
# do not parse, so it cannot go green over nothing.
#
# THE GATE MOVED AND THE STEP DID NOT (RULED: RS-12, #1591 item 15). The
# program, flow.md and stdlib/flow.cx are cx-platform-flow's; the step runs the
# program out of the pinned checkout deps.cxd names, from that checkout's root
# (it reads `spec/03-approved/platform/flow.md` and `stdlib/flow.cx` relative
# to where it runs), under THIS tree's binary. It stays here because the
# repository's own `make check` is lint plus `cx corpus`, and the pair it
# holds together is exactly the pair a pin bump moves.
.PHONY: flow-vocabulary-gate
flow-vocabulary-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
flow-vocabulary-gate: build-vcx
	@test -f deps/cx-platform-flow/scripts/flow_vocabulary_gate.cx || { \
	  echo "flow-vocabulary-gate: deps/cx-platform-flow/ is not there — the gate lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@cd deps/cx-platform-flow && "$(CX_BIN)" --allow-read --allow-write scripts/flow_vocabulary_gate.cx

# ── flow-dogfood-gate (#1265, ladder rung 1) — the DOGFOOD FLOW documents.
# `flow.md` §4.16 makes three flows ABOUT THIS REPOSITORY the campaign's
# first users, and rung 1's exit is that they run on `cx flow run`. A flow
# document that lives in the tree and is graded by nothing is the liability
# AGENTS.md rule 2 names: it rots the moment a word of the vocabulary moves,
# and the corpus fixtures cannot catch it because they embed their documents
# inline. This gate reads the REAL documents in flows/ through THIS TREE's
# binary — `cx flow validate` and `cx flow simulate` as subprocesses — and
# holds four properties per document: it validates against its own --env with
# the construct count named here; every simulated path reaches the terminal
# status the table names (green, --build=no, and a RED STEP that is
# `:incomplete` rather than `:compensated`, because the toolchain build is the
# pivot); the `map` fans out over the address the document computes from the
# record; and every *.flow.cx in flows/ is covered by a row, over a non-empty
# case list — so it cannot go green over nothing. It does NOT `cx flow run`
# with real acts: those acts are `make build-vcx` and `make <step>`, and
# running them inside `make test` would nest make in the matrix and hand a
# second make the jobserver. In TEST_TARGETS.
#
# THE DOCUMENTS MOVED AND THE STEP DID NOT (RULED: RS-12, RS-20, #1591 item
# 15). flows/ and the gate program are cx-platform-flow's; the two verbs the
# gate drives them through — `cx flow validate` and `cx flow simulate` — are
# the local profile RS-20 kept in THIS repository. So the step runs the
# program out of the pinned checkout, from its root, and CX_BIN is what
# crosses: the program's own discovery looks for `deps/cx-core-code/vcx/target/cx` under where
# it runs, which in the checkout is nothing, and it must grade this tree's
# binary rather than find another.
.PHONY: flow-dogfood-gate
flow-dogfood-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
flow-dogfood-gate: build-vcx
	@test -f deps/cx-platform-flow/scripts/flow_dogfood_gate.cx || { \
	  echo "flow-dogfood-gate: deps/cx-platform-flow/ is not there — the gate lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@cd deps/cx-platform-flow && CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/flow_dogfood_gate.cx

# ── check-flow-doc-lines (#1688, RULED: CXF-8) ───────────────────────────────
# Every `cx flow validate …` / `cx flow simulate …` line a flow document, env
# program or simulated-results file DOCUMENTS in its comments — this tree's
# flows/ and docs-src/flow/, and the pinned cx-platform-flow's flows/ — runs AS
# WRITTEN from the repository root that owns it, and answers its verb's own
# value. The dogfood gate above runs its OWN argv beside the header, so the
# header's validate line sat refused CXER0271 (no --allow-read) with every
# gate green: an example no fixture backs (AGENTS.md rule 2). `cx flow run`
# lines are not run here — they perform real acts; the run surface is graded
# by cx-platform-flow's real/flow_cli.cx (test-flow-umbrella).
.PHONY: check-flow-doc-lines
check-flow-doc-lines: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-flow-doc-lines: build-vcx
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/check_flow_doc_lines_selftest.cx
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/check_flow_doc_lines.cx

# ── test-flow-umbrella — cx-platform-flow's real-process programs, out of the pin
# deps/cx-core-code/vcx/tests/flow_umbrella_test.v was one file of test-vcx-suite's directory
# until the extraction (RULED: RS-12, #1591 item 15) allocated it to
# cx-platform-flow, and the owner's D54c split it by subject (RULED: RS-31):
# what grades the PACKAGE — eight real `cx` processes advancing one journaled
# run, a run resuming between two invocations, the resolver a real `--env`
# scan builds, a `cx flow serve` runner that boots, binds, ticks and is
# delivered to over HTTP — is the repository's own CX programs, which a released
# cx runs alone; the `cx flow` command line's own shape (--help, usage exits,
# the stdout/stderr split, the CLI's defaults) stays here, a section of
# deps/cx-core-code/vcx/tests/cli_umbrella_test.v. What this step grades is still THIS tree's
# binary: each program runs from the checkout's root with CX_BIN naming
# deps/cx-core-code/vcx/target/cx, which it starts for every process. The program names are the
# contract, so a program the checkout lacks refuses with exit 2 naming
# `make deps-sync` — a skip and a pass would be the same line. Real sockets
# (the serve and host programs bind 18700..19499): the shared runner's step. The
# host program is the one-law gate's host arm (RULED: XAP-1a, XAP-1b, WF-28b):
# a deployment host and `cx flow serve` over two journals, byte-identical.
# One case needs a SECOND binary: `fleet` refuses CXER4964 in a build
# without the `live` pack (cx-platform-flow flow.md §4.12a), which only a
# build without the platform group can show — the cli PROFILE, named to the
# programs as CX_NOLIVE_BIN, which is why the step builds the profile matrix
# (guarded: a current artifact is not relinked, #1449). The cross-company
# program is both halves of a delegated step on two deployment hosts across a
# real socket (RULED: XCO-3, XCO-4, XCO-5): a did:web domain over TLS, an
# XSP-AUTH attach, a handle-held identity key.
FLOW_REAL_PROGS := racing_advancers.cx flow_cli.cx flow_serve.cx flow_host.cx flow_xco.cx
.PHONY: test-flow-umbrella
test-flow-umbrella: build-vcx build-profiles-dev
	@for t in $(FLOW_REAL_PROGS); do \
	  test -f deps/cx-platform-flow/real/$$t || { \
	    echo "test-flow-umbrella: deps/cx-platform-flow/real/$$t is not there — the programs live in the pinned repository (RULED: RS-12, RS-31); run \`make deps-sync\`" >&2; \
	    exit 2; }; \
	done
	@cd deps/cx-platform-flow && st=0; \
	for t in $(FLOW_REAL_PROGS); do \
	  CX_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/cx" CX_NOLIVE_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/profiles/cli/cx" "$(CURDIR)/deps/cx-core-code/vcx/target/cx" --allow-all real/$$t || st=1; \
	done; exit $$st

# ── check-code-fixtures (gate 4; repaired + wired by the #805 gate-truth
# batch — it was RED and in no step, so no stream gate ever ran it). The
# corpus/spec agreement gate over conformance/code.cxd: id-category
# registry, directive registry (§4.1) with retired/PI/intentional-unknown
# discipline, and ENFORCED spec-error-code coverage (every CXER code
# cited, verified covered cross-suite, or pinned to its filed issue —
# #808 rows are the visible debt).
# CX gate (#922, RULED: PYE-5): reads the corpus through THIS TREE's cx
# binary ([$cx:parse]) — the gate exercises the reader it guards. The
# former LIBCX_LIB_DIR pin is obsolete (nothing dlopens cxlib any more);
# the build-vcx dep remains the #902 rule — the shipped artifact is the
# only honest subject for a gate.
.PHONY: check-code-fixtures
check-code-fixtures: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-code-fixtures: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_code_fixtures.cx > /dev/null && echo "check-code-fixtures OK — 1000+ fixtures: ids/directives/error-code coverage green (run the script directly for the JSON report)"

# ── check-docs-tier1-guardrail gate (SAP C6 / SAP §0.1) — the learnability
# guardrail: the canonical guide's beginner sections (quickstart §0 + intro §1)
# show Tier 1 ONLY, and fp.md / the words "monad"/"functor"/"typeclass" never
# appear in beginner material. Makes §0.1's reviewer rule a permanent gate so
# the entry surface cannot silently drift into advanced theory. Token-aware
# (whole-word advanced terms); a deferring mention ("no monads required") is
# allowlistable. Tier 2/3 sections (concepts §9, libraries §16) are out of
# scope by design — they carry the opt-in/advanced markers.
.PHONY: check-docs-tier1-guardrail
check-docs-tier1-guardrail: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-docs-tier1-guardrail:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_docs_tier1_guardrail.cx

# ── NO-ADR-CITATION gate — the spec (spec/core/*.md) is the only source of
# truth. Decision records are archived (under the guarded decisions dir) and
# MUST NOT be cited from the live tree; such a citation pins live code/docs to
# a non-authoritative record and corrupts the single-source model. The gate is
# token-aware; the gate script + the SAP audit report are allowlisted.
.PHONY: check-no-adr-citations
check-no-adr-citations: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-adr-citations:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_adr_citations.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_adr_citations.cx

# ── COMPOSITION-SEAMS step (RULED: COMP-1) — the platform's composition is
# stated once, in spec/03-approved/platform/composition.md, and this step is
# that page's §4 executed: it refuses a specification sentence naming a
# dependency the page's §2.2 marks REFUSED (connector -> flow and sync -> flow,
# CK-6; audit -> store; connector -> sched and sync -> sched, the cadence
# refusals). It reads every *.md under the two ring trees, derives a file's
# owning module from its path stem, and skips a line that STATES a refusal —
# the specifications say "never depends on flow" in exactly those words, and a
# check that read that as a violation would be turned off within a week.
#
# A TEST_TARGETS row on the INT-11 pattern: the step is SELF-SUFFICIENT — it
# reads the tracked specification tree and nothing a build or a documentation
# render would have produced. The self-test runs first, so a detector that
# stopped detecting fails before the scan reports clean.
# RETIRED from TEST_TARGETS (RULED: RS-12, RS-8, RS-7, RS-20; #1591 item K3):
# scripts/check_composition_seams.cx and the composition.md/deployment-topology.md
# pages it scans left with cx-platform-xap's extraction. The check is that
# repository's own gate to carry, against its own tree, not a target this
# Makefile can still run.
#
# .PHONY: check-composition-seams
# check-composition-seams: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
# check-composition-seams:
# 	@"$(CX_BIN)" --allow-read --allow-write scripts/check_composition_seams.cx --self-test
# 	@"$(CX_BIN)" --allow-read --allow-write scripts/check_composition_seams.cx

# ── NO-STUB-IMPL gate (global no-stub rule) — the stdlib impl bundle
# (deps/cx-core-code/vcx/code/*.v) must contain no fake-success stub: an effectful prim returning
# a deterministic synthetic success value instead of performing the real effect
# (the failure mode that shipped the http client / net layer as placeholders and
# sailed through the gate because fixtures asserted the fake shape). Flags the
# fake-success confession phrases only; honest fail-closed errors
# (mk_err(... not yet implemented / unsupported ...)) are NOT flagged — refusing
# an effect is correct, faking it is the bug. A new effect must be real + carry a
# behavioral (real socket/process/file) test, or fail closed.
.PHONY: check-no-stub-impl
check-no-stub-impl: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-stub-impl:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_no_stub_impl.cx

# ── ZERO-AI-ATTRIBUTION gate (RULED: RS-33) — the owner's rule: no AI
# attribution anywhere in any repository, ever. Scans every commit message of
# BASE..HEAD (BASE defaults to origin/release/0.18) and every tracked text
# file for a Co-Authored-By-Claude trailer, the anthropic.com noreply
# address, a "Generated with" credit line, and the robot-face "Generated"
# line. The self-test (a scratch repo with one attributed commit and one
# attributed file) runs first, so a detector that stopped detecting fails
# before the scan ever reports clean.
# check-no-fallback: the 37 cx pivots corpus queries (bench/pivots/h2o + bench/pivots/tpch, the
# like-for-like cells' queries) under CX_NATIVE=0 CX_STRICT_FALLBACK=1 — any query whose
# comprehension falls back to the walker refuses ('cx: fell back: <shape> at <line>:<col>', exit
# 3) and is listed. Inputs: TPC-H SF 0.01 + H2O-shaped CSVs from duckdb into a temporary
# directory (duckdb on PATH, never a skip). --self-test first: a cx that does not
# honor the flag fails here instead of listing nothing. A red here that is a known open item is
# read like the premerge rows: the merge run lists it; pivots-seat owns turning it green.
.PHONY: check-no-fallback
check-no-fallback: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-fallback:
	@"$(CX_BIN)" --allow-all scripts/check_no_fallback.cx --self-test --cx "$(CX_BIN)"
	@"$(CX_BIN)" --allow-all scripts/check_no_fallback.cx --cx "$(CX_BIN)"

# close-check ISSUE=<repo#n>: no close without it (PRECUT-1.txt). The issue's report-card rows
# (evidence= naming it, or its text naming a match id) must be met, interpreted reads
# compiler-off, and carry provenance (cx-sha kit box command runs ref-version) — or, until Thu
# 11-19 09:20 ET (the 48-h rule of the 09:20 ET 11-17 ruling), a cell log the issue cites.
# Prints 'close-check: <repo#n> OK' (rc 0), else names each refused row (rc 2).
# close-check-selftest grades it on scripts/close_check_fixtures/ (a tracked cited row -> rc 2).
.PHONY: close-check close-check-selftest
close-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
close-check:
	@test -n "$(ISSUE)" || { echo "usage: make close-check ISSUE=<repo>#<n>" >&2; exit 3; }
	@"$(CX_BIN)" --allow-all scripts/close_check.cx "$(ISSUE)"
close-check-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
close-check-selftest:
	@"$(CX_BIN)" --allow-all scripts/close_check.cx --self-test

# precut PIN=<sha>: PRECUT-1's three checks on a pin's assembly (run in the pin's worktree) —
# every deps row the pin moves is cut on its repo's main and carries no STOPPED sha without its
# superseding sha (STREAMS state/land-queue/STOPPED-SHAS.txt), then repos-allocation-gate and
# check-selection-manifest. The merge run runs it before TRAIN N START (DRIVER-1.txt).
# precut-selftest: a scratch repository with a stopped sha (red), its superseding sha (green).
.PHONY: precut precut-selftest
precut: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
precut:
	@"$(CX_BIN)" --allow-all scripts/precut.cx $(or $(PIN),HEAD)
precut-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
precut-selftest:
	@"$(CX_BIN)" --allow-all scripts/precut.cx --self-test

.PHONY: check-no-ai-attribution
check-no-ai-attribution: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-no-ai-attribution:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/check_no_ai_attribution.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/check_no_ai_attribution.cx

# ── check-public-history-replace (#1669, RULED: D83a, RS-33, CXF-8) ──────────
# The red-then-green fixture for scripts/public_history_replace.cx: a scratch
# bare repo, a planted `ghp_`-shaped literal in a HISTORICAL blob (removed
# before the tip, so the tip's tree has something real to prove unchanged),
# run through verify-only (RED: the hit is found) then the real rewrite
# (GREEN: hits -> 0, commits/tree unchanged, fsck clean, the historical blob
# itself redacted), and chained onto a strip_attribution.cx pass over the SAME
# work= mirror (this tool's own LAST-pass contract) — all under a fresh
# per-run scratch root removed at the end of the run. Beside
# check-vcache-soundness-selftest's shape (#1675): its own Makefile target,
# in TEST_TARGETS, classified in scripts/test_changed.sh's step_globs().
.PHONY: check-public-history-replace
check-public-history-replace: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-public-history-replace: build-vcx
	@"$(CX_BIN)" --allow-all scripts/public_history_replace_selftest.cx \
	  "$(CX_BIN)" "$(CURDIR)/scripts/public_history_replace.cx" \
	  "$(CURDIR)/scripts/strip_attribution.cx" \
	  "$(CURDIR)/scripts/public_history_replacements.txt"

# ── RING IMPORT GATE (partition spec §3, phase I0) — the ring import contract,
# enforced grep-level, zero-tolerance. Lands BEFORE any code moves so the seam
# can never regress silently. As of I0 it gates the structurally-clean Ring-0
# sink invariant (vcx/cx imports nothing internal — the §7 byte-for-byte
# extraction precondition); the Ring-1/2 split inside vcx/code is gated at I3.
.PHONY: ring-import-gate
ring-import-gate:
	@"$(TOOL_CX)" --allow-read --allow-env --allow-subprocess scripts/ring_import_gate.cx
	@"$(TOOL_CX)" --allow-all scripts/ring_import_gate_selftest.cx

# ── GATES MANIFEST GATE (corpus audit G17) — validate conformance/gates.cxd:
# it parses, every gate= value is in-enum, and every [module name=X] row
# resolves (suite-aware) to a real fixture. Nothing else validated this policy
# file, and it governs whether every OTHER fixture blocks its gate.
# Since D49a (#1633) it is also the DRIFT check of that file: a suite's status
# lives on its [test-suite] element and the register is derived from the
# elements — scripts/gates_register_check.cx refuses a row that disagrees,
# after `cx corpus` has graded its corpus, conformance/gates_register.cxd.
# Reads deps/cx-core-code/vcx/target/cx (or CX_BIN); it does not build it.
.PHONY: gates-manifest-gate
gates-manifest-gate:
	@$(TOOL_CX) --allow-read --allow-write --allow-env --allow-subprocess scripts/gates_manifest_gate.cx

# ── ADVISORY AUDIT (ADVIS-1; RULED: QUAL-1 (b)) — every advisory case in every
# corpus this checkout grades (this tree's and every pinned repository's under
# deps/) names an OPEN issue in the current release. The binary refuses the
# offline half (an advisory case naming no issue=, or a malformed one: cx
# corpus exit 2, a fixture shard's enforced failure); this step is the half
# only GitHub answers: its corpus first, then scripts/advisory_audit_check.cx,
# which lists every advisory case with its issue's state and refuses one whose
# issue is closed, unreadable or outside the release. It reads GitHub through
# `gh` (authenticated in the runner's environment); a lookup that fails is a
# refusal, never a pass. Reads deps/cx-core-code/vcx/target/cx (or CX_BIN).
.PHONY: advisory-audit
advisory-audit: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
advisory-audit:
	@"$(CX_BIN)" corpus --quiet conformance/advisory_audit.cxd
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/advisory_audit_check.cx

# ── UNFAITHFUL-CASE LIST (cx-private#2038; the owner's ruling of 11-16) ──────
# registry/unfaithful.cxd lists the conformance cases a gate host cannot run
# faithfully (one row per case: id, host, why; today the five process cases
# Rosetta cannot run), quoted on the issue. Its suite first (scripts/unfaithful.cx
# over described lists), then the tree check: every row names a case a corpus
# in this tree carries, a host and a why — scripts/linux_suites_docker.cx runs
# the same check before any container starts and hands the host's rows to the
# grader as CX_CORPUS_UNFAITHFUL.
.PHONY: unfaithful-check
unfaithful-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
unfaithful-check:
	@"$(CX_BIN)" corpus --quiet conformance/unfaithful.cxd
	@"$(CX_BIN)" --allow-read --allow-write scripts/unfaithful_check.cx

# ── THE GATE'S SUITES IN LINUX (cx-private#2019, #2038, #2039) ──────────────
# scripts/linux_suites_docker.cx in ubuntu:22.04 containers, linux/arm64 then
# linux/amd64 (each `docker run` names its --platform): every component's
# `make check` suites, `make fixtures` and the stress corpus, with the cx and V
# this tree builds. A step of the gate that the post-merge runner cannot run
# (no container runtime there), so it is NOT in TEST_TARGETS: flows/load.cxd's
# [off-box step=linux-suites] row names its host (box-1's Docker, the owner's
# ruling of 11-11) and how often it runs (every release head), and
# premerge-flow-gate's probe-load holds that row to this target. Needs docker
# on PATH with its context naming the runtime; LINUX_ARCHES=arm64 runs one.
LINUX_ARCHES ?= arm64 amd64
.PHONY: linux-suites
linux-suites: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
linux-suites:
	@"$(CX_BIN)" --allow-all scripts/linux_suites_docker.cx $(if $(filter amd64,$(LINUX_ARCHES)),--amd64,)

# ── PROPERTY GATE (PROP-1; RULED: QUAL-1 (a)) — scripts/property_gate.cx
# generates documents and small programs from a seed and checks the invariants
# the specs state on every one: (i) map keys unique after every map
# constructor, (ii) the canonical round trip and a stable hash, (iii) exact
# decimal arithmetic, (iv) an [err] built into any element propagating out,
# (v) deny-by-default at every effect point of security.md §2.1 (each probed
# in a child cx holding no grant), (vi) the two readers agreeing on a data
# document, (vii) absence apart from emptiness. A class it found and the round
# filed is marked advisory by a case of conformance/property_gate.cxd naming
# its OPEN issue (ADVIS-1); the corpus is graded first, then the self-test
# (every check can fail), then the run, which fails on any other class and
# prints the seed and the failing value. PROPERTY_GATE_ARGS takes --seed N
# --count N. Reads deps/cx-core-code/vcx/target/cx (or CX_BIN).
.PHONY: property-gate
property-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
property-gate: build-vcx
	@"$(CX_BIN)" corpus --quiet conformance/property_gate.cxd
	@"$(CX_BIN)" --allow-read --allow-write --allow-eval --allow-subprocess --allow-random scripts/property_gate.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-eval --allow-subprocess --allow-random scripts/property_gate.cx $(PROPERTY_GATE_ARGS)

# ── SPEC-INVARIANT GATE (SPECINV-1; RULED: QUAL-1 (d)) — every sentence of the
# two rings' approved specs that carries MUST, MUST NOT, SHALL, REFUSES, REFUSED
# or NEVER (cx-core-data spec/03-approved/{core,misc,formal}/*.md; cx-core-code
# {core,stdlib}/*.md, read from the pinned checkouts under deps/) cites, beside
# the sentence, the id of a conformance case (read with cx:parse from the pinned
# corpora) that grades it (RS-38's shape) — or carries a row of
# scripts/spec_invariants_exempt.cxd naming why no case can (a make step that
# holds it, an obligation on the author, a quoted keyword, or no step that can
# grade it yet, with its open issue). scripts/spec_invariants.cx refuses a
# sentence with neither and a register row that is stale, ambiguous, unclassed
# or held by a step on no run; its self-test runs first. `--list` prints the
# whole table. Reads deps/cx-core-code/vcx/target/cx (or CX_BIN).
.PHONY: spec-invariant-gate
spec-invariant-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
spec-invariant-gate:
	@"$(CX_BIN)" --allow-read --allow-write scripts/spec_invariants.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write scripts/spec_invariants.cx

# ── DIAGNOSTICS CENSUS (RULED: CXF-3, #1522) — the diagnostics corpus
# audit, written in CX (RULED: CXF-1). For every refusal code: its §9.6
# band, its emission sites, the corpus cases that assert it and the three
# columns judged from each expectation text (form / position / fix), plus
# the class (silent / no-case / weak / covered). REPORTS, never fails: the
# fix batches own the gate, so this target is NOT in TEST_TARGETS on the
# audit branch. The document is the evidence the audit page quotes.
.PHONY: diagnostics-census
diagnostics-census: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
diagnostics-census: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/diagnostics_census.cx _gate_evidence/diagnostics_census.cxd


# ── diagnostics-census-check (cx-private issue 1725; RULED: CXF-3, RS-8) ──
# The census above rewrites a TRACKED file, so a step holds it: the census
# regenerated must be the tracked one, and the codes it observes must be the
# codes cxer-registry-gate counts — the two read the same roots, this tree's
# and every pin's (after the split the census read only this tree and
# counted 16 codes of 784).
.PHONY: diagnostics-census-check
diagnostics-census-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
diagnostics-census-check:
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess scripts/diagnostics_census_check.cx
# ── CXER REGISTRY GATE (corpus-audit G18; remediation register R3.7) —
# every emitted CXER code must have a governance §9.6 registry row and no
# registry-internal band overlap. --strict = the mechanical certainties.
.PHONY: cxer-registry-gate
cxer-registry-gate:
	@$(TOOL_CX) --allow-all scripts/cxer_registry_report.cx --strict

# ── SPEC-FREEZE GATE (remediation register R4.1) — no commit after the
# audit epoch may touch normative spec AND implementation together without
# a RULED: token referencing a recorded ruling (rulings-before-edits, R4.2).
.PHONY: spec-freeze-gate
spec-freeze-gate:
	@"$(TOOL_CX)" --allow-read --allow-write --allow-env --allow-subprocess scripts/spec_freeze_gate.cx
	@"$(TOOL_CX)" --allow-all scripts/spec_freeze_gate_selftest.cx

# ── EXTRACTION GATE (partition spec §7, phase I2) — the Ring-0 byte-for-byte
# rule, executable: the extracted artifacts must match the monolith over the
# full Ring-0-tagged corpus — outputs, canonical bytes, hashes, error codes.
# Two steps:
#   ABI step — deps/cx-core-code/vcx/tests/runners/extraction_gate/probe/ dlopens ONE artifact,
#     feeds every Ring-0 case input through a fixed C-ABI battery (conversions
#     matrix, canonical/hash/fmt/lint, ast-bin/data-bin/events + decoder
#     round-trips, diff/eq pairs, schema validate, the streaming-write event
#     interpreter) and emits a deterministic transcript; the transcript from
#     libcx.dylib and the one from libcx-core.dylib must be BYTE-IDENTICAL
#     (`cmp`). Errors are records too, so error-text identity is asserted.
#     One artifact per process — the GC-carrying dylibs never co-load.
#     Before the corpus walk it also records `cx_codec_inventory` — the
#     artifact's OWN codec registry (RULED: CR-3, #1130) — so a registry
#     that differs between the two libraries reds the `cmp` with ZERO
#     fixtures required, and VERIFIES (per artifact, not in the compared
#     transcript) that every symbol-gated cx_features bit is set exactly
#     when its symbol is exported (RULED: CR-6, #1129 — the two masks now
#     legitimately differ, so the assertion is truthfulness, not equality).
#     Vacuous-pass defense (audit F-15 / remediation R3.8): the probe
#     enforces the case-count floor below AND refuses any zero-record
#     Ring-0 case that is not an intentional exclusion. Intentional
#     exclusion is DERIVED from the probe's own battery table: a case whose
#     input format has no ABI battery (md, html, url — the C ABI carries no
#     cx_md_*/cx_html_*/cx_url_* family) cannot be driven here and is
#     covered by the CLI step and the cx-only conformance runner. Every
#     format that HAS a battery keeps the full zero-record check.
#   CLI step — deps/cx-core-code/vcx/tests/runners/extraction_gate/cli/ runs monolith cx and
#     data-profile cx over the shared surface (verbs + EXPLICIT --from=
#     convert; the bare-FILE run-vs-data reading is a ruled profile
#     difference, spec §4) requiring stdout+stderr+rc identical, plus the
#     17 monolith-verb profile refusals on the data binary (#426 discipline).
#     Same case-count floor.
# Dev-shape builds (same codegen semantics as -prod minus optimization);
# the release cut re-runs this against the prod-shape artifacts.
#
# RULED: VC-24 — the harness builds under $(CX_GC), cx's memory model, like
# everything else. These three runner binaries (probe, cli_gate, and
# abi-gc-gate below) carried a hard-coded `-gc boehm` from daf3f921b
# (2026-08-06) with no rationale in the commit or the comment, overriding the
# `-gc e` default that had been cx's since a27d61b6b. CX has one collector;
# the gate harness is not exempt. If a `-gc e` host ever fails HERE it is a
# vgc dlopen-host defect (two statically-linked vgc runtimes in one process
# share a pthread_once signal-handler install and keep per-image __thread
# state) — that gets FILED and fixed on its own landing, never absorbed by a
# silent Boehm override.
# Floor = the Ring-0 census recorded at I2 (partition_I2_extraction.md);
# raise it when Ring-0 cases are added, never lower it silently.
EXTRACTION_GATE_FLOOR := 1564
# CLI-step shard count (RULED: VC-32). This step was the gate's serial floor:
# 10,579 invocation pairs = 21,158 process spawns issued two at a time, 717 s at
# ~1 core, 91% of the extraction gate and 12 of `make test`'s ~21 minutes.
#
# It runs as PROCESSES, not threads: a bounded thread pool deadlocked vgc's
# stop-the-world, because a thread parked in a blocking read never reaches a
# safepoint (#973). Shards have separate heaps, and the parent is single-threaded
# with inherited stdio so it never blocks reading a child's pipe.
#
# MEASURED 2026-08-25, same binary, cleared scratch: serial 721 s, --jobs=8
# 103 s (7.0x), and both produce the IDENTICAL verdict digest over the same
# case set — which is what that measurement was FOR: proving the sharded mode
# and the serial mode reach the same verdict.
#
# LAST DELIBERATE MEASUREMENT: 2026-08-30, digest
# c59db6df923cbe46cbaca261fe761896b7359e2d9508deca821be915d725aa41 over 2,081
# Ring-0 cases / 11,755 invocation pairs. It moved from
# 07de4e13ae9706744c68b8207c712a33d8c21da662e10cce554ba64fe5f91a0e (1,838
# cases / 10,579 pairs, 2026-08-25) because the corpus legitimately GREW twice
# in the #1126 codec/Ring campaign: the first `[in-json …]` cases (conv-052..055,
# RULED: CR-4 #1127 — json input was ungradeable before the reader became
# Ring-0) and then the first `[in-html …]`/`[in-url …]` cases (conv-056..059,
# the D21 corpus floor). The html/url pair add no CLI comparisons — this step's
# input map drives xml/json/yaml/toml/md — so the digest is unchanged between
# those two waves.
#
# STILL c59db6df… AFTER CR-8 (2026-08-30, #1133), MEASURED: 2,081 cases /
# 11,755 pairs, unchanged. CR-8 added the registry-generic `cx_convert` ABI
# entry; it touches the ABI step only, and this step's input map and comparison
# set are untouched — a digest that had MOVED here would have meant an
# unintended CLI-surface change and was the thing to check for.
#
# MOVED, 2026-08-31, ergonomics BUG WAVE (#1144 umbrella): digest
# 322753e91b685e71b8680ad6951d850f34cca6f58890a83577fe42e55b79f8b2 over 2,251
# Ring-0 cases / 12,763 invocation pairs, from c59db6df… (2,081 / 11,755). The
# account, because a moved digest owes one:
#   • #1104 added THREE `[in-xml …]` cases (conv-060 duplicate-attribute
#     position, conv-061 the reserved `cx:`/`xml:` names, conv-062 the
#     Namespaces-spec boundary that still parses). This step's input map drives
#     xml, so all three add CLI comparisons — and the first two are REFUSALS,
#     which is the class this step most wants pinned across profiles.
#   • The rest of the case growth is the wave's `[in-code …]` corpus (#1145
#     strict array/map kinds, #1146 the callable kind × site matrix, #1147 the
#     emit-boundary steps). Those are program-eval cases, so they raise the
#     Ring-0 census the probe counts without adding CLI comparisons.
#   • ABI step: 2,251 cases through both artifacts, transcripts byte-identical
#     (6,240,317 bytes), ABI-excluded still 0 — the direction that set is
#     allowed to move.
# No comparison was REMOVED. The floor (1564) is untouched: it is a minimum,
# and this wave only added cases.
#
# The ABI step's own numbers DID move, deliberately: the probe's md/html/url
# battery (`cx_convert`, 2 targets per case) plus one fixture-independent
# unknown-format refusal record put 19 new records in each transcript, and the
# cmp'd transcript grew 5,816,561 → 5,819,181 bytes (+2,620). The number that
# matters is the other one printed on that line: ABI-excluded fell 9 → 0. Those
# 9 were the md/html/url cases the bespoke `cx_X_to_Y` families could not reach;
# the intentional-exclusion set is now EMPTY, and it should only ever move in
# that direction.
#
# WHAT THIS NUMBER IS, AND IS NOT. It is ADVISORY DOCUMENTATION of the last
# deliberate measurement, not the enforcement. Enforcement is the comparison
# itself: every invocation pair must agree on stdout+stderr+rc, and the ABI
# step's two transcripts must be byte-identical under `cmp`. Those fail on a
# real divergence whatever this comment says.
#
# The digest's JOB is to make a change in WHAT IS COMPARED visible. It prints
# in the OK line on every run, so when it moves you owe an account of why:
# name the cases or comparisons added or removed, and update the block above
# with the new digest, the pair count, the date, and the reason. A moved digest
# with no such account is the failure mode to fear (a hollow gate looks green;
# measured once already, 271 comparisons reading a stale fixture). A moved
# digest WITH one is ordinary corpus growth — and a comment that forbids ever
# re-blessing turns into false authority the moment the corpus grows, which is
# exactly what happened between 2026-08-25 and now.
#
# SHARD COUNT (#1590). The default is the box's CORE COUNT — `TEST_JOBS`, the
# same detection the storm's `-j` uses — not the 8 the sharded mode shipped
# with: 8 was the 12-core devbox's number, and a 28-core box ran 8 shards with
# 20 cores idle. `EXTRACTION_GATE_JOBS=N` in the environment or on the make line
# caps it; `EXTRACTION_GATE_JOBS=1` is the serial mode, for a box sharing its
# cores with a load-sensitive run (INT-8). The verdict does not depend on N:
# every shard walks the same index sequence and the parent merges by index, so
# the transcript — and its digest — is byte-identical for any N (proven by the
# red-proof rows in _gate_evidence/pipeline_1590/RESULTS.md).
EXTRACTION_GATE_JOBS ?= $(TEST_JOBS)
LIBCX_ART      := deps/cx-core-code/vcx/target/$(LIB_NAME).$(if $(filter Darwin,$(shell uname -s)),dylib,so)
LIBCX_CORE_ART := deps/cx-core-code/vcx/target/libcx-core.$(if $(filter Darwin,$(shell uname -s)),dylib,so)
# build-extraction-probe — the extraction step's dlopen probe, built once for
# its two readers: test-extraction-gate (the corpus transcripts) and the R2.2
# release step, which loads every staged library through its --artifact mode
# and compares the answers with the build's own (RULED: RLOAD-1, #1131).
EXTRACTION_PROBE := deps/cx-core-code/vcx/target/extraction_gate/probe
.PHONY: build-extraction-probe
build-extraction-probe:
	@mkdir -p deps/cx-core-code/vcx/target/extraction_gate
	@$(V) -n -w -cc cc $(CX_GC) -o $(EXTRACTION_PROBE) deps/cx-core-code/vcx/tests/runners/extraction_gate/probe/

.PHONY: test-extraction-gate
# #902 — depends on the SHIPPED library (build-vcx), not build-vcx-dev.
# These gates dlopen $(LIBCX_ART); pinning them to the -prod artifact makes
# "which build is under test" a decision instead of a race, and it is the
# only honest subject for a gate — the dev library is not what ships.
test-extraction-gate: build-vcx build-profile-data build-extraction-probe
	@$(V) -n -w -cc cc $(CX_GC) -o deps/cx-core-code/vcx/target/extraction_gate/cli_gate deps/cx-core-code/vcx/tests/runners/extraction_gate/cli/
	@deps/cx-core-code/vcx/target/extraction_gate/probe $(LIBCX_ART) deps/cx-core-code/vcx/target/conformance-merged --min-cases=$(EXTRACTION_GATE_FLOOR) > deps/cx-core-code/vcx/target/extraction_gate/transcript_monolith.txt
	@deps/cx-core-code/vcx/target/extraction_gate/probe $(LIBCX_CORE_ART) deps/cx-core-code/vcx/target/conformance-merged --min-cases=$(EXTRACTION_GATE_FLOOR) > deps/cx-core-code/vcx/target/extraction_gate/transcript_core.txt
	@cmp deps/cx-core-code/vcx/target/extraction_gate/transcript_monolith.txt deps/cx-core-code/vcx/target/extraction_gate/transcript_core.txt \
	  && echo "extraction-gate ABI step OK — libcx-core transcript byte-identical to libcx ($$(wc -c < deps/cx-core-code/vcx/target/extraction_gate/transcript_monolith.txt | tr -d ' ') bytes)" \
	  || { echo "extraction-gate ABI step FAILED — transcripts diverge (see deps/cx-core-code/vcx/target/extraction_gate/)"; exit 1; }
	@deps/cx-core-code/vcx/target/extraction_gate/cli_gate --self-test
	@deps/cx-core-code/vcx/target/extraction_gate/cli_gate deps/cx-core-code/vcx/target/cx deps/cx-core-code/vcx/target/profiles/data/cx deps/cx-core-code/vcx/target/conformance-merged --min-cases=$(EXTRACTION_GATE_FLOOR) --jobs=$(EXTRACTION_GATE_JOBS)

# ── ABI GC-LIVENESS GATE (remediation R3.8 discovery) — a dlopen'd libcx
# built with -gc e must actually COLLECT: V only emitted vgc_init() in
# generated main() paths, so shared artifacts ran with gc_enabled=0 —
# unbounded embedder heap growth + a degenerate empty-pool span scan
# (~75x slower large parses through the ABI than in the cx binary).
# The gate churns each artifact past the pacer goal under VGC_GCTRACE=1
# and requires at least one gc cycle. Runs on both Ring artifacts.
# ── address-baseline-gate (#651/#516 stream-2 C9; RULED: L100) — the Tier-2
# byte-identity guard for the ONE-walk retirement. Recomputes every corpus
# def's Tier-2 address and diffs against the recorded baseline
# (deps/cx-core-code/vcx/tests/runners/address_baseline/tier2_addresses.txt). A moved or
# vanished address FAILS — no re-bless is available to this stream. Refresh
# the baseline deliberately with `make address-baseline-capture` only when
# NEW corpus defs are added (never to absorb a move).
.PHONY: address-baseline-gate
address-baseline-gate:
	@$(JS_CLOSE) log=deps/cx-core-code/vcx/target/address-baseline-gate.log; \
	  SU_RERUN='$(V) -no-skip-unused $(VFLAGS_VCX) run deps/cx-core-code/vcx/tests/runners/address_baseline/address_baseline.v'; \
	  if $(V) $(VFLAGS_VCX) run deps/cx-core-code/vcx/tests/runners/address_baseline/address_baseline.v > "$$log" 2>&1; then \
	    cat "$$log"; \
	  else \
	    cat "$$log"; \
	    $(SKIP_UNUSED_ESCAPE_PROBE); \
	  fi

.PHONY: address-baseline-capture
address-baseline-capture:
	@$(JS_CLOSE) $(V) $(VFLAGS_VCX) run deps/cx-core-code/vcx/tests/runners/address_baseline/address_baseline.v --capture

.PHONY: abi-gc-gate
# #902 — depends on the SHIPPED library (build-vcx), not build-vcx-dev.
# These gates dlopen $(LIBCX_ART); pinning them to the -prod artifact makes
# "which build is under test" a decision instead of a race, and it is the
# only honest subject for a gate — the dev library is not what ships.
abi-gc-gate: build-vcx build-profile-data
	@mkdir -p deps/cx-core-code/vcx/target/extraction_gate
	@$(V) -n -w -cc cc $(CX_GC) -o deps/cx-core-code/vcx/target/extraction_gate/abi_gc_gate deps/cx-core-code/vcx/tests/runners/abi_gc_gate/
	@deps/cx-core-code/vcx/target/extraction_gate/abi_gc_gate $(LIBCX_ART)
	@deps/cx-core-code/vcx/target/extraction_gate/abi_gc_gate $(LIBCX_CORE_ART)

# ── LIBCX ABI GATE (I3, partition spec §8 freeze direction) — the split
# changes module boundaries, never the export surface. Baseline captured at
# the I3 branch cut (7a38b6a6, `nm -gU` over the dev-shape libcx): 713
# exported symbols = 166 cx_* (the intentional ABI, incl. the two
# cx_iowatch_* C→V callbacks) + vendored C statics (zstd/re2 shim). V does
# NOT export module-mangled internals, so the full-list diff is stable
# across module splits — any diff means the shipped surface moved.
# Darwin-only for now: the baseline is per-platform (Mach-O vs ELF export
# semantics differ); a Linux baseline joins if/when the linux step runs
# TEST_TARGETS (it builds only today).
.PHONY: libcx-abi-gate
# #888: the gate checks the CX EXPORT SURFACE (cx_*/vgc_*, pinned) and
# HEADER/BINARY AGREEMENT (every include/cx.h entry point is exported).
# Vendored statics (re2/abseil/zstd — 543 symbols, toolchain-vintage
# dependent) are counted as an advisory, never asserted: the old full-nm
# diff went red on any dependency rebuild with no CX change. Symbol names
# are underscore-normalized, so one baseline serves Darwin AND Linux —
# the platform SKIP is retired.
# #902 — depends on the SHIPPED library (build-vcx), not build-vcx-dev.
# These gates dlopen $(LIBCX_ART); pinning them to the -prod artifact makes
# "which build is under test" a decision instead of a race, and it is the
# only honest subject for a gate — the dev library is not what ships.
# The sibling -shared libraries are built here, not read as whatever an earlier run left in
# target/: test-profile-gate and abi-c-test build them later or beside this step, so a gate
# without these prerequisites read the PREVIOUS build's libcx-core and embed libcx (543 and
# 659 symbols outside cx_/vgc_ on a3f0b2bc9, whose own build exports none). The -dev targets
# are guarded: the later steps relink nothing (cx-private#1439).
libcx-abi-gate: build-vcx build-profiles-dev build-lib-arrow
	@tools/libcx-abi-gate.sh $(LIBCX_ART)

# ── I4 PROFILE CORPUS GATE (#651/#516, spec §4/§7) — each §4 profile builds
# and passes its ring-tagged corpus: the vcx recipe builds the full profile
# matrix (data/embed/cli; platform = the default build) and runs the
# profile_gate runner at the cli and embed engine compositions with binary
# probes. The data profile's corpus clause is test-extraction-gate (I2).
.PHONY: test-profile-gate
# #1449 — the matrix is a prerequisite, not the first thing the recipe does:
# inside one make invocation that puts the profile builds on the same DAG node
# `build-profiles-dev` occupies in the -j block, so a selection that runs this
# step beside test-extraction-gate builds each artifact once.
# #1560 (RULED: VCOST-1): `PROFILE_GATE_FILES="a.cxd b.cxd"` grades only the
# named corpus files. UNSET, the step is exactly what it was and grades
# everything — the unselected target and the union are untouched, and a selected
# run is an ADDITIONAL entry point rather than a narrowing of the merge gate.
# The selection a branch owes is
# `$(TOOL_CX) --allow-all scripts/profile_gate_files_for_branch.cx origin/release/0.18`, whose rules
# are pinned by `make check-profile-gate-selection`.
PROFILE_GATE_FILES ?=
test-profile-gate: build-profiles-dev
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx test-profile-gate PROFILE_GATE_FILES="$(PROFILE_GATE_FILES)"

.PHONY: check-profile-gate-selection
check-profile-gate-selection:
	@$(TOOL_CX) --allow-all scripts/profile_gate_selection_selftest.cx

# ── check-verification-budget (#1562, RULED: VCOST-1) ─────────────────────────
# The owner's sentence — the fixture grader <= 20 min, a selected post-merge run
# <= 20 min, the union <= 60 min — as a STEP, because "a written bound has to be
# a step or it is a wish". The bounds live in scripts/verification_budget.cxd,
# one row each carrying the measurement that set it and the issue that last
# moved it; the measurements live in vcx/target/verification_timings.cxd (the
# checkout's own, which the fixture grader and the post-merge verdict write), left
# behind by whatever ran. An IDLE measurement over its bound fails the run; a
# LOADED one is advisory with the load printed beside it; an absent one is
# reported and fails nothing. A bound moves only in a commit that names why.
#
# `--allow-env` is issue 1582: the timings PATH is read from
# $CX_VERIFICATION_TIMINGS when it is set, so the self-test plants under its own
# mktemp directory instead of at the path this step reads beside it in the same
# -j storm. Unset here, so this step reads the one real path as it always did.
.PHONY: check-verification-budget
check-verification-budget: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-verification-budget:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/check_verification_budget.cx

# premerge-record (cx-private#1903): every pinned repository's pre-merge run (make deps + make
# check at its pin, this tree's cx), one premerge-<repo> timing row each for
# check-verification-budget's premerge-* family bound.
.PHONY: premerge-record
premerge-record: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
# The work dir and every make it starts live under PREMERGE_TMPDIR, not the box's $TMPDIR
# (cx-private#2183): V's import lookup calls realpath once per candidate, and when libc's getcwd
# falls back to its walk it reads every entry of each ancestor of the cwd; a $TMPDIR of 246,669
# entries read the cx-binding-v row at 1,616 s where the run before read 417 s, on one tree. It is outside this tree on
# purpose: under vcx/target, V finds this repository's project above the clone and resolves the
# binding's `import native` to the wrong module (its examples stop building).
PREMERGE_TMPDIR ?= $(HOME)/.cache/cx-premerge-tmp
premerge-record: build-vcx
	@mkdir -p "$(PREMERGE_TMPDIR)" && TMPDIR="$(PREMERGE_TMPDIR)" CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-all scripts/premerge_record.cx

# premerge-gate (cx-private#2154 done-when 2): the same run as premerge-record, REFUSING — a pinned
# repository whose make deps + make check is red under this tree's cx exits 1, named
# 'premerge-gate: RED <repo>' with its corpus FAIL lines. It runs over the load bound too (and then
# records no row). Not in TEST_TARGETS: where it runs (prep, union, or post-merge with a reopening
# red) is #2154 done-when 4's choice, with its cost; premerge-gate-selftest proves the refusal on a
# planted scratch pin whose corpus has one failing case.
.PHONY: premerge-gate
premerge-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
premerge-gate: build-vcx
	@mkdir -p "$(PREMERGE_TMPDIR)" && TMPDIR="$(PREMERGE_TMPDIR)" PREMERGE_REFUSE=1 CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-all scripts/premerge_record.cx

.PHONY: premerge-gate-selftest
premerge-gate-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
premerge-gate-selftest:
	@"$(CX_BIN)" --allow-all scripts/premerge_gate_selftest.cx

# check-premerge-gate-manifest (cx-private#2154 S3): scripts/premerge_gate.cxd has one row (tier gate|after,
# seconds, needs, graded-by) per deps/<repo> with a check: target, and no other; PREMERGE_TIER=gate|after
# narrows make premerge-gate by it. The self-test plants a root: a removed row and a new deps/zz-new with
# no row each exit 1, named.
.PHONY: check-premerge-gate-manifest
check-premerge-gate-manifest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-premerge-gate-manifest:
	@"$(CX_BIN)" --allow-read scripts/check_premerge_gate_manifest.cx
	@"$(CX_BIN)" --allow-all scripts/check_premerge_gate_manifest_selftest.cx

# cost-shapes-train (cx-private#2167 slice S1; cx-private#2126 piece P11): the cost-shape scanner as a merge
# check. scripts/cost_shapes_train.cx runs, for each deps/<repo> whose pin moved since COST_SHAPES_TRAIN_BASE
# (default origin/release/0.18, the head a train locked on), that repository's make cost-shapes BASE=<old pin>
# and make growth BASE=<old pin>, with the tools of the pinned deps/cx-tooling and this tree's cx. make budget
# is off by default and the run says so; COST_SHAPES_TRAIN_BUDGET=1 turns it on (then also in every repository
# when cx-core-code's pin moves). A moved repository with no target for a check is named on a SKIPPED line; one
# whose old pin had the target and whose new pin has none is red. Exit 1 names each red check with the
# scanner's own lines; exit 2 is a refusal (base unreadable, a deps checkout off its pin).
# cost-shapes-train-selftest proves it on a planted root: a splice build, a [$concat] accumulator, a durable
# append in a [?for] and (budget on) +10 % steps on a budget row each turn the step red and are named; budget
# off leaves that plant unrun and says so; a removed target is red; a target never there is a named skip.
.PHONY: cost-shapes-train cost-shapes-train-selftest
cost-shapes-train: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
cost-shapes-train: build-vcx
	@"$(CX_BIN)" --allow-read --allow-subprocess --allow-env --allow-clock scripts/cost_shapes_train.cx --base "$(or $(COST_SHAPES_TRAIN_BASE),origin/release/0.18)"

cost-shapes-train-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
cost-shapes-train-selftest:
	@"$(CX_BIN)" --allow-all scripts/cost_shapes_train_selftest.cx

.PHONY: check-verification-budget-selftest
check-verification-budget-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-verification-budget-selftest:
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-all scripts/verification_budget_selftest.cx

# ── check-storm-keep-going (RULED: RUN-2) ────────────────────────────────────
# The -j storm of `make test` runs with `-k`, so ONE failed run names EVERY red
# step instead of the first one. The selftest proves the semantics on two tiny
# planted targets through a scratch makefile (and its control, the same
# makefile without `-k`, proves the fixture discriminates) and then reads the
# real recipe: the storm line carries `-k` and the three serial tail lines
# still follow it as their own recipe lines, so a red storm still stops the
# gate before the tail.
.PHONY: check-storm-keep-going
check-storm-keep-going:
	@$(TOOL_CX) --allow-all scripts/storm_keep_going_selftest.cx

# ── check-verification-timings (issue 1583, RULED: RUN-5) ────────────────────
# #1562's budget step shipped with no WRITER: every bound read NOT MEASURED and
# the step judged nothing. scripts/verification_timings.cx is the writer the
# fixture grader and premerge-record call (CXMACH-1: the cx rewrite of the shell
# library, byte-identical documents); this step is its selftest, on planted files
# under a temp directory and never at the real timings path.
.PHONY: check-verification-timings
check-verification-timings: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-verification-timings: build-vcx
	@"$(CX_BIN)" --allow-all scripts/verification_timings_selftest.cx "$(CX_BIN)"

# ── PER-RING GATE STEPS (#700 structural relief, activated at I4) — run the
# steps that cover the ring you touched instead of the full battery. Each
# step is a SUPERSET of the ones below it (a Ring-1 change can still break
# Ring 0). These are inner-loop dev steps; `make test` stays the merge gate.
#   test-ring0 — Ring-0 surfaces: vcx/cx in-module tests, the byte-identity
#                extraction gate, the libcx ABI freeze, the import/tag gates.
#   test-ring1 — + the evaluator: code+platform in-module tests, the §4
#                profile corpus gate (cli/embed compositions over the ring≤1
#                eval corpus), fmt conformance, effect alignment.
#   test-ring2 — + the platform battery: the full V suite (daemons, store,
#                fabric, xap) + conform-all. Near `make test` scope minus
#                the binding/doc/tooling gates.
.PHONY: test-ring0 test-ring1 test-ring2
test-ring0: test-vcx-cx test-extraction-gate libcx-abi-gate ring-import-gate ring-tag-gate gates-manifest-gate
test-ring1: test-ring0 test-vcx-code test-profile-gate check-effect-alignment
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-fmt
test-ring2: test-ring1 test-vcx-suite test-vcx-cmd
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-all

# ── RING QUERY (corpus audit §2 tagging mechanics; C8 repair, I0) — the
# ring-step corpus query, dog-food CX. Parameters via env: RING=0|1|2,
# MODE=doc|eval|both, FORMAT=summary|ids|count. `ring-tag-gate` is the
# no-parameter run wired into TEST_TARGETS: it hard-fails (exit 2) when any
# suite header lacks ring= — an untagged suite silently falls out of every
# ring step, which is exactly how C8's blanket-tag defect went unseen.
.PHONY: ring-query ring-tag-gate
ring-query: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ring-query:
	@"$(CX_BIN)" --allow-read --allow-env --allow-write scripts/ring_query.cx
ring-tag-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ring-tag-gate: build-vcx
	@FORMAT=count "$(CX_BIN)" --allow-read --allow-env --allow-write scripts/ring_query.cx >/dev/null && echo "ring-tag-gate OK — every suite header carries ring=, and every suite under a ring DIRECTORY agrees with it (RULED: 1427-c); steps queryable via 'make ring-query'"

# Distribution-spec §9 checkable absences (fixture §11.8): the xap-dist engine
# (vcx/xap/stdlib_xap_dist.v) composes the store/did/vc/compose surfaces and
# ships NO parallel primitive — no own hashing, no archive format, no
# transport, no second compose gate.
# RETIRED from TEST_TARGETS (RULED: RS-12, RS-8, RS-7, RS-20; #1591 item K3):
# scripts/check_xap_dist_absences.cx left with cx-platform-xap's extraction,
# checking xap's own dist engine against xap's own absences list -- that
# repository's gate now, not this Makefile's.
#
# .PHONY: check-xap-dist-absences
# check-xap-dist-absences: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
# check-xap-dist-absences:
# 	@"$(CX_BIN)" --allow-read --allow-write scripts/check_xap_dist_absences.cx

# ── Shell-completion drift gate (#423) — the bash/zsh/fish completions in
# cx-tooling's tooling/completions/ (read from deps/cx-tooling/, the pin: they left
# with cx-tooling and the step stays here because it grades THIS tree's verb
# table, RULED: RS-12, D59a) must mention every subcommand in the vcx/cmd/main.v
# dispatch table (and none it doesn't have), and the `cx diagram` flag surface
# must match vcx/cmd/diagram.v (--format=mermaid|svg|png + -o; the fabricated
# --format=graphviz / --output= / --depth= surface must never reappear).
.PHONY: check-completions-drift
check-completions-drift: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-completions-drift:
	@"$(CX_BIN)" --allow-read --allow-write scripts/check_completions_drift.cx

# ── check-tmlanguage-sync / sync-tmlanguage (#423) RETIRED here (RULED: RS-12, D59a):
# both TextMate grammar copies left with cx-tooling, and the byte-identity check
# between them is that repository's own `make check` now -- it reads nothing of
# this tree.

# check-editor-surface-parity (#1171) — the editor surfaces vs the directive
# registry, held by a checked-in register that may only SHRINK.
#
# cx-tooling's `tooling/EDITOR_SURFACE_PARITY.md` (read with the three editor
# surfaces from deps/cx-tooling/, RULED: RS-12, D59a) carries one row per registry directive and
# one cell per surface column, each `yes` or `defer: #1171`. The gate re-derives
# every column from the surface itself and fails on ANY disagreement in BOTH
# directions — a `yes` the surface lacks, AND coverage the register still
# defers, which is what forces paying the debt down to update the register.
#
# Same shape as check-inmodule-test-roster (#1209) / check-build-input-roster
# (#1065), including their load-bearing arm: a derivation that produces NOTHING
# refuses to vouch rather than passing over an empty set.
#
# Two surfaces deliberately have NO column — tree-sitter and the Neovim
# vim-syntax both match a generic directive region, so a presence column would
# read 80/80 forever including for directives that do not exist. The register's
# header records that reasoning; the gate substitutes the one honest mechanical
# check available for Neovim (the head character class).
.PHONY: check-editor-surface-parity
check-editor-surface-parity: build-vcx-dev
	@deps/cx-core-code/vcx/target/cx-dev --allow-read --allow-write scripts/check_editor_surface_parity.cx

# registry-publish / registry-serve RETIRED here (RULED: RS-12, RS-8, D59a,
# D77d; #1591 item K3): registry/publish.cx, registry/keys/cx-home.cxd and
# registry/store/ left whole for cx-registry (RS-25-shaped gap — a
# ships=none package repo carries no V toolchain of its own yet, so unlike
# test-connector-real there is no step to re-point the two targets
# through; cx-private's deps.cxd carries no row for cx-registry either,
# since this repo consumes none of its namespaces, RS-7). Run these two
# dev conveniences from a checkout of cx-home/cx-registry against a `cx`
# binary once that repository's own Makefile carries them (flagged, not
# fixed, in _gate_evidence/pipeline_xdecreg/RESULTS.md).

# Default parallelism: detected core count, override with `make test TEST_JOBS=N`.
# Measured speedup on a warm build: ~10× wall-clock vs sequential (342s → 33s).
TEST_JOBS ?= $(shell sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 8)

# Default `test` runs targets in parallel. `--output-sync=target` keeps each
# target's logs grouped instead of interleaved across processes.
# --output-sync needs GNU make >= 4.0 (Apple ships 3.81); pass it only
# when the running make advertises the feature.
OUTPUT_SYNC := $(if $(filter output-sync,$(.FEATURES)),--output-sync=target,)
test: export CX_GATE_OWNER := $(shell echo $$PPID)
test:
	# Take the machine-wide gate lock, QUEUEING behind a live holder rather
	# than refusing (#1346): a second gate wants a quiet box anyway, and the
	# session that used to be told "no" had nothing to do but retry by hand.
	# Released by the last line of this recipe on a normal finish, and by the
	# GATE_LOCK_TRAP prefix on every long line below when the gate is
	# INTERRUPTED — Ctrl-C, SIGTERM or a hangup — so the box is free the
	# instant the gate stops instead of at whatever time somebody next tries
	# to build. A trap cannot be installed once for the whole recipe (each
	# line is its own shell), which is why it is a prefix and not a header;
	# a hard kill or a crash still leaves the file, and that remains
	# check-gate-lock's stale-pid reclaim to clear.
	# The pins first (RULED: RS-7, RS-12): a head that pins a repository builds its
	# bundled sources from deps/<repo>/, and build-vcx REFUSES at deps-present when
	# they are absent — the post-merge run on 625389bda red in two minutes for it.
	# deps-sync is idempotent and fast at the pinned sha; it never warns.
	@$(MAKE) deps-sync
	@$(call GATE_LOCK_TAKE,make test)
	#
	# STEP-START / STEP-END (RULED: RUN-5, issue 1583). Every top-level line of
	# this recipe brackets itself with
	#
	#     STEP-START <utc> <name>
	#     STEP-END   <utc> <name> exit=<n>
	#
	# in the run log. Before this the 04:01Z pass on 84825d79f could only be
	# broken down by FILE MODIFICATION TIMES — the log carried no timestamps at
	# all — and "the serial tail was 02:37→04:01Z, the unselected profile gate
	# about seventy minutes of it" was an inference from mtimes rather than a
	# measurement. Six names, one per line below: prebuild, storm,
	# profile-gate, timing, diagram, site-primer. The status is captured and re-raised with
	# `exit`, so a red line still fails the recipe exactly as it did.
	# Serial pre-build BEFORE the parallel fan-out: every step's recursive
	# `$(MAKE) build-vcx` then hits the vcx Makefile's up-to-date guard and
	# skips the relink — without this, concurrent sub-makes RELINKED
	# target/cx while sibling steps were exec'ing it (the v0.16.0 cut's
	# 'Exec format error' / empty-output-rc-0 class; see the guard's note).
	#
	# This covers the PROD half only. The dev half — nine `test-vcx-*` steps
	# whose `build-vcx-dev` prerequisite runs inside the storm — used to write
	# that SAME target/cx and clobber it back (#1312); it now writes
	# target/cx-dev, so the two halves no longer share a mutable artifact and
	# this pre-build is sufficient on its own.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) prebuild"; $(MAKE) build-vcx; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) prebuild exit=$$cx_step_rc"; exit $$cx_step_rc
	# test-profile-gate runs SERIALLY AFTER the -j storm, not inside it. The
	# original reason (sup-011's "#951 load-race" under gate-wide -j) is gone
	# with #1228 — that was a deterministic evaluator defect, fixed — so the
	# serial tail now rests on the build-vcx relink guard above alone; folding
	# the profile gate back into the storm is #1227's measured call, not this one.
	# The Makefile-level serial retries work precisely because they run
	# after the storm drains; the profile gate gets the same quiet context.
	# Nothing is masked: a deterministic failure still reds the serial run,
	# and the runner's classifier + named re-grade govern inside it.
	#
	# Its BUILDS do not need that context (#1449, RULED: 1449-a). The three
	# profile binaries and the embed libcx are ordinary V compiles with no
	# probe and no wall-clock claim in them, and the quiet-context argument
	# above is about a load-induced binary PROBE failure — so they ride in the
	# storm as `build-profiles-dev` and the serial tail starts with binaries in
	# hand. Measured on the post-merge run on 44f328b0e: the tail was 18.5 min
	# of a 45.5-min run, the matrix builds at the head of it. The guard on each
	# profile recipe (vcx/Makefile, LIB_CORE_BUILD_ID) is what makes the tail's
	# own build a no-op rather than a second compile.
	#
	# `-k` (RULED: RUN-2). `make` stops at the first red step, so ONE failed
	# post-merge run named ONE class and the next run found the next one: on
	# 2026-09-18 ten failed runs at about 1.5 h each found seventeen classes,
	# under two per run, and the fix branch for a red head could only carry
	# what the last log happened to name. With `-k` the storm runs every step
	# it can and the log names EVERY red one, so the fix branch carries them
	# all before the next tip. Nothing else moves: the sub-make's status is
	# still non-zero on a red storm, so this recipe line still fails and the
	# three serial tail lines below still run only after a GREEN storm.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) storm"; $(MAKE) -k -j$(TEST_JOBS) $(OUTPUT_SYNC) build-profiles-dev $(filter-out test-profile-gate test-vcx-timing test-code-diagram test-playground-primer test-site-phone-width nav-shape-check site-live-check,$(TEST_TARGETS)); cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) storm exit=$$cx_step_rc"; exit $$cx_step_rc
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) profile-gate"; $(MAKE) test-profile-gate; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) profile-gate exit=$$cx_step_rc"; exit $$cx_step_rc
	# #1216: the WALL-CLOCK assertions (the #1055 boot budget, the #816 try-send /
	# try-receive upper bounds) run serially AFTER the storm too — they are
	# properties of the binary, not of the box's load, and inside the -j
	# umbrellas they red on eight of nine gates in one day while measuring
	# 113 ms alone. Lower bounds ("timeout= actually waits") stay in the
	# umbrellas: load can only ADD time.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) timing"; $(MAKE) test-vcx-timing; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) timing exit=$$cx_step_rc"; exit $$cx_step_rc
	# #1345 — test-code-diagram carries a 60 s wall-clock EMITTER budget, so it
	# belongs in the same serial tail for the same reason. Measured 2026-09-06,
	# same commit and binary: inside the -j12 storm `erd-001-empty` — the EMPTY
	# diagram case — blew the 60 s budget twice and errored; the whole 52-case
	# step runs 52/52 in 4.6 s alone. Taking over a minute on the empty case
	# while the full step finishes in five seconds is starvation, not work.
	#
	# An absolute budget that only holds on an idle box is not a property of the
	# binary, which is exactly what #1216 concluded for the two steps above; this
	# one was simply missed when they moved.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) diagram"; $(MAKE) test-code-diagram; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) diagram exit=$$cx_step_rc"; exit $$cx_step_rc
	# #1758 — test-playground-primer is in the tail for its OUTPUT, not a clock:
	# it assembles site/ (`make site` re-renders docs/guide/; site_assemble.cx
	# removes site/ before it copies) and reads that tree in a browser for
	# minutes, while site-check and guide-render-gate remove and rewrite the
	# same two trees inside the storm. After the storm nothing else writes them.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) site-primer"; $(MAKE) test-playground-primer; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) site-primer exit=$$cx_step_rc"; exit $$cx_step_rc
	# #1762 — test-site-phone-width joins the tail for the same OUTPUT reason:
	# its prerequisite `site` re-renders docs/guide/ and site_assemble.cx
	# removes and copies site/ again, then it reads site/ in headless Chromium,
	# while site-check and guide-render-gate remove and rewrite both trees in
	# the storm. Nothing ordered the three; after the storm nothing writes them.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) site-phone-width"; $(MAKE) test-site-phone-width; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) site-phone-width exit=$$cx_step_rc"; exit $$cx_step_rc
	# nav-shape-check has the same prerequisite, `site` (REFUTE-1 st01 on #1762).
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) nav-shape"; $(MAKE) nav-shape-check; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) nav-shape exit=$$cx_step_rc"; exit $$cx_step_rc
	# site-live-check is the LAST tail line (RULED: SITER-1, #1765; REFUTE-1
	# g16): the post-merge refresh follows a red whose only red step is
	# site-live-check, so that step must run only after every other step has
	# passed — a red storm, or a red tail step before it, never reaches it.
	@$(GATE_LOCK_TRAP) echo "STEP-START $$(date -u +%FT%TZ) site-live"; $(MAKE) site-live-check; cx_step_rc=$$?; echo "STEP-END $$(date -u +%FT%TZ) site-live exit=$$cx_step_rc"; exit $$cx_step_rc
	@rm -f "$(CX_GATE_LOCK)"

# Sequential fallback — useful for debugging output-order issues, sanitizer
# runs that want low concurrency, or environments where `-j` parallelism
# causes resource contention.
test-no-parallel: $(TEST_TARGETS)

# ── test-docs — the DOC PIPELINE (RULED: INT-10) ──────────────────────────────
# The post-merge pipeline is `make test` on the head (delivery grammar §4). On
# 2026-09-13 three of the ten post-merge runs graded heads that could not change
# a compiled test's outcome — two ledger-only heads and the docs half of a
# third — for about two hours of the ONE post-merge runner. INT-10's answer is
# this target: when the head's diff against the last head that PASSED is
# confined to documentation, the runner runs THESE steps instead of the
# whole TEST_TARGETS matrix.
#
# Which paths count is NOT decided here and not in the spec either — it is
# scripts/head_is_docs_only.cx, with scripts/head_is_docs_only_selftest.cx
# beside it, so the list has a test. This target only has to be the pipeline
# that list selects.
#
# The steps are the DOCUMENTATION FLOW and the rows beside it (RULED: CICD-1).
# Every doc check this pipeline used to list one by one — docs-check,
# primer-platform-check, verify-doc-links, verify-doc-blocks,
# verify-readme-blocks — is a target the flow's `check` step runs, beside
# guide-check, and its `assemble` step runs site-check. `docs-flow` in
# --mode=check (generate nothing, check everything, assemble and list the
# site) is the same document `make docs` and the Site workflow run, so the
# three callers can no longer grade three different lists. Beside it:
#
#   docs-flow-gate           the flow document still validates and simulates
#                            to every terminal status (its own fixture; a
#                            TEST_TARGETS row too)
#   spec-freeze-gate         a spec+impl commit carries its recorded ruling
#   ledger-index-check       ledger/README.md still matches the decision store
#   ledger-edit-map-check    every edit map's landed row has its citing commit
#                            in the owning repository's history (1329-a)
#   check-version-consistency  every stamped manifest still matches VERSION
#
# `docs-flow` needs the binary, so the serial `build-vcx` pre-build comes first
# for the same reason it does in `test:` — concurrent sub-makes relinking
# target/cx while a sibling step execs it is the v0.16.0 'Exec format error'
# class — and the flow's own nested makes run `-o build-vcx`
# (docs-src/flow/docs-acts.cx's header).
#
# The LOCK is taken exactly the way `test` takes it. A doc run is still a
# post-merge run: it holds the main checkout, it must not start inside another
# gate, and check-gate-lock's stale detection (`kill -0` on the recorded pid)
# is what releases a killed one. Nothing about INT-10 makes a doc run a second
# concurrent gate.
DOC_TARGETS := docs-flow docs-flow-gate spec-freeze-gate ledger-index-check \
  ledger-edit-map-check check-version-consistency

# ── docs-flow — the documentation flow (RULED: CICD-1) ──────────────────────
# docs-src/flow/docs.flow.cx — generate → check → assemble — run by `cx flow
# run` from the repository root (the env's [?lib] path is relative to it).
# ONE target for its three callers: `make docs` (DOCS_FLOW_MODE=write), the
# doc pipeline above and .github/workflows/site.yml (the default, check).
# --ephemeral: the run id derives from (document, actor, args), so under the
# checkout's durable journal a second identical run would answer [deduped …]
# and do nothing. The record prints; the exit is the CLI's (0 = :done).
# --allow-read: the env's path-form [?lib] charges read (#1539);
# --allow-write: the acts' progress lines; --allow-subprocess: every act is a
# make target underneath.
DOCS_FLOW      := docs-src/flow/docs.flow.cx
DOCS_FLOW_ENV  := docs-src/flow/docs.env.cx
DOCS_FLOW_MODE ?= check
DOCS_FLOW_CAPS := --allow-read --allow-write --allow-subprocess

.PHONY: docs-flow
docs-flow: build-vcx
	@"$(CURDIR)/deps/cx-core-code/vcx/target/cx" flow run $(DOCS_FLOW) --env $(DOCS_FLOW_ENV) \
	  --ephemeral --mode=$(DOCS_FLOW_MODE) $(DOCS_FLOW_CAPS)

# ── docs-flow-gate — the documentation flow's own fixture (RULED: CICD-1,
# RFLOW-1 L104) ──────────────────────────────────────────────────────────────
# scripts/ci_flow_gate.cx docs, the one gate of the repository's flow
# documents (the docs flow gate folded onto it, L104). It reads the REAL
# document through this tree's binary: `cx flow validate`, `cx flow simulate`
# over docs-src/flow/sim/docs/, and one `cx flow run` of the generate act's
# own refusal under the grants `make docs-flow` passes. It is shaped like
# flow-dogfood-gate: a corpus case embeds its document inline, so it cannot
# catch this one rotting. It runs no make target: the flow's acts are the
# doc pipeline's steps, and running them here would nest the doc pipeline
# inside `make test`.
.PHONY: docs-flow-gate
docs-flow-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
docs-flow-gate: build-vcx
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess --allow-clock scripts/ci_flow_gate.cx docs

# ── the private CI/CD flow targets (RULED: PRIVMK-1, RFLOW-1) ─────────────────
# merge-flow-gate, premerge-flow-gate and premerge-flow run the integrator
# protocol's flow documents under flows/. Those documents stay private, so the
# targets, their TEST_TARGETS membership and their selection rows live in
# flows/private-targets.cxd (it replaced flows/private.mk, LANG-1). The block beside TEST_TARGETS reads it. The
# public `cx` carries no such file, so its `make test` never lists them.

# ── release-flow-gate — the release document's own fixture (RULED: RFLOW-1
# L103, L104) ────────────────────────────────────────────────────────────────
# flows/release.flow.cx over flows/sim/release/cases.cxd, graded by the one
# gate program the other flow documents use (scripts/ci_flow_gate.cx):
#   - it validates against flows/release.env.cx;
#   - every terminal status simulates, with the local phases compensated in
#     reverse before the push, and :incomplete with the count after it;
#   - the preflight's own refusal runs for real;
#   - the R2.2 step's library load (RULED: RLOAD-1, #1131) runs for real
#     against staged trees scripts/r22_profile_load_selftest.cx lays out: a
#     libcx-core whose inventory lacks json, one whose cx_features differs,
#     one that cannot be loaded, an absent build library and an absent probe
#     each refuse naming the file; a matching library, and the build's real
#     libcx, pass.
# A real cut tags, pushes and publishes, so the gate simulates it. The
# document, its env, flows/ci-acts.cx and this row are PUBLIC (L96, PRIVMK-1),
# so the front door grades its own release document.
#   - the packages step's dry run (scripts/publish_packages_selftest.cx,
#     cx-private#2043 #2044): wheels + formula from a fixture release, the
#     PyPI same/other-bytes answers, a token-less real run refused, a re-run
#     byte-identical and skipping both wheels, the tap's formula compared.
#   - the public-snapshot step's script (scripts/public_snapshot.cx
#     --self-test, cx-private#2131): fixture repositories, no network — every
#     refusal (a tracked change, a -dev VERSION, a wrong --tag, an unnamed pin,
#     an unallowed key, a moved public main, a tag already public), the
#     cx-private paths left out, the names rewritten and the deps tree
#     re-recorded, and a real fast-forward push read back.
#   - the release flow's own scripts on scratch release roots
#     (scripts/release_flow_selftest.cx, cx-private#2144): a dry tag whose
#     real tag would refuse exits 3 naming each refusal.
.PHONY: release-flow-gate
release-flow-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
release-flow-gate: build-vcx build-extraction-probe
	@CX_BIN="$(CX_BIN)" "$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env --allow-clock scripts/ci_flow_gate.cx release
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env scripts/r22_profile_load_selftest.cx $(EXTRACTION_PROBE) deps/cx-core-code/vcx/target
	@"$(CX_BIN)" --allow-all scripts/publish_packages_selftest.cx
	@"$(CX_BIN)" --allow-all scripts/public_snapshot.cx --self-test
	@"$(CX_BIN)" --allow-all scripts/release_flow_selftest.cx

.PHONY: test-docs
test-docs: export CX_GATE_OWNER := $(shell echo $$PPID)
test-docs:
	@$(MAKE) deps-sync
	@$(call GATE_LOCK_TAKE,make test-docs)
	@$(GATE_LOCK_TRAP) $(MAKE) build-vcx
	@$(GATE_LOCK_TRAP) $(MAKE) -j$(TEST_JOBS) $(OUTPUT_SYNC) $(DOC_TARGETS)
	# The summary line is the shape scripts/gate-status.cx reads under "finished
	# steps" (`: <n> passed`) — a doc run writes no V-test summary, so without
	# this the run reader had nothing to show for a run that had finished every
	# step. The lock is released by the LAST recipe line, as in `test`.
	@echo "test-docs: $(words $(DOC_TARGETS)) passed, 0 failed (doc pipeline — RULED: INT-10)"
	@rm -f "$(CX_GATE_LOCK)"

# ── gate 37.10 — code_diagram / code_tree conformance ────────────
# Runs conformance/code_diagram.cxd through `cx code-diagram` and
# `cx code-tree` with structural-equivalence comparison. An all-SKIP
# run FAILS (RULED: PYE-6) and a missing binary is exit 2 — this tree's
# build or CX_BIN, never PATH (#929).
# #774: this checker is the ONLY gate that sees the ERD attribute-type
# rows and the diagram structure (the roundtrip suites in the eval-fixtures
# step compare trees, not emitted types), and for a long time it was wired
# into NO union target — so a real regression sat green for a whole stream.
# It is in TEST_TARGETS now. CX gate (#922, RULED: PYE-5): the former
# LIBCX_LIB_DIR pin is obsolete — nothing dlopens cxlib any more; the
# gate drives the tree's own cx binary end to end.
.PHONY: test-code-diagram
test-code-diagram: CX_RUNNER ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-code-diagram: build-vcx
	@"$(CX_RUNNER)" --allow-read --allow-write --allow-env --allow-subprocess scripts/check_code_diagram_fixtures.cx

# ── reader parity — ONE READER (RULED: CXF-5, #1521; epic #1522) ──────────
# CX has three doors into the same bytes: the DATA parser (vcx/cx/parser.v,
# which libcx's C ABI exports and the V fixture grader reads through), the
# PYTHON binding over that same libcx, and the PROGRAM reader
# (vcx/cx/program_lexer.v + program_parser.v). #1521 measured them answering
# three different things for one `[title …]` line — a swallow, a refusal, and a
# different refusal — and the only step that noticed was a case COUNT in the
# Python smoke. This step reads the corpus FILES through all three doors and
# fails naming the file and the first divergent case id. It is the standing
# form of CXF-5's rule, and it is in TEST_TARGETS.
#
# NOT a second copy of the cxparse census (parser_units_umbrella_test.v's
# cxparse_full_corpus_diff section since cx-private#1917): that census diffs the
# data and program readers over the `in_cx` SECTIONS of the corpus and locks
# bucket counts. This one reads the `.cxd` documents themselves — the position
# the defect lived in, which no step read.
#
# No `$(JS_CLOSE)` here, deliberately: its `exec … 2>/dev/null` silences the
# recipe shell's stderr for the whole line, and V's test runner reports a failed
# assertion there — a step whose contract is to NAME the file and the divergence
# printed eight lines of build chatter and nothing else until this came off.
.PHONY: reader-parity
reader-parity: build-vcx
	@$(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test vcx/tests/reader_parity_test.v

# ── gate 28.5a — CXPath / XPath 3.1 alignment, CX side (RULED: VC-7, #945) ─
# The half of the old gate 28.5 that needs no Docker and is real new signal:
# every case in conformance/xpath_31_parity.cxd evaluated by THIS tree's cx and
# graded against an expectation DERIVED from that same binary. Before VC-7 those
# 23 cases had no conformance/gates.cxd row and no step read them, so they ran
# NOWHERE while the register showed a gate. Normative reference:
# cx-decisions:spec/02-working/cxpath_alignment.md. In TEST_TARGETS.
.PHONY: test-xpath-parity-cx
test-xpath-parity-cx: CX_RUNNER ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-xpath-parity-cx: build-vcx
	@"$(CX_RUNNER)" --allow-read --allow-write --allow-env --allow-subprocess scripts/check_xpath_parity_fixtures.cx

# ── gate 28.5b — the Saxon-HE cross-check (MANUAL, RULED: VC-7, #945) ─────
# Deliberately NOT in TEST_TARGETS and deliberately NOT automated: it needs
# Docker + network + the third-party saxonica/saxonhe:12 image, so wiring it
# would make `make test` fail or hang on any host without them. It is the only
# implementation-vs-external compliance check in the tree, which is why VC-7
# kept it rather than retiring it. Running it prints the operator recipe and the
# preconditions and exits 2 — it does not "skip cleanly", because a clean skip
# is what let the old breakage sit unexamined for months. The CX side of the
# same corpus is gate 28.5a above and DOES run in every `make test`.
# Full contract: conformance/GATE_REGISTER.md rows 28.5a/28.5b and the header of
# scripts/test_xpath_parity.cx.
.PHONY: test-xpath-parity
test-xpath-parity: build-vcx
	@CX_BIN=$(CURDIR)/deps/cx-core-code/vcx/target/cx $(CURDIR)/deps/cx-core-code/vcx/target/cx --allow-all scripts/test_xpath_parity.cx

# ── v0.8.0 gates 28.6 + 28.9 — Layer-1 binding-API parity ────────────────
# RETIRED (RULED: RS-12, RS-8; #1591 item K3): the four active bindings this
# gate ran (V / Python / Go / Rust, per d-2026-05-22-03) left cx-private whole
# as cx-home/cx-binding-{v,python,go,rust} — `lang/<lang>/binding_api_driver/`
# is gone from this tree, and the step's only inputs with it. cx does not pin
# any binding (no deps.cxd row), so nothing in this repository can drive all
# four any more. No successor runs the FOUR-WAY parity check today: each
# binding repo's own `make check` is deps-check alone (its build is OWED,
# per its own REPORT-REPO.md) and has no per-binding test wired in yet either
# — see RESULTS.md's LETTER. `scripts/test_binding_api_parity.cx` (BAP-1: the cx port),
# `scripts/check_binding_api_jsonl.cx` and `scripts/compile_binding_api_fixtures.cx`
# stay tracked here (registry/repos.cxd: repo=cx, not a binding path) but are
# unwired and unreachable from any Makefile target until a future decision
# gives the front door (`cx`) its own pin on all four to re-drive them.
#
# Pin the Python binding to the freshly-built libcx (vcx/target) so the gate
# tests THIS build, not whatever libcx is installed system-wide. The cxlib
# loader (lang/python/cxlib/cx.py) checks /usr/local/lib and /opt/homebrew/lib
# BEFORE the repo build, so a stale installed libcx.dylib silently shadows the
# fresh one — which is exactly how a pre-`[; …]`-migration install made the
# gate report spurious comment-parse failures. LIBCX_LIB_DIR (loader priority 2)
# wins over the system paths. Go/Rust already pin vcx/target via rpath.
#
# C-level ABI conformance test (Phase 7.74c-abi-c-test). Compiles a
# small C harness against libcx + libcx_arrow under UBSan, then runs
# it. Catches the boundary-surface bugs binding rollouts have surfaced
# (size-header garbage, double-free on Export error, NULL-input
# rejection) at the source instead of via N binding rollouts. See
# spec/03-approved/core/abi.md §1.5 / §2.10 / §2.11 for the surface;
# deps/cx-core-code/tests/abi/c_abi_test.c for what is exercised.
#
# Sanitizer choice: UBSan only by default. Apple clang's AddressSanitizer
# runtime on macOS 26 (Tahoe) deadlocks during AsanInitInternal —
# malloc re-enters the asan interceptor before init completes, the
# spin lock yields forever in StaticSpinMutex::LockSlow. The bug is
# in __sanitizer_mz_malloc → AsanInitFromRtl, present whether or not
# MallocNanoZone is disabled. Until Apple ships a fix or we adopt
# Homebrew LLVM as a build dep, ASan stays disabled here. UBSan
# alone reliably catches the integer-overflow / null-deref / out-of-
# bounds-load classes the boundary surface is most likely to expose.
# To opt back into ASan when running on Linux or with Homebrew clang,
# set ABI_C_TEST_SAN=address,undefined when invoking make.
ABI_C_TEST_BIN := deps/cx-core-code/vcx/target/c_abi_test
ABI_C_TEST_SAN ?= undefined
ifeq ($(UNAME_S),Darwin)
 ABI_LIB_PATH_VAR := DYLD_LIBRARY_PATH
 ABI_ARROW_LIB := deps/cx-core-code/vcx/target/libcx_arrow.dylib
else
 ABI_LIB_PATH_VAR := LD_LIBRARY_PATH
 ABI_ARROW_LIB := deps/cx-core-code/vcx/target/libcx_arrow.so
endif
#
# #984 — the harness also pins the LIBRARY's version stamp against the built
# artifact. The two derived inputs come from the ONE implementation of the rule
# (vcx/Makefile's CX_VERSION / CX_RELEASE, read back through print-%, the #979
# precedent) rather than being re-derived here; the harness independently
# restates what libcx must then report. --no-print-directory: `make -C`
# otherwise brackets the value with Entering/Leaving lines.
MAKE_PRINT_VCX = $(shell $(MAKE) -s --no-print-directory -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx print-$(1) 2>/dev/null | tail -1 | tr -d '[:space:]')
abi-c-test: build-vcx build-lib-arrow
	$(CC) -std=c11 -Wall -Wextra -Werror -g -O1 \
	 -fsanitize=$(ABI_C_TEST_SAN) \
	 -I deps/cx-core-code/include -I $(CXD)/vcx/arrow \
	 deps/cx-core-code/tests/abi/c_abi_test.c \
	 -L deps/cx-core-code/vcx/target -lcx -ldl \
	 -o $(ABI_C_TEST_BIN)
	CX_EXPECT_VERSION='$(call MAKE_PRINT_VCX,CX_VERSION)' \
	 CX_EXPECT_RELEASE='$(call MAKE_PRINT_VCX,CX_RELEASE)' \
	 $(ABI_LIB_PATH_VAR)=deps/cx-core-code/vcx/target $(ABI_C_TEST_BIN) $(ABI_ARROW_LIB)

# test-rust / test-rust-arrow / test-rust-parquet / test-rust-arrow-conformance
# RETIRED with the Rust binding (RULED: RS-12, RS-8; #1591 item K3):
# cx-home/cx-binding-rust now owns lang/rust/, cx does not pin it, and this
# tree has no rustc/cargo target left to drive.

# conform-all now covers EVERY suite in one process (the runner's
# default list was extended at the #795 batch, 2026-08-15 — the
# transparency/chunked/compression/schema/atoms/delimited/yaml/
# conversions suites were previously OUTSIDE every union target, the
# #743-battery unwired-gate class; and the per-suite `conform`
# aggregate fan-out OOM-killed the parallel union with 27 concurrent
# `v run` compiles). The Arrow step rides its own runner/target.
# ── the cheap consistency gates, folded into the development step (#1101) ──
#
# WHY. `make test-vcx` is what sessions and handoff notes call "the exit
# gate", but it is a strict SUBSET of `make test`. Two gates sat RED on
# release/0.18 and survived a release-branch cut because of that:
# guide-check (since #1078 — two zip [fn-doc] examples never backed by a
# fixture) and check-v-fork (since the dynamic-Huffman fork commit).
#
# These six cost seconds each next to the V compiles, so there is no reason
# a development step should skip them. They run against the DEV binary
# test-vcx already built — depending on build-vcx here would drag a whole
# prod relink into the fast step, which is the cost that kept them out.
#
# The expensive gates stay in `make test` alone: test-profile-gate (which
# caught two of the three defects in the #1090 step), check-prod-build,
# docs-check, and the language-binding steps. test-vcx is a BETTER subset
# now, not the full matrix — a wave still exits on `make test`.
.PHONY: test-vcx-gates
test-vcx-gates: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
test-vcx-gates: build-vcx-dev
	@"$(CX_BIN)" --allow-all scripts/check_v_fork_patches.cx
	@"$(CX_BIN)" --allow-all scripts/check_portable_links.cx
	@"$(CX_BIN)" --allow-all scripts/gen_guide/stdlib_docs_check.cx
	@"$(CX_BIN)" --allow-all scripts/gen_guide/directive_docs_check.cx
	@"$(CX_BIN)" --allow-all scripts/stdlib_catalog_gate.cx
	@"$(CX_BIN)" --allow-all scripts/cxer_registry_report.cx --strict

test-vcx: build-vcx-dev test-vcx-gates test-vcx-suite test-vcx-code test-vcx-cmd test-vcx-cx
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-all
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-fmt
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-data-bin-arrow
	# #1134 — see the test-vcx-conform block below. diff.cxd / lint.cxd left
	# conform-all's suite list (34 vacuous PASSes) and are graded by their own
	# runner here, which no `make test` step reached before.
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-diff
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-lint
	# RULED: R5.8 (#860) — the corpus/spec agreement gates run IN THIS STEP now.
	# Both were in TEST_TARGETS but not a test-vcx dependency, so a green full
	# `make test-vcx` never executed them: check-code-spec-consistency sat red
	# from 2026-08-17 (a directive-extractor bug plus an unallowlisted impl
	# anchor) straight through a run recorded as green. A gate in the roster but
	# not in a step that runs is indistinguishable from no gate.
	$(MAKE) check-code-spec-consistency
	$(MAKE) check-code-fixtures
	# RULED: R6.3 (#832) — spec-freeze-gate runs IN THIS STEP now, wired only
	# after R6.1/R6.2 made it green (R5.8's order). It sat in TEST_TARGETS
	# while 13 violations accumulated across six work streams over three days
	# of green test-vcx runs — the discipline did not decay, the feedback loop
	# was disconnected.
	$(MAKE) spec-freeze-gate

# ── test-vcx-conform (RULED: VC-22) — the conformance aggregates, as their
# OWN step. `test-vcx` used to be the single TEST_TARGETS row for the whole V
# side: five ring test steps PLUS these three aggregates. That umbrella made
# ring-precise selection impossible — a change anywhere under vcx/ selected
# all five ring steps, because the gate could only see one node.
#
# TEST_TARGETS now names the five ring steps individually, so
# scripts/test_changed.sh can skip the ones a change cannot reach. These three
# aggregates were the ONLY work the old umbrella contributed that no other
# TEST_TARGETS row already carries (check-code-spec-consistency,
# check-code-fixtures and spec-freeze-gate are their own rows), so they get a
# step rather than being dropped — splitting the umbrella must not narrow the
# release gate by one target.
#
# `test-vcx` itself is UNCHANGED and stays the human entry point: `make
# test-vcx` still runs everything the V side owns in one command.
#
# #1134 — conform-diff / conform-lint are step members now. conform-all's
# runner used to list diff.cxd / lint.cxd and print PASS for all 34 of their
# cases WITHOUT running them (it has no branch for their assertion shape), so
# this step's count included 34 fictions. Dropping the suites from that list
# made the count honest and revealed the other half of the defect: the runner
# that DOES grade them — tests/runners/diff_lint/diff_lint_conform.v, reached
# only through `make -C vcx conform` — was in no `make test` step at all
# (`conform` is invoked by `conform-vcx`, which is not in TEST_TARGETS). The
# vacuous count was therefore standing in for the real gate. Both halves land
# together: the fiction is gone AND the two suites are graded here.
.PHONY: test-vcx-conform
# #1212: this is the DOCUMENT step — conform-all's runner refuses [in-code …]
# fixtures by design (#1134), so conformance/code.cxd (the largest corpus) and
# conformance/stdlib/*.cxd are graded by test-vcx-code's eval step and the
# profile gate, diff/lint by their own runner below, and every other suite by a
# named step. check-conformance-coverage (in TEST_TARGETS) asserts that map on
# every gate; the banner says it so a green here is read for what it covers.
test-vcx-conform: build-vcx-dev
	@echo "test-vcx-conform covers the DOCUMENT suites (conform-all's list) + fmt + data-bin-arrow + diff + lint + streaming-write; code.cxd and stdlib/*.cxd are the eval step's (test-vcx-code, test-profile-gate) — see check-conformance-coverage"
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-all
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-fmt
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-data-bin-arrow
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-diff
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-lint
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-streaming-write

# Convenience wrapper: run the full V suite ONCE, stream live output to a
# log, then print a digest of just the FAIL lines + per-file counts + the
# skipped-with-reason steps (#318 — absent prerequisites, counted separately,
# never failures). Uses `bash -o pipefail` so the recipe exits with the real
# `test-vcx` status (a plain `... | grep` would mask failures behind grep's
# exit code).
.PHONY: test-vcx-summary
test-vcx-summary:
	@bash -o pipefail -c '$(MAKE) test-vcx 2>&1 | tee /tmp/cx-test-vcx.log'; st=$$?; \
	echo "──── failures / skips / counts ────"; \
	grep -iE '^FAIL|[0-9]+ passed, [0-9]+ failed|[0-9]+ errored|^SKIP |step\(s\) SKIPPED' /tmp/cx-test-vcx.log || true; \
	echo "full log: /tmp/cx-test-vcx.log"; exit $$st

# ── V-side unit + fixture-runner suite ────────────────────────────────────
# Runs the entire deps/cx-core-code/vcx/tests/ corpus: the conformance fixture-runners
# (code_*_test.v against conformance/code.txt et al.) plus the per-feature
# unit tests (CXPath axes, [?match], [?modify], atoms, [?def], [?lib]/
# [?const]/lockfile, [?expr], purity, code_diagram/code_tree, the C ABI
# surface, stdlib modules, net/http real-socket behavior, …). Test files are
# named for what they cover — NO version prefix (the single VERSION file is
# the only place a version lives). Wired into TEST_TARGETS via the `test-vcx`
# umbrella above.
# v0.9.0 — the V-impl gate compiles the vcx test corpus under cx's default
# memory model, architecture E (`-gc e`): Perceus RC front line + precise STW vgc
# backstop. CX_GC is overridable (e.g. `make CX_GC='-gc boehm' test-vcx-suite`) to
# A/B against the prior collector. Only the FORK `$(V)` implements `-gc e`; the
# bare-`v` lang/v reference paths below stay on the upstream default.
CX_GC ?= -gc e
# Default DB engines (#520) — mirrors vcx/Makefile CX_ENGINES: the shipped
# artifact carries sqlite + redis, so the test gate compiles the suite with the
# same gates. This makes the $if-gated engine tests (deps/cx-core-code/vcx/code/sql_test.v,
# redis steps) and the engine-dependent conformance fixtures
# (conformance/platform/db.cxd success/denial steps) actually run — the gate
# tests the BEHAVIOR the artifact ships. Override CX_ENGINES='' to gate an
# engine-free build (then db.cxd's engine steps are expected red; see the
# fixture doc-comment).
CX_ENGINES ?= -d cx_db_sqlite -d cx_db_redis
# `v test dir/` compiles EACH `*_test.v` as its own executable. CX_CACHE is EMPTY by default (cx-private#1946, measured 2026-10-16). `-usecache`
# was meant to C-compile each unchanged module once and reuse the object across
# test binaries, but the fork's type-table guard (validate_usecache_type_tables,
# cx-private#864) discards every cached layer whose (idx, name) table is not a
# prefix of the importing program's, and a test that imports `code` matches none:
# `-v` on env_retention_test.v prints "emitting it inline" for all 79 modules,
# cx and code among them. So the cache only ADDED work: after every head move each
# test binary first rebuilt the stale layers (140 s compile cold vs 17 s cache-free
# on env_retention_test.v, 19 s warm), then emitted the modules inline anyway. The
# loop's test-vcx-suite on 3681a9e01: 734 s, compile 5,657 s (eight files at
# 673-705 s each). The whole suite on one box, cache-free then cached (warm for
# the env file only), load 17-20: 68 s / compile 299 s vs 212 s / compile 1,562 s.
# A cached build that a fork fix makes reusable comes back as an explicit A/B:
# `make CX_CACHE=-usecache test-vcx-suite`. check-vcache-soundness proves the
# cache key itself and keeps its own flags.
CX_CACHE ?=
# #318 — a step whose environment prerequisite is absent (e.g. deps/cx-core-code/vcx/target/cx
# not built in a bare out-of-tree checkout) SELF-SKIPS with a named reason via
# vcx/testenv (exit 0, never failing-as-regression) and records the reason in
# this ledger. Plain `v test` suppresses passing-step output, so the digest is
# printed LOUDLY after the run — skips are counted separately, never silently.
#
# ── The ledger is a DIRECTORY, one file per writer (#1013) ───────────────────
# It used to be a single append-target file that test-vcx-suite truncated at
# the top of its own recipe. That is a lost-update race under `make -j`: the
# writers were independent make targets — test-vcx-suite (via the
# vcx/testenv steps it runs), test-vcx-columnar, and (#989 until
# cx-platform-store#144) test-vcx-sqlite — and nothing ordered the truncation
# before the appends. A columnar self-skip that landed BEFORE test-vcx-suite reached its
# `rm -f` was erased, so the digest under-reported. stdout still carried the
# SKIP line, so nothing went fully silent — which is exactly why it could sit
# there: the digest, the surface a reader is told to trust for the count, was
# the only thing wrong.
#
# Two properties fix it, and both are needed:
#
#   (1) NO SHARED WRITE TARGET. Every writer owns one file named after itself
#       and TRUNCATES it (`>`), never appends to a file another writer touches.
#       Concurrency is then irrelevant — there is no interleaving to lose. It
#       also de-duplicates: a step re-run by the classified serial retry below
#       overwrites its own line instead of logging the skip twice.
#
#   (2) A RESET THAT HAPPENS-BEFORE EVERY WRITE. Clearing the directory inside
#       one writer's recipe would reintroduce (1)'s race at directory level, so
#       the reset is its own .PHONY target that every skip-producing step names
#       as a prerequisite. make runs a shared prerequisite exactly once per
#       invocation and completes it before any dependent recipe starts, under
#       -j included — so the ordering is a property of the dependency graph
#       rather than of recipe timing.
#
# The digest merges the directory at read time (`cat` + `wc -l` over the
# merge), which is what the old single-file consumer did to the concatenation
# it was hoping for.
CX_SKIP_DIR := deps/cx-core-code/vcx/target/test-skips.d
# Writers name their own file; `$(call CX_SKIP_FILE,<writer>)` builds the path.
CX_SKIP_FILE = $(CX_SKIP_DIR)/$(1)

# skip-ledger-reset — property (2) above. Ordered before every writer by being
# a prerequisite of each, so it can never race an append. Cheap and idempotent:
# the whole point is that it runs once, early, and is never re-entered.
.PHONY: skip-ledger-reset
skip-ledger-reset:
	@rm -rf $(CX_SKIP_DIR)
	@mkdir -p $(CX_SKIP_DIR)

# ── fixtures-census-reset (#1448, RULED: 1448-a) ────────────────────────────
# The same property, and the same argument, as skip-ledger-reset above. Each
# grader shard writes deps/cx-core-code/vcx/target/fixtures/<shard>.census and
# scripts/fixtures_census.cx sums them into #1026's one `stdlib corpus: …`
# line; a census left over from an EARLIER run would be summed into this one,
# and a total that counts cases nobody graded this run is worse than no total,
# because it is believed. One file per writer, so no writer can lose another's
# line and none can race; the truncation is a prerequisite of the suite rather
# than a line inside one writer's recipe, which is exactly the lost-update the
# skip ledger paid for under `make -j`.
.PHONY: fixtures-census-reset
fixtures-census-reset:
	@rm -rf deps/cx-core-code/vcx/target/fixtures
	@mkdir -p deps/cx-core-code/vcx/target/fixtures

.PHONY: test-vcx-suite
# On a suite failure the recipe retries EXACTLY the steps that failed, each
# under the retry class it belongs to — never a fixed proxy list (#572: the
# old shape retried only the socket steps on ANY failure, so an unrelated
# failure that coincided with green socket retries was mislabeled "load
# flake" and the gate exited 0 on a step nobody re-ran):
#   • a step in SUITE_SERIAL_RETRY (real-socket contention: ephemeral-port /
#     deadline races, each repeatedly proven green in isolation) → one
#     serial retry, same flags;
#   • any step whose -j run died in a C compilation error → one serial
#     retry WITHOUT -usecache (#572: a stale cache layer can inject a
#     duplicate V-runtime symbol, e.g. ___v_thread_wait; cache-free green
#     proves the artifact — the cache-key root fixes LANDED as #700 wave 2
#     (canonical keys, provenance manifests, inline-vs-linked discipline) and
#     #971 removed the muldefs mask; the retry stays as defense-in-depth
#     until a measured run justifies removing it);
#   • anything else → a real failure, no retry, gate stays red.
#   • code_eval_fixtures_test.v was on this roster 2026-08-23 → 2026-09-03 for
#     the "#951 supervise load-race" — which #1228 showed was a deterministic
#     evaluator defect (a monitor [?receive] ignoring deadline=), fixed at
#     6e80897b0; six full gates after the fix retried nothing, so that entry
#     was RETIRED. It is BACK 2026-09-13 (#1432, RULED: 1432-a) for a
#     DIFFERENT cause — the timing / early-exit class below, an exit with no
#     assertion at all, not a case answering wrong. A case that FAILS there is
#     still a real failure: the retry re-runs the step, and a deterministic
#     wrong answer fails again.
SUITE_SERIAL_RETRY := deps/cx-core-code/vcx/tests/env_retention_test.v \
                      deps/cx-core-code/vcx/tests/native_par_lazy_test.v \
                      deps/cx-core-code/vcx/tests/process_pty_test.v \
                      deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v \
                      deps/cx-core-code/vcx/tests/code_eval_fixtures_shards_test.v \
                      deps/cx-core-code/vcx/tests/set_contains_cost_margin_test.v

# ── the grader's SHARDS carry its roster row too (#1448, RULED: 1448-a) ─────
# 1448-a split the eval grading's stdlib walk out of code_eval_fixtures_test.v and
# across code_eval_fixtures_shard_<k>_test.v so the V runner's parallel jobs
# carry it. The #1432 class below is a property of the GRADER, not of the file
# it happened to live in — an early exit with no assertion while a parallel step
# relinks libcx.dylib can happen in any of them — so every shard inherits the
# row. A roster that named only the driver would have silently dropped the
# class for five of six processes; `check-serial-retry-rosters` holds every row
# to an existing file, and `check-fixture-shard-manifest` holds the shard set
# and the manifest to each other. Since cx-private#1917 the shards are child
# processes of ONE binary, code_eval_fixtures_shards_test.v (seven shard files
# were seven full compiles of the interpreter, ~2,800 s of the suite's compile
# on a pin move), so the class is one row: a child that exits early fails the
# runner, and the serial retry re-runs every shard.

# ── http_umbrella_test.v joined the real-socket class (#1445), historical ──
# The post-merge run on ca5cb0996 (2026-09-13 22:48Z–23:09Z) failed ONLY at
# http_umbrella_test.v:1687 test_directive_resource_sees_post_body — "directive
# POST #0 got no response" — with the 15-minute load average at 27 (six
# pre-merge pipelines building after a session restart). The merge under test
# touched the Makefile rosters, bench/repr/run.sh and a ledger page: nothing
# under vcx/ or http. The same file had passed on 1076e6f57 minutes earlier and
# in every run that day; the re-run on the same head (23:11Z–23:53Z, load under
# 5) passed. A real-socket request that gets no response under that load is the
# class the row above already names; the assertion and its timeouts are not
# changed. RETIRED FROM THIS ROSTER (RULED: RS-12, RS-24, #1591 item 20):
# http_umbrella_test.v, http_h2_serve_test.v, http_client_tls_transport_test.v,
# net_dtls_test.v, net_real_socket_test.v and net_udp_read_deadline_test.v left
# with cx-platform-net's leave step — its own CI grades them now, from the
# same pin this tree compiles cxnet from.

# ── connector_live_test.v / connector_webhook_test.v RETIRED FROM THIS ROSTER
# (RULED: RS-12, RS-8, RS-27; #1591 item K3) — deps/cx-core-code/vcx/tests/connector_* left with
# cx-platform-connector's extraction, byte-identical, into the pinned
# repository's own deps/cx-core-code/vcx/tests/. The test still boots `reference/acme/
# acme.mock.cx` — an in-tree [?http-service] — on a loopback port, so it still
# binds a port and contends for one under -j exactly as the http/smtp/imap
# rows above do; a `ships=package` repo carries no V toolchain of its own
# (RS-25), so THE TEST MOVED AND THE STEP DID NOT (the test-sso-interop
# shape): `make test-connector-real` below runs it out of
# deps/cx-platform-connector/vcx/tests/, against this tree's binary, with no
# serial-retry wrapper of its own (the sso/agent step precedent).

# ── The TIMING / EARLY EXIT UNDER LOAD class (#1432, RULED: 1432-a) ─────────
# Two rows above carry this class rather than a socket or a daemon cause. Both
# come from the post-merge run on 5193e3752 (2026-09-13 03:20Z–03:51Z), which
# ran at load averages of 190–218 because two pre-merge pipelines were building
# at -j on the same box. Four steps failed; the two with a class passed their
# serial retry, and these two had none, so the run failed on them:
#
#   • deps/cx-core-code/vcx/code/code_module_umbrella_test.v — test_retry_without_delay_does_not_
#     suspend read `42ms elapsed` against its 40 ms bound. That row is a WALL
#     CLOCK control (it keeps test_retry_backoff_really_suspends's 60 ms floor
#     from being met by any slow evaluator), so under a load of 200 it measures
#     the machine. Nothing in that head's merges (#1394 routes, #1405/#1292,
#     release notes) touches the retry path. The 40 ms bound is NOT loosened —
#     widening it is what would make the pair vacuous (1432-a).
#
#   • deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v — `FAIL [11/66] C: 405943.8 ms,
#     R: 13832.684 ms` with NO assertion text. The grader runs 20+ minutes over
#     4583 fixtures, so a 13.8 s exit is a process that DIED, not a case that
#     answered wrong; the run log shows a parallel step relinking libcx.dylib /
#     cx in the same minute. The same tree's fixtures passed on the branch.
#     The grader now states the cx build identity (the .buildid stamp and its
#     #1056 .writer sidecar) in its first line and re-reads it at its first
#     failure, so a stamp that MOVED between the two reads names a mid-run
#     relink in the grader's own log instead of in a cross-step correlation.
#
# Both keep every assertion they had: the class re-RUNS the step, so a
# deterministic failure fails again on the retry and the run stays red.

# ── The MEMORY GAUGE UNDER LOAD class (#1431, RULED: 1431-a) ────────────────
# The two rosters above hold `v test` steps, matched against the paths the
# suite reports. `repr-guard` is neither — it is its own target running one
# program (bench/repr/run.cx) — so it needs its own roster row, and it needs one for the same
# reason the others do: it is an INSTRUMENT whose reading moves with machine
# load, and a reading is not a regression.
#
# bench/repr measures live bytes ÷ input bytes after a forced collection. The
# ratio was chosen over an RSS or a duration precisely because it survives a
# loaded box (RP-5(a)(ii); measured identical under eight saturating CPU
# burners), and that holds — up to a point far past eight. The post-merge run
# on 984cd3c99 read xml at 8.941x against the 8.35x bound at a load average of
# ~300 (a full-union test-changed at -j12 plus five agents building); the merge
# was LEDGER-ONLY, byte-identical to 469ec08e7, whose run passed the same step
# four hours earlier, and the retry on the same head passed. Under -gc e the
# collection point moves with scheduler pressure, so at that load the gauge
# reports the machine.
#
# The class is therefore ONE serial re-measurement, and it is deliberately
# narrow: only a BOUND EXCEEDANCE re-measures. A driver that exits non-zero, a
# measurement that does not parse, or a second exceedance is a real failure and
# reds the run — the ratchet keeps its teeth, and `BOUND_xml` is NOT re-pinned
# to accommodate a load reading (RP-5: the ratchet is never loosened for a
# regression, and a bound widened for load cannot catch one).
#
# The sibling gauge is cmp-005-fd-streaming-write-bounded-memory (#1364), which
# answered FAIL / PASS / PASS on three runs of identical code until 1364-a moved
# it into a process of its own. It carries no roster row because it is not a
# step: it is one fixture inside the conformance runner, and its isolation fix
# is where its load sensitivity was addressed.
GAUGE_SERIAL_RETRY := bench/repr/run.cx

# The retry ROSTERS above say WHICH steps get a serial retry. This says WHY,
# PER STEP. The emitted line used to read "serial retry (known real-socket
# contention step)" for every step in either roster, which became a false
# statement the moment code_eval_fixtures_test.v joined on 2026-08-23 (its cause
# was then believed to be a supervise load-race — retired with #1228 — and it
# held no socket) and stays false while process_pty_test.v is on it. A log
# line that asserts a single cause for a heterogeneous roster sends whoever
# reads it after a red gate looking in the wrong place.
#
# The default branch is deliberately LOUD rather than a guessed cause: a step in
# a roster with no declared reason still GETS ITS RETRY — the retry mechanism is
# load-bearing and is not weakened here — but the log says the reason is
# undeclared instead of inventing one.
RETRY_REASON_CASE = case "$$rel" in \
	  deps/cx-core-code/vcx/tests/process_pty_test.v) \
	    reason="\#1125 pty master read races under the -j12 suite storm (empty child output); green in isolation and in the prior full run" ;; \
	  deps/cx-core-code/vcx/tests/store_remote_umbrella_test.v) \
	    reason="\#1425 daemon start under the -j12 suite storm (the readiness window expires before the listener line); green in isolation and in every prior full run" ;; \
	  deps/cx-core-code/vcx/tests/connector_live_test.v) \
	    reason="real-socket contention: ephemeral-port / deadline race under -j" ;; \
	  vcx/store/store_admin_plane_test.v|vcx/store/store_grpc_live_test.v|vcx/store/store_lazy_load_test.v) \
	    reason="real-socket contention: live store/grpc endpoint under -j (\#648)" ;; \
	  deps/cx-core-code/vcx/code/code_module_umbrella_test.v) \
	    reason="\#1432 timing under load: test_retry_without_delay_does_not_suspend is a WALL-CLOCK control row (delay=0 must cost < 40 ms) and read 42 ms at load 190-218 while two pipelines built at -j; nothing in that head touched the retry path, and the bound is NOT loosened" ;; \
	  deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v|deps/cx-core-code/vcx/tests/code_eval_fixtures_shards_test.v) \
	    reason="\#1432 early exit under load: the grader runs 20+ minutes over 4583 fixtures, and the failing run exited after 13.8 s with NO assertion while a parallel step relinked libcx.dylib/cx; the step's first line and its first failure now name the cx build identity, so a mid-run relink says so itself" ;; \
	  deps/cx-core-code/vcx/tests/native_par_lazy_test.v) \
	    reason="\#2046 memory row read alone: the N=1 resident peak of a built executable with and without the native [par] loop (bound 5% with one 16 KB page of slack each side, ruling box-2 13:19 ET 11-20) moves in 16 KB pages beside a -j storm (7.08 vs 6.70 MB in the 6-job set, 7.063 vs 6.703 alone x3); the bound is NOT loosened by the retry" ;; \
	  deps/cx-core-code/vcx/tests/set_contains_cost_margin_test.v) \
	    reason="https://github.com/cx-home/cx-private/issues/2105 cost row read under load: the set:contains filter over 1.5x the [=] filter is judged only on runs whose least reads two more reads corroborate (cx-private\#2102); inside the -j12 storm, 14 busy loops of its own on top, 1 of 30 runs corroborated (box-2 94bdbdffd), and alone on a quiet box-2 10 of 10 do (1.37-1.46); the 1.5x bound, the 14 busy loops and the 10-run count are NOT loosened by the retry" ;; \
	  deps/cx-core-code/vcx/tests/env_retention_test.v) \
	    reason="\#1597 memory gauge under load: the bytes twelve connector loads retain over what two retain, read after forced collections, moves with the -gc e collection point under a -j storm (3.6 in the -j28 storm on 7ac722830, 98.4x in the storm on 684a12502, 0.05 idle); the 3.0 bound is NOT loosened" ;; \
	  bench/repr/run.cx) \
	    reason="\#1431 memory gauge under load: live-bytes/input-bytes moves with the -gc e collection point under a -j storm (read 8.941x against 8.35x at load ~300 on a LEDGER-ONLY head byte-identical to one that passed the same step four hours earlier; the retry passed)" ;; \
	  *) \
	    reason="NO REASON DECLARED for this step -- retried anyway; declare it in RETRY_REASON_CASE in the Makefile" ;; \
	esac

# The reason above is the roster's CLASS — why the step is on a retry roster at
# all — printed before the retry runs, so it is not a diagnosis of THIS run. When
# the serial retry fails as well, the class did not apply: say so, or the reason
# line is read as the verdict (31eec7997's tick: code_eval_fixtures_shard_5 failed
# an assertion, array-join-persistent-200k, at load 1.9 in both runs, and the log's
# last header read "#1432 early exit ... with NO assertion").
RETRY_FAILED_LINE = echo "──── the serial retry FAILED as well: $$rel is a REAL failure on this head, not the retry class named above — read its own assertion in the output just above ────"

# The profile gate grades the SAME supervise fixtures as
# code_eval_fixtures_test.v but is not a `v test` step, so no roster above
# reaches it. It used to carry its own serial re-grade class (#1054) for the
# "#951 supervise load-race"; #1228 showed that race was a deterministic
# evaluator defect and fixed it, and the class was RETIRED with #1228 — the
# runner reports every failure once and stays red.

# The cache-free class is NO LONGER A RETRY — it is a DIAGNOSTIC that never
# changes the verdict (#700 wave 2 part ii). It was written when the -usecache
# key was unsound by reputation, so "cache-free green proves the artifact" was
# the best available answer. Part (i) made the key PROVABLY sound
# (make check-vcache-soundness, 16 behavioural probes, red-proven), which
# inverts the conclusion: if a cached build fails where a cache-free build
# passes, the cache produced a failure the soundness gate did not catch. That
# is a gate ESCAPE — the single most valuable signal this tree can emit about
# the cache — and turning it green is how it stays hidden.
#
# This is not hypothetical. 2026-08-25, rolling -usecache onto the first
# NON-TEST binary build surfaced `ld: symbol(s) not found` for
# builtin__closure__closure_init: three mechanisms each assumed the closure
# runtime was inside builtin.o while it was in no object at all (fork fix
# 46f1be51d5, gate probe H11). A verdict-flipping retry on that step would
# have reported green and the defect would still be in the tree.
#
# So the cache-free run still HAPPENS — it is the classifier, and its outcome
# is the diagnosis — but `st` is never cleared by it:
#   cache-free PASSES  → GATE ESCAPE, loud, red, with the capture recipe;
#   cache-free FAILS   → an ordinary real failure, red.
# The serial-retry (socket / pty) class is untouched and still flips its
# verdict: those steps hold real sockets and their flakiness is environmental,
# not a statement about compiler correctness.
# NOTE for editors: this is a make VARIABLE, so a bare `#` starts a make
# comment and silently truncates the line it is on (measured while writing
# this: the banner became `GATE ESCAPE (`). Issue numbers here must be
# written `\#700`, the same idiom RETRY_REASON_CASE above uses for `\#1125`.
# ── SKIP-UNUSED ESCAPE PROBE (\#1337) ────────────────────────────────────────
# The cache-free re-run above is the right classifier for a step that runs
# WITH $(CX_CACHE). It is the wrong one for a `$(V) ... run` gate, and that
# distinction is the whole of \#1337's second ask.
#
# `VFLAGS_VCX := -cc cc -path ...` carries NO -usecache, and has not since the
# single commit that ever wrote that line. So when address-baseline-gate died
# on `call to undeclared function 'string_runes'`, the cache was off in the
# failing run AND in the "cache-free" re-run the issue reports as a
# discriminator — the same command twice, which makes its greenness a NON-
# REPRODUCTION rather than a discriminator. A cache-free re-run of these gates
# differs from the failing run in NOTHING, which is exactly why ask 2's first
# option was declined. That reasoning was right about the cache and wrong
# about the remedy.
#
# What IS on for every one of these builds is -skip-unused: for the C backend
# and any build that is not -build-module, V sets skip_unused unconditionally
# (third_party/v/vlib/v/pref/pref.v, the `res.backend == .c` block). Pruning a
# symbol the translation unit still references is precisely this failure
# class, and the fork already carries two patches in it — upstream's
# "markused: fix undeclared C identifier for alias array type" (5f6bc5ab07)
# and CX's own use_cache interface mitigation in vlib/v/markused/markused.v,
# whose comment reads "the wrapper references an undeclared function -> C
# error". Neither covers a cache-free program TU.
#
# STATE THIS PLAINLY: markused is the best-supported hypothesis for that
# symptom, NOT a measured cause. It has not reproduced since. This probe
# exists so the NEXT occurrence names itself instead of costing another full
# verification cycle, which is what \#1337 says the first one cost.
#
# Discipline, identical to CACHE_ESCAPE_PROBE: the verdict STAYS RED either
# way. The re-run is the classifier, never a retry, and it only happens when
# the log actually carries a C symbol-level failure — re-running the whole
# graph on an ordinary red (a moved address) would cost a full rebuild and
# classify nothing. scripts/classify_v_build_failure.cx owns that decision and
# self-tests it.
# NOTE for editors: this is a make VARIABLE, so a bare `#` starts a make
# comment and silently truncates the line it is on. Issue numbers here must be
# written `\#1337`, the same idiom CACHE_ESCAPE_PROBE above uses.
SKIP_UNUSED_ESCAPE_PROBE = \
	if $(TOOL_CX) --allow-all scripts/classify_v_build_failure.cx "$$log"; then \
	  echo "──── -no-skip-unused DIAGNOSTIC (verdict stays RED; classifying only) ────"; \
	  if eval "$$SU_RERUN" > "$$log.noskip" 2>&1; then \
	    echo "════ SKIP-UNUSED ESCAPE (\#1337): FAILED with -skip-unused, PASSES with -no-skip-unused ════"; \
	    echo "     markused pruned a symbol the generated translation unit still references."; \
	    echo "     DO NOT re-run to get green, and do not add -no-skip-unused to the gate:"; \
	    echo "     that hides a real codegen defect behind a slower build."; \
	    echo "     Capture and file against \#1337:"; \
	    echo "       - $$log        (the pruned failure, with the undeclared symbol)"; \
	    echo "       - $$log.noskip (the same build, nothing pruned)"; \
	    echo "     Then add the reproducer to third_party/v as a markused regression test."; \
	  else \
	    echo "──── real failure, not a markused artifact (fails with -no-skip-unused too) ────"; \
	  fi; \
	else \
	  echo "──── ordinary red: no C symbol-level failure in $$log, so no re-run ────"; \
	fi; \
	exit 1

CACHE_ESCAPE_PROBE = \
	if [ -z "$(strip $(CX_CACHE))" ]; then echo "──── real failure (CX_CACHE is empty: no module cache in force to blame): $$rel ────"; else \
	echo "──── cache-free DIAGNOSTIC (verdict stays red; classifying): $$rel ────"; \
	if $(V) -cc cc $(CX_GC) $(CX_ENGINES) test "$$rel"; then \
	  echo "════ GATE ESCAPE (\#700): $$rel FAILED under $(CX_CACHE) and PASSES cache-free ════"; \
	  echo "     The module cache produced a failure make check-vcache-soundness does not catch."; \
	  echo "     DO NOT re-run to get green. Capture and file against \#700:"; \
	  echo "       - $$log (the cached failure)"; \
	  echo "       - make check-vcache-soundness   (expect green — that is the point: a hole)"; \
	  echo "       - the failing cc/ld symbols, and the cache namespace for this step"; \
	  echo "     Then add a probe to scripts/vcache_soundness_gate.sh that goes RED on it."; \
	else \
	  echo "──── real failure, not a cache artifact (fails cache-free too): $$rel ────"; \
	fi; \
	fi; \
	st=1

# A retry roster is matched against the step paths the suite REPORTS, so a
# row naming a file that no longer exists matches nothing and silently
# disables its retry class — the class stops applying and the gate looks
# unchanged. That is the vacuous-gate failure mode, and here it would
# disable a mitigation while the gate looks unchanged (it absorbed the
# "#951 supervise load-race" for five months — a defect, #1228, not noise).
# Consolidation (#700) deletes step files by design, so this is now a live
# hazard rather than a theoretical one: assert every roster row exists,
# before the suite runs.
#
# GAUGE_SERIAL_RETRY (#1431) is checked here on the same terms: its row is not
# a `v test` step path but the program `repr-guard` runs, and a row naming a
# script that moved would silently disable that class exactly as a stale test
# path does. Every roster the tree has is bound by this one target.
#
# And every row DECLARES WHY (FIX-1, #1597): RETRY_REASON_CASE's default arm
# still retries a row with no reason, loudly, but a loud line in a failed run's
# log is found after the run failed. The post-merge run on 684a12502 printed
# "NO REASON DECLARED" for env_retention_test.v, which had joined
# SUITE_SERIAL_RETRY (5672a1d2e) without its row here. A roster row whose
# reason is the default arm is refused BEFORE the suite runs, beside the
# missing-file refusal.
.PHONY: check-serial-retry-rosters
check-serial-retry-rosters:
	@missing=""; undeclared=""; \
	for t in $(SUITE_SERIAL_RETRY) $(CODE_SERIAL_RETRY) $(GAUGE_SERIAL_RETRY); do \
	  [ -f "$$t" ] || missing="$$missing $$t"; \
	  rel=$$t; $(RETRY_REASON_CASE); \
	  case "$$reason" in "NO REASON DECLARED"*) undeclared="$$undeclared $$t" ;; esac; \
	done; \
	if [ -n "$$missing" ]; then \
	  echo "check-serial-retry-rosters: retry roster names file(s) that do not exist —"; \
	  echo "  a row matching no step silently disables its retry class:"; \
	  for t in $$missing; do echo "    $$t"; done; \
	  echo "  fix the roster in Makefile (SUITE_SERIAL_RETRY / CODE_SERIAL_RETRY / GAUGE_SERIAL_RETRY)."; \
	  exit 1; \
	fi; \
	if [ -n "$$undeclared" ]; then \
	  echo "check-serial-retry-rosters: retry roster row(s) with NO declared reason —"; \
	  echo "  the retry would print 'NO REASON DECLARED' in a failed run's log:"; \
	  for t in $$undeclared; do echo "    $$t"; done; \
	  echo "  declare each in RETRY_REASON_CASE in the Makefile (the issue and the class)."; \
	  exit 1; \
	fi; \
	echo "check-serial-retry-rosters OK — every retry-roster row names an existing step and declares its reason"

# ── check-fixture-shard-manifest (#1448, RULED: 1448-a) ─────────────────────
# The same shape, one level down. 1448-a partitions the module corpus —
# conformance/{stdlib,platform,x,xap}/*.cxd plus extended.cxd and
# xml_codec.cxd — across the grader's shard test files so the V runner's
# parallel jobs carry a walk that was the run's 16-29 minute critical path. The partition introduces
# exactly one new failure mode — a corpus file in NO shard is graded by nothing
# while every step stays green — and this refuses it, together with a file in
# two shards, a row naming a file that does not exist, a shard row naming a
# test file that does not exist, and a shard test file with no manifest row.
# It also runs scripts/run_fixture_shards_selftest.cx (no compile, ~1 s): the
# wrapper's resolution on a synthetic tree, including cx-private#1917's shape —
# every shard row names ONE test file, which `make fixtures` launches once.
.PHONY: check-fixture-shard-manifest
check-fixture-shard-manifest:
	@$(TOOL_CX) --allow-read --allow-write scripts/check_fixture_shard_manifest.cx
	@$(TOOL_CX) --allow-all scripts/run_fixture_shards_selftest.cx
	@$(TOOL_CX) --allow-all scripts/fixture_files_for_branch_selftest.cx

# ── fixtures (#1448, RULED: 1448-a) — the grader's ONE-COMMAND form ─────────
# Before the shard split a pre-merge pipeline graded the corpus with one line
# and read the census off its stdout. The corpus is now graded by the driver
# plus the shards, so this target is that line: all of them in parallel under
# the pipelines' own flags (`-cc cc -gc e -d cx_db_sqlite -d cx_db_redis` —
# without the two engine defines db.cxd's cases 010-023 fail by construction),
# each one's output printed in manifest order, and the aggregated
# `stdlib corpus: …` census line last. No build prerequisite, exactly as the
# direct invocation had none: the grader links the `cx` module as SOURCE and
# only READS deps/cx-core-code/vcx/target/cx's build-identity stamp (#1432).
#
# #1513: `make fixtures FIXTURE_FILES="conformance/xap/xap-on.cxd …"` grades
# only the named corpus files, each through the shard that owns it, and prints
# the census restricted to them under one `FIXTURE-FILES=` line. A name no
# shard owns FAILS the step. Unset, the target is what it was — which is what
# the post-merge run, and any branch touching the grader, deps/cx-core-code/vcx/code/,
# stdlib/*.cx or the V pin, keeps running (INT-5, INT-21). The selection for a
# branch is `cx --allow-read --allow-write --allow-subprocess --allow-env scripts/fixture_files_for_branch.cx origin/release/0.18`.
FIXTURE_FILES ?=
.PHONY: fixtures
fixtures:
	@FIXTURE_FILES="$(FIXTURE_FILES)" TOOL_CX="$(TOOL_CX)" $(TOOL_CX) --allow-all scripts/run_fixture_shards.cx

# ── check-no-nested-make (#1520) ──────────────────────────────────────────────
# No step of the suite may spawn a nested `make test`. Measured twice on
# 2026-09-17: inside a SELECTED run a child `make test` started 72 minutes into
# `test-vcx-suite` and ran the whole TEST_TARGETS union for an hour and a half,
# and in the second sighting it wrote the machine-wide gate lock and failed the
# release's own run at check-gate-lock in five seconds.
#
# The probe runs a SUITE_FILES selection with `make` shadowed by a shim that
# records every argv and REFUSES a `test` goal, then asserts none asked for one.
# `NESTED_MAKE_SUITE_FILES` names the selection (default: the three
# subprocess-heavy files); `NESTED_MAKE_KEEP=1` leaves `argv.log` behind.
#
# DELIBERATELY NOT IN TEST_TARGETS, and the reason is the defect itself: this
# target RUNS `test-vcx-suite`, so inside `make test` it would nest a suite in
# the matrix — the shape #1520 is about. It is a step the integrator or an agent
# runs on purpose, and under a full-union selection it names the spawner in one
# line of its own log.
NESTED_MAKE_SUITE_FILES ?=
NESTED_MAKE_KEEP ?=
.PHONY: check-no-nested-make
check-no-nested-make: build-vcx
	@deps/cx-core-code/vcx/target/cx --allow-read --allow-write --allow-subprocess --allow-env \
	  scripts/check_no_nested_make.cx \
	  $(if $(NESTED_MAKE_SUITE_FILES),--suite-files="$(NESTED_MAKE_SUITE_FILES)",) \
	  $(if $(NESTED_MAKE_KEEP),--keep,)

# #700 consolidation absorbs a step file's tests into an umbrella and REMOVES
# the original; every fix made to the umbrella afterwards then lives only
# there. So a restored original is a loaded gun: regenerating from it
# re-derives the section from pre-absorption bytes and drops those fixes with
# no diagnostic (#1012). `audit all` asserts the one-way rule across every
# manifest — no live row an umbrella already carries, no absorbed original
# back in the tree — which is a standing property of the tree, not just of a
# regeneration, so it belongs in the gate and not only in the driver.

# ── check-bare-head-calls (cx-private issue 1730; RULED: STREAM-1, BARE-1) ──
# BARE-1 made a bare head data, and two tooling programs kept calling their
# defs bare: bench/parallel-alloc/measure.cx timed nothing ([timed-run …],
# [best-of …]) and scripts/consolidate_tests.cx never read a declaration's
# attach block ([not [is-attach …]]). The selftest runs each as its callers
# do and reads what only a call answers: a measured child, a deduped helper.
.PHONY: check-bare-head-calls
check-bare-head-calls: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
check-bare-head-calls:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess --allow-clock scripts/bare_head_calls_selftest.cx
.PHONY: check-consolidation-manifests
check-consolidation-manifests:
	@scripts/consolidate_tests.sh audit all
	@$(TOOL_CX) --allow-all scripts/consolidate_tests_selftest.cx

# ── #1212: every conformance suite is claimed by a named step ────────────────
.PHONY: check-conformance-coverage
check-conformance-coverage:
	@$(TOOL_CX) --allow-read --allow-env scripts/check_conformance_coverage.cx

# ── #1272 (RULED: 1272-a1): the §1.2 feature runtime contract has a REVISION ──
# The gate refuses a tree whose §1.2 normative body moved without the author
# saying which kind of move it was (a bump, or an editorial re-pin), and refuses
# a drift between the spec's declaration and the V constant generated from it.
# `-repin` is the deliberate act that records the decision; `-regen` only
# refreshes the generated constant.
# RETIRED from TEST_TARGETS (RULED: RS-12, RS-8, RS-7, RS-20; #1591 item K3):
# scripts/check_contract_revision.sh and scripts/gen_contract_revision.sh left
# with cx-platform-xap's extraction -- xap's OWN contract revision, checked
# and regenerated against xap's own tree there, not this Makefile's targets.
#
# .PHONY: contract-revision-regen contract-revision-repin
# contract-revision-regen:
# 	@bash scripts/gen_contract_revision.sh
#
# contract-revision-repin:
# 	@bash scripts/gen_contract_revision.sh --repin
#
# BACK IN TEST_TARGETS (cx-platform-xap#34): the CHECK runs here again, out of
# the pin, against THIS front door's VERSION. Retired, nothing the release ran
# read the toolchain stamp, and pkg-seal wrote toolchain=0.18.0-pre.1 into
# every package the 0.18.0 binary sealed. It refuses a stamp
# (deps/cx-platform-xap/vcx/xap/xap_contract_revision.v) that differs from
# VERSION, and a §1.2 body moved without a bump or re-pin. Regenerating stays
# xap's own act (`make contract-revision-regen` in that repository).
.PHONY: check-contract-revision
check-contract-revision:
	@test -f deps/cx-platform-xap/scripts/check_contract_revision.sh || { echo "check-contract-revision: deps/cx-platform-xap is not there — run \`make deps-sync\`" >&2; exit 2; }
	@cd deps/cx-platform-xap && CX_FRONT_DOOR_ROOT='$(CURDIR)' CX_BIN='$(TOOL_CX)' bash scripts/check_contract_revision.sh

# ── #1216: the wall-clock step ──────────────────────────────────────────────
# vcx/timing/*_test.v hold the assertions whose SUBJECT is elapsed time (boot
# budget, zero-wait polls). They sit BESIDE deps/cx-core-code/vcx/tests/ because `v test <dir>`
# recurses into every subdirectory except `testdata`, and they run serially
# from the `test:` tail after the -j fan-out drains — the same quiet context
# the profile gate gets. A red here is a real regression: nothing else is
# running. Not in the -j union (filtered out in `test:`); `test-no-parallel`
# runs it in TEST_TARGETS order.
test-vcx-timing: build-vcx-dev
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test deps/cx-core-code/vcx/timing/

# SUITE_FILES (#1516, RULED: RUN-1) — what `v test` is pointed at. The default
# is the DIRECTORY, so `make test-vcx-suite`, `make test` and every exit run are
# the union they have always been. `scripts/test_changed.sh` overrides it with
# the test files whose own path, an imported vcx/ module, or the corpus shard
# that grades a changed module actually moved: one row over 76 files and 35
# minutes was the pace of every post-merge run. The retry classifier below reads
# the SAME log and is indifferent to how many files produced it.
SUITE_FILES ?= deps/cx-core-code/vcx/tests/

test-vcx-suite: build-vcx-dev build-vcx-kit check-serial-retry-rosters check-fixture-shard-manifest fixtures-census-reset skip-ledger-reset
	@$(JS_CLOSE) log=deps/cx-core-code/vcx/target/test-suite-run.log; stf=deps/cx-core-code/vcx/target/test-suite-status; \
	{ $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(SUITE_FILES) 2>&1; echo $$? > $$stf; } | tee $$log; \
	st=$$(cat $$stf); \
	if [ $$st -ne 0 ]; then \
	  failed=$$(grep -aE '^FAIL ' $$log | grep -aoE '[^ ]+_test\.v$$' | sort -u); \
	  want=$$(grep -aE '^Summary for all V _test\.v files: [0-9]+ failed,' $$log | tail -1 | sed -E 's/[^0-9]*([0-9]+) failed.*/\1/'); \
	  have=$$(printf '%s\n' $$failed | grep -c '_test\.v$$' || true); \
	  if [ -n "$$want" ] && [ "$$have" -ne "$$want" ]; then \
	    echo "retry classifier: extracted $$have failed step(s) but the suite summary says $$want — refusing the partial retry roster (binary-log suppression class)"; \
	    exit 1; \
	  fi; \
	  if [ -n "$$failed" ]; then \
	    st=0; \
	    for t in $$failed; do \
	      rel=$${t#$(CURDIR)/}; \
	      case " $(SUITE_SERIAL_RETRY) " in \
	        *" $$rel "*) \
	          $(RETRY_REASON_CASE); \
	          echo "──── serial retry ($$reason): $$rel ────"; \
	          $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test "$$rel" || { st=1; $(RETRY_FAILED_LINE); } ;; \
	        *) \
	          if grep -aq 'C compilation error' $$log; then \
	            $(CACHE_ESCAPE_PROBE); \
	          else \
	            echo "──── real failure (no retry class applies): $$rel ────"; st=1; \
	          fi ;; \
	      esac; \
	    done; \
	    if [ $$st -eq 0 ]; then \
	      echo "──── every failed step passed on its classified SERIAL retry (socket / pty steps) ────"; \
	    fi; \
	  fi; \
	fi; \
	skips=$$(cat $(CX_SKIP_DIR)/* 2>/dev/null); \
	if [ -n "$$skips" ]; then \
	  echo "──── $$(printf '%s\n' "$$skips" | wc -l | tr -d ' ') step(s) SKIPPED with a named reason (absent prerequisite, counted separately — NOT failures) ────"; \
	  printf '%s\n' "$$skips"; \
	fi; \
	if [ "$(SUITE_FILES)" = "deps/cx-core-code/vcx/tests/" ]; then \
	  $(TOOL_CX) --allow-read --allow-write scripts/fixtures_census.cx || st=1; \
	else \
	  echo "test-vcx-suite: SELECTED run (SUITE_FILES=$(SUITE_FILES)) — NO whole-corpus census, and this line is here so nobody reads one into it. The census sums the grader shards, only the union runs all of them, and \`make test\` plus every exit run are still the union (#1516)."; \
	fi; \
	exit $$st

# White-box unit tests that live INSIDE the `code` module (deps/cx-core-code/vcx/code/*_test.v) —
# they exercise unexported internals (e.g. store_cxpack_flush / store_put_canonical
# / the object-graph persistence) that the black-box deps/cx-core-code/vcx/tests/ corpus cannot
# reach. `v test` only runs the directory it is given, so deps/cx-core-code/vcx/tests/ does not pull
# these in; this dedicated target wires the in-module suite into the gate (under
# the same default -gc e memory model as test-vcx-suite).
#
# Same classified-retry contract as test-vcx-suite (#648: this target had NO
# retry class, so a live-socket step flaking under -j parallel load failed the
# umbrella with no re-run — store_admin_plane_test.v, repeatedly green in
# isolation, is the proven case).
#
# store_grpc_parity_test.v was dropped from this roster 2026-08-24: the file
# has not existed since abaea9b9b retired the store HTTP data plane, so the row
# matched no step and was doing nothing. check-serial-retry-rosters (below)
# is what found it, and is what stops the next one.
#
# code_module_umbrella_test.v joined 2026-09-13 (#1432, RULED: 1432-a) under
# the "timing / early exit under load" class documented beside the rosters
# above — its wall-clock control row read 42 ms against 40 ms at a load average
# of 200. No bound moved.
# store_admin_plane_test.v, store_grpc_live_test.v and store_lazy_load_test.v
# RETIRED from this roster (RULED: RS-12, RS-8; #1591 item K3): vcx/store/ left
# with the extraction of cx-platform-store; check-serial-retry-rosters would
# otherwise refuse these three rows as naming files that no longer exist here
# (the same shape check-inmodule-test-roster's directory check catches for
# CODE_TEST_DIRS above). The repository's own gate carries whatever retry
# discipline these tests still need.
CODE_SERIAL_RETRY := deps/cx-core-code/vcx/code/code_module_umbrella_test.v

# I3 module split (#651/#516): the in-module tests now live in TWO
# modules — vcx/code (Ring 1) and vcx/platform (Ring 2, where the
# store/journal/grpc/service subjects moved). One step runs both.
.PHONY: test-vcx-code
# CODE_TEST_DIRS — the directories whose in-module tests this step runs. RS-24
# (owner D28a) splits vcx/platform into one V module per V product, each in
# its own vcx/<m>/ (registry/repos.cxd `vmodule=`), and a product's white-box
# tests move with it. `v test` runs only what it is given, so every product
# directory is listed here — check-inmodule-test-roster refuses a declared
# vmodule missing from the list — and a directory with no test yet costs
# nothing: V reports "0 total" and exits 0. A `status=extracted` vmodule is
# the opposite failure mode and check-inmodule-test-roster exempts it: the
# directory does not exist here any more (its whole product, code and
# in-module test, moved to the repository — `deps/<repo>/vcx/<m>/`), and a
# MISSING path mixed into one `v test a/ b/ missing/` invocation makes V
# print its usage banner and exit 0 having run NOTHING — a silent-pass, not
# a red, and worse than the "0 total" case this comment used to rely on
# (found removing cx-platform-db's vcx/cxdb/, RULED: RS-12, RS-8, #1591 item
# K3). The extracted product's own `v test` runs from the pin, same as its
# `cx corpus`.
#
# vcx/code/ itself LEFT WHOLE with cx-core-code (K7a, RULED: RS-12, RS-7), the
# same shape as every other extracted vmodule above -- but unlike those, this
# tree keeps grading it FROM THE PIN rather than dropping the entry: RS-32
# left "cx-core-code runs its own in-module gate" open (no gate of its own
# exists there yet), so until it does, `deps/cx-core-code/vcx/code/` is this
# step's one directory, the same way mail's real-socket tests grade from
# their pins. Repoint (or drop, once cx-core-code ships its own gate) then.
CODE_TEST_DIRS := deps/cx-core-code/vcx/code/
test-vcx-code: build-vcx-dev check-serial-retry-rosters
	@$(JS_CLOSE) log=deps/cx-core-code/vcx/target/test-code-run.log; stf=deps/cx-core-code/vcx/target/test-code-status; \
	{ $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(CODE_TEST_DIRS) 2>&1; echo $$? > $$stf; } | tee $$log; \
	st=$$(cat $$stf); \
	if [ $$st -ne 0 ]; then \
	  failed=$$(grep -aE '^FAIL ' $$log | grep -aoE '[^ ]+_test\.v$$' | sort -u); \
	  want=$$(grep -aE '^Summary for all V _test\.v files: [0-9]+ failed,' $$log | tail -1 | sed -E 's/[^0-9]*([0-9]+) failed.*/\1/'); \
	  have=$$(printf '%s\n' $$failed | grep -c '_test\.v$$' || true); \
	  if [ -n "$$want" ] && [ "$$have" -ne "$$want" ]; then \
	    echo "retry classifier: extracted $$have failed step(s) but the suite summary says $$want — refusing the partial retry roster (binary-log suppression class)"; \
	    exit 1; \
	  fi; \
	  if [ -n "$$failed" ]; then \
	    st=0; \
	    for t in $$failed; do \
	      rel=$${t#$(CURDIR)/}; \
	      case " $(CODE_SERIAL_RETRY) " in \
	        *" $$rel "*) \
	          $(RETRY_REASON_CASE); \
	          echo "──── serial retry ($$reason): $$rel ────"; \
	          $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test "$$rel" || { st=1; $(RETRY_FAILED_LINE); } ;; \
	        *) \
	          if grep -aq 'C compilation error' $$log; then \
	            $(CACHE_ESCAPE_PROBE); \
	          else \
	            echo "──── real failure (no retry class applies): $$rel ────"; st=1; \
	          fi ;; \
	      esac; \
	    done; \
	    if [ $$st -eq 0 ]; then \
	      echo "──── every failed step passed on its classified SERIAL retry (socket / pty steps) ────"; \
	    fi; \
	  fi; \
	fi; exit $$st

# test-vcx-cxstore RETIRED (RULED: RS-12, RS-8; #1591 item K3): vcx/cxstore/
# left whole with the extraction of cx-platform-store — the content-addressed
# object store internals this target's `v test vcx/cxstore/*_test.v` glob
# graded (pack/seqtree/bloom/index/gc/reflog/repo/planner/retention/mmap/
# compression + the cx adapter + round-trip). A directory-glob target left
# pointing at a directory that no longer exists is not the CODE_TEST_DIRS
# silent-pass shape (a `v test path/*_test.v` glob that matches nothing is a
# build error, not a quiet 0), but it is still dead: the repository's own gate
# grades these tests now, from the same pin this tree compiles cx-platform-
# store from. Dropped from TEST_TARGETS below; the target itself removed.

# The in-module Ring-0 test roster (#1209). Listed EXPLICITLY, never globbed:
# vcx/cx/parser_multidoc_test.v segfaults under the shipped `-gc e` model
# (module-internal-test-only RC double-free of the multi-doc Document tree;
# production paths and external-linkage tests are green) — that exclusion is
# #737, and it is why this cannot be `test vcx/cx/`.
#
# An explicit list with no guard ROTS: between I2 and #1209 three tests were
# added here and named by no step, so they ran nowhere for months — including
# name_pool_contract_test.v, which is #1178's parser-quadratic contract. The
# roster is a variable and `check-inmodule-test-roster` now fails on any
# vcx/cx/*_test.v that is in neither list, so the next addition cannot be
# forgotten silently. Delete both lists and glob the directory when #737 closes.
CX_INMODULE_TESTS := $(CXD)/vcx/cx/parse_long_run_budget_test.v $(CXD)/vcx/cx/program_node_size_test.v $(CXD)/vcx/cx/node_hash_buffer_219_test.v $(CXD)/vcx/cx/nh_sha256_hw_test.v $(CXD)/vcx/cx/convert_stale_stack_464_test.v $(CXD)/vcx/cx/doc_own_422_test.v $(CXD)/vcx/cx/emit_node_bin_to_test.v $(CXD)/vcx/cx/parse_view_422_test.v $(CXD)/vcx/cx/def_param_list_cap_test.v $(CXD)/vcx/cx/float_format_alloc_test.v $(CXD)/vcx/cx/hash_parse_alloc_422_test.v $(CXD)/vcx/cx/parse_data_node_bytes_104_test.v $(CXD)/vcx/cx/parse_data_node_inline_bufs_104_test.v $(CXD)/vcx/cx/program_token_cap_small_test.v $(CXD)/vcx/cx/program_directive_fmt_test.v $(CXD)/vcx/cx/program_interior_comments_test.v $(CXD)/vcx/cx/program_layout_test.v $(CXD)/vcx/cx/program_fmt_guard_test.v $(CXD)/vcx/cx/program_emit_head_ascription_test.v $(CXD)/vcx/cx/program_for_comp_fmt_test.v $(CXD)/vcx/cx/directive_emit_surface_test.v $(CXD)/vcx/cx/anchor_resolve_test.v $(CXD)/vcx/cx/numeric_exact_fast_test.v $(CXD)/vcx/cx/atom_test.v $(CXD)/vcx/cx/token_golden_test.v $(CXD)/vcx/cx/version_stamp_test.v $(CXD)/vcx/cx/html_url_codec_test.v $(CXD)/vcx/cx/span_jump_test.v $(CXD)/vcx/cx/feature_compat_test.v $(CXD)/vcx/cx/name_pool_contract_test.v $(CXD)/vcx/cx/schema_extensions_test.v $(CXD)/vcx/cx/node_api_test.v $(CXD)/vcx/cx/compound_key_decode_test.v $(CXD)/vcx/cx/numeric_exact_big_test.v $(CXD)/vcx/cx/numeric_exact_binary_test.v $(CXD)/vcx/cx/numeric_exact_fix_test.v $(CXD)/vcx/cx/lint_l012_pred_test.v $(CXD)/vcx/cx/err_flag_test.v $(CXD)/vcx/cx/map_replace_present_test.v $(CXD)/vcx/cx/map_valued_chunks_test.v $(CXD)/vcx/cx/map_grow_lookup_test.v $(CXD)/vcx/cx/bytes_one_form_test.v $(CXD)/vcx/cx/bytes_octets_test.v $(CXD)/vcx/cx/bytes_parts_test.v $(CXD)/vcx/cx/pvec_test.v $(CXD)/vcx/cx/regex_re2_cursor_test.v $(CXD)/vcx/cx/regex_re2_linear_time_test.v $(CXD)/vcx/cx/parser_json_scratch_test.v $(CXD)/vcx/cx/json_parse_bytes_test.v $(CXD)/vcx/cx/canonical_leaves_value_test.v $(CXD)/vcx/cx/parse_alloc_test.v $(CXD)/vcx/cx/emit_bin_alloc_test.v $(CXD)/vcx/cx/program_bin_test.v $(CXD)/vcx/cx/text_hash_doc_test.v $(CXD)/vcx/cx/text_hash_lane_422_test.v $(CXD)/vcx/cx/node_hash_doc_test.v $(CXD)/vcx/cx/bin_to_doc_alloc_test.v $(CXD)/vcx/cx/float_read_test.v $(CXD)/vcx/cx/map_shape_test.v $(CXD)/vcx/cx/fn_compound_flag_test.v $(CXD)/vcx/cx/node_size_test.v $(CXD)/vcx/cx/pre_parse_def_test.v $(CXD)/vcx/cx/columns_test.v $(CXD)/vcx/cx/type_expr_parse_test.v $(CXD)/vcx/cx/columns_corpus_test.v $(CXD)/vcx/cx/csv_columns_test.v $(CXD)/vcx/cx/parse_def_head_test.v $(CXD)/vcx/cx/codec_lookup_alloc_test.v $(CXD)/vcx/cx/codec_fill_test.v $(CXD)/vcx/cx/program_run_collapse_test.v $(CXD)/vcx/cx/map_chunked_set_test.v $(CXD)/vcx/cx/map_keyed_set_test.v $(CXD)/vcx/cx/ast_bin_wide_count_test.v $(CXD)/vcx/cx/native_held_test.v $(CXD)/vcx/cx/packed_element_test.v $(CXD)/vcx/cx/packed_array_test.v $(CXD)/vcx/cx/inline_array_test.v $(CXD)/vcx/cx/numeric_exact_bin_kernel_test.v $(CXD)/vcx/cx/node_hash_scratch_test.v $(CXD)/vcx/cx/dict_seal_rule_test.v $(CXD)/vcx/cx/new_attribute_alloc_test.v $(CXD)/vcx/arrow/table_doc_test.v
CX_INMODULE_TESTS_EXCLUDED := $(CXD)/vcx/cx/parser_multidoc_test.v

# check-build-input-roster (#1065) — forwards to vcx/, where the per-artifact
# input rosters live. It proves each guard watches every module its artifact
# actually compiles, re-derived from `v -print-v-files` under that artifact's
# own defines. Same shape as the roster gate below (#1209): a hand-maintained
# list is one import away from being wrong, and here the failure is a STALE
# BINARY under a green guard, which has escaped twice.
.PHONY: check-build-input-roster
check-build-input-roster:
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx check-build-input-roster

# check-selection-manifest (#1516, RULED: RUN-1) — the third roster of the same
# family: every TEST_TARGETS entry has an input-glob row in
# scripts/test_changed.sh. Deny-by-default keeps a rowless step RUNNING, so the
# failure this guards is not a wrong answer but a silent one — thirteen steps
# ran on every head for months because nothing compared the two lists.
# The selftest runs HERE (10 s), the way check-consolidation-manifests runs its
# own: a fixture no step executes proves nothing about the tree it was written
# for, and the selection rules are exactly the kind of thing that rots quietly.
# The selftest runs with TEST_CHANGED_FORCE_UNION=1 exported, the environment an
# escalated union's caller hands every step it runs (box-1's card152 union,
# cx-private#2029): its synthetic worlds must judge the same whatever override
# the caller carries — case H1 read the caller's override and saw no refusal.
.PHONY: check-selection-manifest
check-selection-manifest:
	@$(TOOL_CX) --allow-read --allow-write scripts/check_selection_manifest.cx
	@TEST_CHANGED_FORCE_UNION=1 TOOL_CX=$(TOOL_CX) sh scripts/test_changed_selftest.sh

# ── docs-voice-check (RULED: DOCS-43, RS-30) — the docs speak for CX ─────────
# Counts the word "Python" (any case, whole word) in every served source —
# the landing page, the guide sections and about page, the reference sources,
# the LLM templates, the dev pages — and holds each file to its row in
# docs-src/site/voice.cxd: no row means zero; a row is a ratchet (over OR
# under the allowance fails, naming the new count). The three bridge pages
# keep their rows; the rows carrying wave= are the floors DOCS-49's voice
# waves take to zero. In TEST_TARGETS; a row in scripts/test_changed.sh.
#
# Three more rules in the same step and the same file (cx-private 2127), each
# a ratchet: hedge (no sentence hedges about speed, maturity or parallel
# work, none sells), claims (a speed, memory or parallel number in prose
# links a report card row and equals it), tight (no paragraph of 40 words or
# more repeats another page). The step runs its selftest first: a planted
# hedge, a planted uncited number and a planted repeated paragraph must each
# be refused. `make docs-voice-list` prints every finding (rule, page:line,
# word, sentence); `make docs-tight-report` prints the guide's words per
# section and total, the repeated paragraphs and each page's first two
# sentences.
.PHONY: docs-voice-check docs-voice-selftest docs-voice-list docs-tight-report
docs-voice-check docs-voice-selftest docs-voice-list docs-tight-report: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
docs-voice-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_voice_check.cx --selftest
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_voice_check.cx
docs-voice-selftest: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_voice_check.cx --selftest
docs-voice-list: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_voice_check.cx --list
docs-tight-report: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_voice_check.cx --tight

# ── docs-vocabulary-check (RULED: DOCS-51 §1, PLAY-2) — one vocabulary ──────
# Counts the words the site does not use — "Ring 2"/"Ring 3", an "ecosystem
# ring", the "monorepo", "lane", campaign, gate run, steward, ruling, landed,
# green/red, job, stage, task, and Document/Program as a playground tab or
# crumb label — outside code spans, in every served source, the
# playground's page, script and examples bundle and the guide generator, and holds
# each file to docs-src/site/vocabulary.cxd in the voice ratchet's shape: a
# file with no row reads zero, a row's count only ever moves down.
.PHONY: docs-vocabulary-check
docs-vocabulary-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
docs-vocabulary-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/docs_vocabulary_check.cx

# ── nav-shape-check (RULED: DOCS-51 §3, PLAY-2) — the navigation is the reader
# journeys. Assembles the site (`make site`), then reads the sidebar it
# rendered and walks the tree: five groups in order, at most seven visible
# entries in a group and seven items in a Guide sub-heading, the module pages
# under Reference only, the repositories sub-list equal to the served
# repository pages, every served page within three links of index.html.
.PHONY: nav-shape-check
nav-shape-check:
	@$(DOCS_TREE_LOCK) $(MAKE) --no-print-directory nav-shape-check-locked

.PHONY: nav-shape-check-locked
nav-shape-check-locked: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
nav-shape-check-locked: site
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_guide/nav_shape_check.cx

# ── ring-svg (RULED: DOCS-42, CICD-1) — the ring figure as a served file ─────
# The docs flow's generate step (docs-src/flow/docs.flow.cx → docs-generate)
# renders the figure from the registries to docs/guide/assets/rings.svg, the
# file the site serves and the READMEs may link; `make guide` writes the same
# bytes again when it renders the pages that inline it. Untracked, like the
# guide (the design's letter B, the owner's (a)).
.PHONY: ring-svg
ring-svg: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ring-svg:
	@mkdir -p docs/guide/assets
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/ring_svg.cx > docs/guide/assets/rings.svg
	@echo "ring-svg: docs/guide/assets/rings.svg rendered from registry/modules.cxd and registry/repos.cxd"

# ── ring-svg-check (RULED: DOCS-42) — the generated figures' self-tests ──────
# The ring figure (scripts/gen_site/ring_svg.cx) draws one tick per shipped
# module from registry/modules.cxd; the step asserts the ticks it draws equal
# the registry's shipped-module count — the landing's {{COUNT:modules}} — so
# the picture and the number cannot disagree. The plug-in figure
# (plugs_svg.cx, one per repository from repos.cxd's pins= column) asserts
# every pins= name is a row, no row pins itself, and each figure draws exactly
# 1 + pins + pinned-by + modules nodes. The pattern figures (pattern_svg.cx,
# cx-private#2178) assert every shipped Ring 1 library is in exactly one
# purpose group of registry/library-purposes.cxd, that the "what ships" figure
# draws one name per library and per shipped platform row, and that the grants
# the "allowed" figure marks are capability flags of the security spec. In
# TEST_TARGETS; all three read only the registries, style.css and that spec,
# so the row is theirs.
.PHONY: ring-svg-check
ring-svg-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ring-svg-check: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/ring_svg.cx --check
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/plugs_svg.cx --check
	@"$(CX_BIN)" --allow-read --allow-write scripts/gen_site/pattern_svg.cx --check

# ── site-links-external (RULED: DOCS-45) — every external link, fetched ───────
# Walks the assembled site/ (run `make site` first), collects every http(s)
# URL an href, src or Markdown link names and fetches each once over
# cx-stdlib/http-client; docs-src/site/links.cxd is the allowlist (a skipped
# host, an expected status), each row with its reason. Deliberately NOT in
# TEST_TARGETS and carrying no selection-manifest row: it needs the network.
# It runs in .github/workflows/site.yml after site-check and in the CICD-1
# flow's check step.
#
# A transport error (no route, a refused or timed-out connection) is not a
# status: it is retried, three tries with a short backoff, and a URL that never
# answers is UNREACHABLE, apart from a DEAD one that answered 404 or 410 (#1778,
# RULED: FIX-1 -- Site run 37172899968 called two URLs DEAD on one timeout and
# one failed connect, and the deploy was skipped). The decision is a pure
# function proven offline first: site-links-selftest grades
# scripts/gen_site/check_external_links_cases.cxd on planted answers, in
# TEST_TARGETS (no network), and the live run starts with it.
.PHONY: site-links-external site-links-selftest
site-links-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
site-links-selftest: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/gen_site/check_external_links.cx --self-test

site-links-external: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
site-links-external:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/gen_site/check_external_links.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-net --allow-env scripts/gen_site/check_external_links.cx

# ── site-live-check — the live site is the public main (RULED: DOCS-51
# criterion 6, CXF-1; #1758) ────────────────────────────────────────────────
# cxhome.org served its 09-29 build for days while the public main moved (the
# Site run on it was red), and nothing compared the two. First the decision's
# case table (scripts/site_live_check_cases.cxd, offline), then the live
# reading: the site's stamp.txt (site_assemble.cx writes the commit it
# assembles; the Site run builds the public main) against `git ls-remote` of
# the public main. They may differ only for the Site run's duration plus the
# stamp's cache max-age; a red Site run (its failing job and step named), no
# run, or a reading gh, git or curl cannot make is a refusal, never a pass
# (advisory-audit's shape) — except all three unanswered at once, the box off
# the network: a named `site-live-check SKIP:` line, exit 0 (FLAKE-1). A site
# with no stamp yet (assembled before it existed) is the public main's when
# its Last-Modified follows the start of the successful Site run on it.
# ── issue-label-gate (#1781, RULED: STREAM-1; the owner's MS-1, NOVER-1) — the milestone
# is the release ─────────────────────────────────────────────────────────────
# Release membership is the milestone (MS-1): the step refuses an open issue of
# a deliverable repository (cx-private, cx, cx-examples, v,
# cx-standard-features, cx-platform-reference and the registry's components)
# on none of <release> / <next minor> / Backlog, and an issue filed after
# NOVER-1 whose title or body names a version of this line.
# First the case table on planted GitHub answers (offline), then the live
# tracker through `gh api`. In TEST_TARGETS (the daily full run); it needs the
# network, so its selection row names only its own inputs and a selected run
# picks it by name only when one of them changes.
.PHONY: issue-label-gate
issue-label-gate: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
issue-label-gate:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/issue_label_gate.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-env --allow-subprocess scripts/issue_label_gate.cx

# ── issue-text-check — NOVER-1 BEFORE an issue is filed (merge-speed-a, 12-11) ──
# `make issue-text-check TITLE='<title>' BODY=<body-file>`: the same version
# test issue-label-gate applies to the live tracker, on the text an agent is
# about to file — exit 1 and the version named when the title or body names a
# version of this line, so the refusal is read at filing time and not by a
# merge gate (a store issue's text reddened issue-label-gate inside TRAIN 478).
# Offline, no gh. Uses the installed cx when the tree has no build.
.PHONY: issue-text-check
issue-text-check: CX_BIN ?= $(firstword $(wildcard $(CURDIR)/deps/cx-core-code/vcx/target/cx) cx)
issue-text-check:
	@test -n "$(TITLE)" || { echo "issue-text-check: TITLE='<the issue title>' is required (BODY=<body-file> too, when it has a body)" >&2; exit 2; }
	@"$(CX_BIN)" --allow-read --allow-write --allow-env scripts/issue_label_gate.cx --text "$(TITLE)" $(BODY)

# ── conformance-suites (#1840; RULED: STREAM-1) — the published corpora ──────
# JSONTestSuite, toml-test (TOML 1.0.0), the YAML test suite, UCD 16.0.0's case
# mappings, RE2's search tests and the CSV spectrum, pinned verbatim with their
# licenses under third_party/suites/, run through this build's stdlib and
# graded against scripts/conformance_suites.cxd: each suite's recorded
# cases= / pass=, and a [known] row (an open issue, a ruling, or an upstream
# defect) for every case that does not pass — none silent, none stale.
# `--record` prints the register a run implies.
.PHONY: conformance-suites
conformance-suites: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
conformance-suites:
	@"$(CX_BIN)" --allow-read --allow-write scripts/conformance_suites.cx

.PHONY: site-live-check
site-live-check: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
site-live-check:
	@"$(CX_BIN)" --allow-read --allow-write --allow-env --allow-clock scripts/site_live_check.cx --self-test
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env --allow-clock scripts/site_live_check.cx

.PHONY: check-inmodule-test-roster
check-inmodule-test-roster:
	@missing=""; \
	for t in $(CX_INMODULE_TESTS) $(CX_INMODULE_TESTS_EXCLUDED); do \
	  [ -f "$$t" ] || missing="$$missing $$t"; \
	done; \
	if [ -n "$$missing" ]; then \
	  echo "check-inmodule-test-roster: roster names file(s) that do not exist —"; \
	  for t in $$missing; do echo "    $$t"; done; \
	  echo "  fix CX_INMODULE_TESTS / CX_INMODULE_TESTS_EXCLUDED in Makefile."; \
	  exit 1; \
	fi; \
	unlisted=""; \
	for f in $(CXD)/vcx/cx/*_test.v; do \
	  case " $(CX_INMODULE_TESTS) $(CX_INMODULE_TESTS_EXCLUDED) " in \
	    *" $$f "*) ;; \
	    *) unlisted="$$unlisted $$f" ;; \
	  esac; \
	done; \
	if [ -n "$$unlisted" ]; then \
	  echo "check-inmodule-test-roster: in-module test(s) that NO step runs —"; \
	  for f in $$unlisted; do echo "    $$f"; done; \
	  echo "  \`v test\` only runs what it is given, so a vcx/cx/*_test.v missing"; \
	  echo "  from CX_INMODULE_TESTS executes nowhere and guards nothing (#1209)."; \
	  echo "  Add it to CX_INMODULE_TESTS, or to CX_INMODULE_TESTS_EXCLUDED with"; \
	  echo "  the issue that owns the exclusion."; \
	  exit 1; \
	fi; \
	if [ -d deps/cx-platform-connector/vcx/tests ]; then \
	  cunlisted=""; \
	  for f in deps/cx-platform-connector/vcx/tests/*_test.v; do \
	    case " $(CONNECTOR_REAL_TESTS) $(CONNECTOR_TESTS_EXCLUDED) " in \
	      *" $$f "*) ;; \
	      *) cunlisted="$$cunlisted $$f" ;; \
	    esac; \
	  done; \
	  if [ -n "$$cunlisted" ]; then \
	    echo "check-inmodule-test-roster: connector test(s) that NO step runs (cx-private#2182) —"; \
	    for f in $$cunlisted; do echo "    $$f"; done; \
	    echo "  add it to CONNECTOR_REAL_TESTS (test-connector-real), or to"; \
	    echo "  CONNECTOR_TESTS_EXCLUDED with the issue that owns the exclusion."; \
	    exit 1; \
	  fi; \
	fi; \
	unrun=""; \
	for m in $$(grep -E "vmodule=[a-z_][a-z0-9_]*" registry/repos.cxd | grep -v "status=extracted" | grep -oE "vmodule=[a-z_][a-z0-9_]*" | cut -d= -f2); do \
	  [ -d "vcx/$$m" ] || continue; \
	  case " $(CODE_TEST_DIRS) " in \
	    *" vcx/$$m/ "*) ;; \
	    *) unrun="$$unrun vcx/$$m/" ;; \
	  esac; \
	done; \
	orphaned=""; \
	for d in $(CODE_TEST_DIRS); do \
	  [ -d "$$d" ] || orphaned="$$orphaned $$d"; \
	done; \
	if [ -n "$$unrun" ]; then \
	  echo "check-inmodule-test-roster: product module director(ies) whose in-module tests NO step runs —"; \
	  for d in $$unrun; do echo "    $$d"; done; \
	  echo "  registry/repos.cxd declares each as a V product (vmodule=, RULED: RS-24) and a"; \
	  echo "  product's white-box tests live beside it; add the directory to CODE_TEST_DIRS."; \
	  echo "  (a status=extracted row, or one whose vcx/<m>/ does not exist on disk, is exempt:"; \
	  echo "  its directory left for deps/<repo>/vcx/<m>/.)"; \
	  exit 1; \
	fi; \
	if [ -n "$$orphaned" ]; then \
	  echo "check-inmodule-test-roster: CODE_TEST_DIRS names director(ies) that do not exist —"; \
	  for d in $$orphaned; do echo "    $$d"; done; \
	  echo "  \`v test a/ b/ missing/\` prints its usage banner and exits 0 having run NOTHING"; \
	  echo "  the moment one path is missing (found removing cx-platform-db's vcx/cxdb/, RULED:"; \
	  echo "  RS-12, RS-8) — a silent pass, not a red. Drop the directory from CODE_TEST_DIRS."; \
	  exit 1; \
	fi; \
	echo "check-inmodule-test-roster OK — every vcx/cx/*_test.v is run or explicitly excluded, and every product directory (vmodule=) is in test-vcx-code's CODE_TEST_DIRS"

# White-box unit tests INSIDE the Ring-0 `cx` module (vcx/cx/*_test.v) plus
# the `fixtures` test-support module (vcx/fixtures/ — the corpus loader,
# moved out of shipped libcx at I2). These steps ran NOWHERE before I2:
# `v test` only runs the directory it is given, and no target named vcx/cx —
# five in-module tests sat outside every gate (found wiring this step).
# Files are listed explicitly, not the directory glob:
# vcx/cx/parser_multidoc_test.v is EXCLUDED — it segfaults under the shipped
# `-gc e` model (module-internal-test-only RC double-free of the multi-doc
# Document tree; production paths and external-linkage tests are green).
# That exclusion is #737; delete the list and glob the directory when it
# closes.
.PHONY: test-vcx-cx
test-vcx-cx: build-vcx-dev
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) test $(CX_INMODULE_TESTS)
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) test $(CXD)/vcx/fixtures/

# White-box unit tests that live INSIDE the CLI module (vcx/cmd/*_test.v) —
# they assert on the cmd module's own constants (e.g. the `cx scaffold`
# templates, #306/#448) that neither deps/cx-core-code/vcx/tests/ nor deps/cx-core-code/vcx/code/ can import.
# `v test` only runs the directory it is given, so without this target the
# cmd suite had NO gate consumer (#448 wired it in).
.PHONY: test-vcx-cmd
# -d cx_platform: the cmd step tests the DEFAULT (platform-profile) shape —
# the shipped binary's composition (I4; a bare cmd/ compile is the cli
# profile, where CX_ENGINES would be inert).
# Same cache-free DIAGNOSTIC as test-vcx-suite/test-vcx-code (see
# CACHE_ESCAPE_PROBE above): this is the ONLY vcx test step besides those that
# runs -usecache ($(CX_CACHE)). A cached-only C-compile/link failure is now a
# GATE ESCAPE against the proven key, reported red with the capture recipe —
# not retried to green. The historical case this step recorded (a fresh symbol
# added to code/ while the cmd step reused a pre-change cached object, the S6.3
# pushdown symbols) is precisely a provenance failure that part (i)'s manifests
# now make impossible, and if it recurs the gate needs a probe, not a retry.
test-vcx-cmd: build-vcx-dev
	@$(JS_CLOSE) log=deps/cx-core-code/vcx/target/test-cmd-run.log; stf=deps/cx-core-code/vcx/target/test-cmd-status; \
	{ $(V) -cc cc $(CX_GC) -d cx_platform $(CX_ENGINES) $(CX_CACHE) test vcx/cmd/ 2>&1; echo $$? > $$stf; } | tee $$log; \
	st=$$(cat $$stf); \
	if [ $$st -ne 0 ]; then \
	  if [ -n "$(strip $(CX_CACHE))" ] && grep -aqE 'C compilation error|linker command failed|symbol\(s\) not found|duplicate symbol' $$log; then \
	    echo "──── cache-free DIAGNOSTIC (verdict stays red; classifying): vcx/cmd ────"; \
	    if $(V) -cc cc $(CX_GC) -d cx_platform $(CX_ENGINES) test vcx/cmd/; then \
	      echo "════ GATE ESCAPE (#700): vcx/cmd FAILED under $(CX_CACHE) and PASSES cache-free ════"; \
	      echo "     The module cache produced a failure make check-vcache-soundness does not catch."; \
	      echo "     DO NOT re-run to get green. Capture $$log + the gate output + the failing"; \
	      echo "     symbols, file against #700, and add a RED-going probe to"; \
	      echo "     scripts/vcache_soundness_gate.sh."; \
	    else \
	      echo "──── real failure, not a cache artifact (fails cache-free too): vcx/cmd ────"; \
	    fi; \
	  fi; \
	fi; \
	exit $$st

# ── Columnar (Parquet / Arrow-IPC) [$store] backend gate — #129 D5 (#76) ──
# The columnar document backend (document+file://…?encoding=parquet) lives behind
# `-d cxstore_columnar`; its Arrow file I/O lives behind `-d cx_arrow_files`
# (libcx_arrow + libparquet via the C++ shim). It is therefore NOT in the default
# `make test` gate — that gate stays green Arrow-free, and an ungranted/absent-Arrow
# caller gets an honest E_STORE_UNRESOLVED_BACKEND (the gated-substrate posture).
# This DEDICATED target runs the spec §9 acceptance gate (store_columnar_test.v,
# store_columnar_lineage_test.v) with BOTH flags against the PINNED Apache Arrow —
# columnar-arrow's nix arrow-cpp, the one `make columnar-cx` links — and the shim
# built over it, so the backend is genuinely exercised (no unconsumed seam).
#
# IT NEVER SKIPS. It used to probe pkg-config for a system Arrow (Homebrew /
# apt, #318) and SELF-SKIP when the probe failed; on a box with no pkg-config
# binary — box-2, the gate's own box — the probe always failed, so the step
# printed SKIP and graded nothing while the two files still compiled, without
# the defines, inside cx-platform-store's own test-v as empty test bodies. The
# lever cx-platform-store#29 shipped with its schema test red under the defines
# and no gate saw it. Now an absent Arrow is a failure: no nix, a nix that
# cannot build the pin, or an arrow-cpp without parquet.pc stops the step
# non-zero (columnar-arrow's own checks, and the parquet.pc check below). V
# reads the .pc files itself, so no pkg-config binary is needed.
.PHONY: test-vcx-columnar
test-vcx-columnar: build-vcx-dev columnar-arrow
	# THREE lines, and the split is #1476's whole subject. GNU make EXECUTES a
	# recipe line containing $(MAKE) even under `-n` — documented, and correct
	# for a recursive make, which inherits -n through MAKEFLAGS and dry-runs in
	# turn. A recipe that put the sub-make and the V test on one line made
	# `make -n test` COMPILE AND RUN two V tests outside the gate lock. So: the
	# prerequisite check, the sub-make on its own line, and the V test on a
	# line that contains no $(MAKE) at all — which is what make needs in order
	# to honor -n for it.
	@test -f '$(COLUMNAR_ARROW)/lib/pkgconfig/parquet.pc' || { echo "test-vcx-columnar: $(COLUMNAR_ARROW)/lib/pkgconfig/parquet.pc is not there — the pinned arrow-cpp (columnar-arrow) is missing or lost Parquet; never a skip" >&2; exit 2; }
	@$(JS_CLOSE) $(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx arrow-shim ARROW_CXXFLAGS='-I$(COLUMNAR_ARROW)/include'
	@$(JS_CLOSE) PKG_CONFIG_PATH='$(COLUMNAR_ARROW)/lib/pkgconfig' $(V) -cc cc -enable-globals $(CX_GC) -d cxstore_columnar -d cx_arrow_files test deps/cx-platform-store/vcx/store/store_columnar_test.v deps/cx-platform-store/vcx/store/store_columnar_lineage_test.v deps/cx-core-code/vcx/code/stdlib_parquet_write_test.v
	# stdlib_parquet_write_test.v (cx pivots, cx-core-code#256): [$parquet:write]'s round trip, graded
	# here under the same two flags — the plain build grades only its library error.
	# vcx/store/ RETIRED (RULED: RS-12, RS-8; #1591 item K3): these two files
	# moved with cx-platform-store's extraction and are read from the pinned
	# checkout.

# The sqlite [$store] backend gate (test-vcx-sqlite, #77 / #220 / #989) and the
# sftp:// reader gate (test-vcx-sftp, cx-platform-store#137) went with those store
# locations: a cx store does not live on sqlite or sftp (cx-platform-store#144,
# the operator's decisions of 2026-12-05), so the store carries neither backend.

# V module search path. `lang/v/native/` + `lang/v/conformance.v` import
# `cx` and `code` modules whose source lives under `vcx/`. The historical
# fix was to symlink `lang/v/cx → ../../vcx/cx` and `lang/v/code →
# ../../vcx/code`; that broke on Windows (where symlinks need developer
# mode + a git config flag) and required a Makefile bootstrap step.
#
# Cross-platform replacement: V's `-path` flag prepends a directory to
# the module-resolver search order. Setting it via `VFLAGS` propagates
# through `v test`'s per-file fork; setting it via `-path` directly on
# `v run` also works. `@vlib` and `@vmodules` are the V-runtime
# placeholders (stdlib + `$VMODULES`).
#
# Since net's cxnet and core-data's cx/cli/fixtures both left this tree
# (RULED: RS-12) the path is CX_V_SEARCH: vcx/ first, then every pinned
# root `cx deps sync --vpath` names, then V's library -- see the block
# beside DEPS_CX. VFLAGS_VCX carries the native link inputs too, because a
# recipe that sets VFLAGS replaces the exported value rather than adding to it.
V_MODULE_PATH := $(CX_V_SEARCH)
# `-cc cc` (clang): cx's patched builtin uses C11 atomics + `@[thread_local]` TLS
# that tcc cannot compile on macOS (the V default cc for non-prod). Carried through
# every `v test` / `v run` that uses VFLAGS_VCX so the conformance corpus builds.
VFLAGS_VCX := -cc cc -path "$(V_MODULE_PATH)" $(CX_NATIVE_DEFINES)
# VFLAGS is already `export`ed beside DEPS_CX (-path "$(CX_V_SEARCH)" plus the
# native defines) — every script this Makefile shells out to, including
# scripts/run_fixture_shards.cx which invokes `v test` itself and reads no
# Makefile variable, inherits the pinned search path from the environment.

# test-v / test-vcx-api RETIRED with the V binding (RULED: RS-12, RS-8;
# #1591 item K3): cx-home/cx-binding-v now owns lang/v/ whole (native +
# the archived lang/_archived/v-cffi/ FFI approach); cx does not pin it.

test-vcx-stream: build-vcx
	v test deps/cx-core-code/vcx/tests/stream_test.v

# test-go / test-go-api / test-go-arrow / test-go-arrow-conformance RETIRED
# with the Go binding (RULED: RS-12, RS-8; #1591 item K3): cx-home/cx-binding-go
# now owns lang/go/ whole; cx does not pin it, and no go toolchain target is
# left in this tree to drive (the #743 dylib/STW note above moves with it).

conform-md: build-vcx
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform-md

# ── Conformance ────────────────────────────────────────────────────────────────

conform: conform-vcx

conform-vcx: build-vcx
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx conform

# ── Examples (transform showcase) / Demos ────────────────────────────────────
# `examples`/`demos` and every example-*/demo-* target RETIRED with the four
# active bindings (RULED: RS-12, RS-8; #1591 item K3): each ran a
# `lang/<lang>/examples/` file that left with its binding repo, and none had
# a non-binding member — an empty umbrella target is a skip dressed as a
# pass, so the names are gone rather than kept as no-ops.

# ── Publish ───────────────────────────────────────────────────────────────────
# THE ALLOWLIST MIRROR RETIRED with the split (RULED: RS-11): "Public or private
# is a setting per repository. The allowlist mirror (`scripts/publish.sh`,
# `.publishignore*`, the guard) retires with the split; `cx-private` becomes
# `cx` when it is no longer private." There is no second tree to copy into any
# more — this repository IS the one that ships — so `publish`, `publish-dry-run`,
# `publish-push` and the `release` target that composed them are gone, with
# scripts/publish.sh, scripts/publish_push.sh, .publishignore and the curated
# public Makefile and workflows under scripts/public/. The site files the mirror
# used to install (CNAME, the quickstart `install` script) moved to docs/, the
# site root itself.
#
# THE cx-v MIRROR RETIRED AT THE CUT (RULED: D81a): `cx-home/cx-v` is
# archived with a README pointer at `cx-home/v` (the V fork, tracked branch
# `cx-patches-0.18`, pinned by every V repository's `deps.cxd` `v-fork=`), and
# takes no further pushes or tags — one fork, one pin, no second copy to drift.
# `publish-v`/`publish-v-push`/`tag-public` (scripts/publish_v.sh,
# publish_v_push.sh, tag_public.sh) retired with it. WHAT REMAINS HERE IS NOT
# THE cx MIRROR: `publish-org` syncs the org profile README, best-effort.

publish-org:
	@$(TOOL_CX) --allow-all scripts/publish_org.cx

release-all: publish-org

# ── publish-packages — the release's PyPI wheels + Homebrew formula (cx-private#1947) ──
# scripts/publish_packages.cx: one cxlib platform wheel per release tarball
# (the pinned cx-binding-python's tooling/wheel.cx, the tarball's own libcx
# inside) uploaded to PyPI, and Formula/cx.rb of cx-home/homebrew-cx from the
# release's SHA256SUMS.txt, plus the cxlib sdist (cx-private#2043). MODE=dry
# (the default) builds and renders into vcx/target/publish/ and uploads/pushes
# nothing; MODE=real needs PYPI_TOKEN and HOMEBREW_TAP_TOKEN in the environment
# (never in a file). INDEX=testpypi: the rehearsal on test.pypi.org with
# TESTPYPI_TOKEN alone, cxlib only (release-process.md §2.1). Idempotent.
#   make publish-packages TAG=vX.Y.Z [MODE=dry|real] [INDEX=pypi|testpypi] [ASSETS=<dir>]
.PHONY: publish-packages publish-packages-selftest
publish-packages:
	@test -n "$(TAG)" || { echo "publish-packages: TAG=vX.Y.Z is required" >&2; exit 2; }
	@$(TOOL_CX) --allow-all scripts/publish_packages.cx --tag=$(TAG) --mode=$(or $(MODE),dry) --index=$(or $(INDEX),pypi) $(if $(ASSETS),--assets=$(ASSETS))

publish-packages-selftest:
	@$(TOOL_CX) --allow-all scripts/publish_packages_selftest.cx

# ── release-flow — the ONE end-to-end local release command (RULED: RFLOW-1
# L103) ──────────────────────────────────────────────────────────────────────
# flows/release.flow.cx, the phases scripts/release.sh ran:
#   preflight → the gate, bump, tag and build (scripts/tag_release.cx) →
#   package → merge to main → push (the pivot) → GitHub release →
#   packages (publish-packages: PyPI + Homebrew) → org page (release-all) →
#   editor extension.
# The local phases before the push are undone in reverse when a later one
# refuses. Preview first:
#   make release-flow TAG=vX.Y.Z MODE=dry
#   make release-flow TAG=vX.Y.Z
#   make release-flow TAG=vX.Y.Z FROM_BUMP=<sha>     # D83a: the front door's bumped commit
# PUBLISH=no skips the packages, the org page and the extension. LINUX=no ships no linux
# tarballs, and says so. TAG is required: the tag is an argument, never
# derived here. The flow runs under a COPY of this tree's cx, because phase 1
# rebuilds deps/cx-core-code/vcx/target/cx at the tag, and relinking the
# binary a running flow executes is the 'Exec format error' class. The copy
# is removed on exit, and the exit is the CLI's (0 = :done). This is local
# because org CI runners are unavailable; .github/workflows/release.yml is the
# CI equivalent once they are restored.
.PHONY: release-flow
release-flow:
	@test -n "$(TAG)" || { echo "release-flow: TAG=vX.Y.Z is required (the tag is an argument)" >&2; exit 2; }
	@test -x deps/cx-core-code/vcx/target/cx || $(MAKE) build-vcx
	@d=$$(mktemp -d); cp deps/cx-core-code/vcx/target/cx "$$d/cx" && \
	  "$$d/cx" flow run flows/release.flow.cx --env flows/release.env.cx --ephemeral \
	    --tag=$(TAG) --from-bump=$(or $(FROM_BUMP),none) --mode=$(or $(MODE),real) \
	    --publish=$(or $(PUBLISH),yes) --linux=$(or $(LINUX),yes) \
	    --allow-read --allow-write --allow-subprocess --allow-env; rc=$$?; rm -rf "$$d"; exit $$rc

# ── Editor tooling ────────────────────────────────────────────────────────────
#
# Since v0.7.0 the language server is built into the `cx` binary itself —
# `cx lsp` speaks JSON-RPC 2.0 over stdio (see vcx/cmd/lsp.v and
# cx-tooling's tooling/lsp/README.md). Editor integration is `cx` on $PATH plus
# cx-tooling's example configs at tooling/lsp/{vscode,neovim,helix}.example.*.
#
# `make build-vscode` produces a publishable .vsix wrapping the VS Code
# extension at cx-tooling's tooling/vscode/, built in its pinned checkout
# (deps/cx-tooling/; the extension left with cx-tooling, RULED: RS-12, D59a).
# The .vsix bundles the TextMate grammar,
# snippets, language configuration, and the esbuild-bundled extension
# (LSP-client glue compiled into out/extension.js); it does NOT bundle
# a `cx` binary — users install that separately. `npm run package`
# (vsce, a devDependency) runs the typecheck + bundle via
# vscode:prepublish. Needs node >= 18.13.

build-vscode:
	cd deps/cx-tooling/tooling/vscode && npm ci --silent && npm run package

# ── Benchmark ──────────────────────────────────────────────────────────────────

# #608 — xap/fabric throughput harness (CX-native scenarios + shell
# orchestration). Emits a canonical [bench-report …] to
# deps/cx-core-code/vcx/target/bench-report.cx; gates nothing. BENCH_K scales the run.
.PHONY: bench-xap
bench-xap: BENCH_K ?= 500
bench-xap: build-vcx-dev
	@bench/xap/run.sh $(BENCH_K)

bench: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
bench: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-clock \
	   --allow-env bench_report.cx

# bench-python RETIRED with the Python binding (RULED: RS-12, RS-8;
# #1591 item K3): cx-home/cx-binding-python now owns lang/python/ whole.

# Y6 — Streaming evaluator throughput. Standalone V runner; surfaces
# buffered vs streaming MB/s for a representative ?for-over-large-
# sequence workload. Uses the patched V at third_party/v/ (carries
# the macOS hardened-runtime libgc source-compile bypass + vlang/v
# #27178/#27179 fixes) so -prod can be safely enabled on macOS.
# Falls back to system V if the submodule isn't present.
PATCHED_V := $(if $(wildcard $(CURDIR)/third_party/v/v),$(CURDIR)/third_party/v/v,v)
# #1884: a V bench is COMPILED, then its binary runs under $(BENCH_WRAP) —
# empty by default; scripts/run_bench_json.cx passes `/usr/bin/time -l` (or
# `-v`) so each row's peak resident set is the bench's own, not the C
# compiler's that `v run` would have charged to it.
BENCH_BIN_DIR := $(CURDIR)/vcx/target/bench
BENCH_WRAP ?=
# BENCH_COMPILE <bench> <V flags> (cx-private#1903): compile
# deps/cx-core-code/vcx/tests/runners/<bench>.v to $(BENCH_BIN_DIR)/<bench>
# UNLESS the binary there was built under the same key — libcx's build
# identity (V binary, flags, CX_SRC_HASH of the vcx sources a bench links as V
# source), the bench's flags, the V binary's own stat line and the bench
# file's checksum, kept beside it as <bench>.key. The post-merge run builds
# the benches in its PARALLEL phase (`bench-bins`, a pool job of
# scripts/postmerge_steps.cx), so the load-sensitive phase only RUNS them:
# on 715d2262a's tick perf-pair (529 s) and bench-code-pattern-compile
# (132 s) each compiled the evaluator at -prod inside the quiet serial phase.
# A changed key, or no key, compiles exactly as before.
BENCH_KEY = { cat deps/cx-core-code/vcx/target/libcx.dylib.buildid 2>/dev/null; echo '$(2)'; ls -lT $(PATCHED_V) 2>/dev/null || ls -l $(PATCHED_V); cksum < deps/cx-core-code/vcx/tests/runners/$(1).v; }
define BENCH_COMPILE
@mkdir -p $(BENCH_BIN_DIR); k=$$($(BENCH_KEY) | tr '\n' ' '); \
if [ -x $(BENCH_BIN_DIR)/$(1) ] && [ "$$(cat $(BENCH_BIN_DIR)/$(1).key 2>/dev/null)" = "$$k" ]; then \
  echo "$(1): up to date (bench-bins key unchanged; compile skipped)"; \
else rm -f $(BENCH_BIN_DIR)/$(1).key; \
  echo "$(PATCHED_V) $(2) -o $(BENCH_BIN_DIR)/$(1) deps/cx-core-code/vcx/tests/runners/$(1).v"; \
  $(PATCHED_V) $(2) -o $(BENCH_BIN_DIR)/$(1) deps/cx-core-code/vcx/tests/runners/$(1).v && printf '%s' "$$k" > $(BENCH_BIN_DIR)/$(1).key; \
fi
endef
# The three compiles are independent, each a single-threaded -prod C compile
# of the evaluator (one output file and key apiece), so they run side by side:
# one after the other they were the run's third-longest step (d089a5332's
# tick: 699 s at load ~8; 3c6ff3001's: 2,073 s at load 80-160), longer than
# any compile in it but test-vcx-suite's (cx-private#1917).
.PHONY: bench-bins bench-bin-streaming bench-bin-code-streaming bench-bin-pattern-compile
bench-bins: build-vcx
	@$(MAKE) --no-print-directory -j3 bench-bin-streaming bench-bin-code-streaming bench-bin-pattern-compile
bench-bin-streaming:
	$(call BENCH_COMPILE,streaming_bench,-prod)
bench-bin-code-streaming:
	$(call BENCH_COMPILE,code_streaming_throughput_bench,-enable-globals -prod)
bench-bin-pattern-compile:
	$(call BENCH_COMPILE,code_pattern_compile_bench,-enable-globals -prod)
bench-streaming: build-vcx
	$(call BENCH_COMPILE,streaming_bench,-prod)
	$(BENCH_WRAP) $(BENCH_BIN_DIR)/streaming_bench

# cxparse unification — parser perf baseline / per-phase N3 gate
# (the cxparse unification plan's §6 — removed as spent in abd068d4d; read it
# with `git show abd068d4d^ -- spec/02-inprogress/`). MUST use the patched V:
# the PATH/devbox V bundles a boehm GC source-compile that corrupts the heap
# during collection and segfaults in -prod on macOS (the patched V carries the
# hardened-runtime libgc bypass — same reason bench-streaming uses $(PATCHED_V)).
bench-cxparse: build-vcx
	VFLAGS='-path "$(V_MODULE_PATH)" $(CX_NATIVE_DEFINES)' $(PATCHED_V) -prod run deps/cx-core-code/vcx/tests/runners/cxparse_baseline_bench.v

# T1 — Evaluator-feature microbench. Covers the v0.7.0 evaluator
# surface additions (FLWOR clauses, ?fn calls, partial application,
# pipeline/arrow operators, ?match, regex via RE2, range).
# Output is parsed by scripts/run_bench_json.cx into the
# T1.* benchmark keys for the V7 perf regression gate.
#
# Compiled by the patched V with -enable-globals -prod like the other bench
# runners (#1884): the bare `v run` this recipe had named a V that no longer
# exists outside devbox (`make: v: No such file or directory`), and an
# unoptimised build is not the engine cx ships (#804, #835).
bench-eval: build-vcx
	@mkdir -p $(BENCH_BIN_DIR)
	$(PATCHED_V) -enable-globals -prod -o $(BENCH_BIN_DIR)/eval_features_bench deps/cx-core-code/vcx/tests/runners/eval_features_bench.v
	$(BENCH_WRAP) $(BENCH_BIN_DIR)/eval_features_bench

# ── v0.8.0 §11.6 release-gate harnesses ────────────────────────────────────────
#
# Each target runs one of the three perf gates blocking the v0.8.0 tag
# (conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded), spec/03-approved/core/code.md §11.4.4). Exit code
# is 0 on PASS, non-zero on FAIL; CI consumes the gate verdict line.
# The benches print their threshold + measured numbers so PASS/FAIL is
# self-evident in logs. Env knobs documented in each .v file header.

# Gate 14 — pattern compilation (depth-8, 32-binding pattern):
# p99 parse-time MUST be ≤ 1 ms.
#
# `-prod` is load-bearing here for the same reason it is on gate 15 (#804,
# #835): the recipe depends on `build-vcx`, which builds the SHIPPED artifacts
# optimised — but the bench links the evaluator as V SOURCE and compiles it
# fresh, so without `-prod` the gate measured an unoptimised build of the very
# code under test. Measured on gate 15's corpus, the same shape of workload:
# 2.6 MB/s unoptimised vs 13.3 optimised, a 5.1x measurement error. Both gates
# passed either way, so this only ever moved them in the passing direction —
# but a gate that measures a build CX does not ship is not measuring the
# threshold it claims to.
# Gate 14 is on a run (#1763): a TEST_TARGETS step, load-sensitive in
# flows/load.cxd (a wall clock): after the storm, on the post-merge runner;
# measured p99 0.031 ms against the 1 ms bound. Gate 15 stays off a run while
# its throughput half is red (#804).
bench-code-pattern-compile: build-vcx
	$(call BENCH_COMPILE,code_pattern_compile_bench,-enable-globals -prod)
	$(BENCH_BIN_DIR)/code_pattern_compile_bench

# Gate 15 — streaming throughput on JSON-shape workloads:
# mean MUST be ≥ 200 MB/s + no trial below 80 % of mean.
#
# `-prod` is load-bearing, not decoration (#804). The recipe depends on
# `build-vcx`, which builds the SHIPPED artifacts optimised — but the bench
# links the evaluator as V SOURCE and compiles it fresh, so without `-prod`
# the gate measured an unoptimised build of the engine, which is not the
# artifact CX ships. Same corpus, same program, same threshold: 2.6 MB/s
# unoptimised vs 13.3 MB/s optimised. A perf gate has to measure the build
# under test; this is a measurement repair, and the §11.4.4 floor is
# untouched by it.
bench-code-streaming: build-vcx
	$(call BENCH_COMPILE,code_streaming_throughput_bench,-enable-globals -prod)
	$(BENCH_WRAP) $(BENCH_BIN_DIR)/code_streaming_throughput_bench

# #804 leg-2 CEILING probe — not a gate, a decision instrument. Walks the
# gate-15 corpus doing only what a never-forced lazy record would do
# (scan the child, write its canonical image) and reports the upper bound
# any forcing discipline can reach. Answers, before the code is written,
# whether leg 2's architecture can clear the §11.4.4 floor at all. Re-run
# it when leg 2 lands: the real number must sit under this ceiling, and
# how far under is the discipline's measured cost.
bench-lazy-ceiling: build-vcx
	$(PATCHED_V) -enable-globals -prod run deps/cx-core-code/vcx/tests/runners/lazy_record_ceiling_probe.v

# #804 leg-9 ALLOCATION CENSUS — the instrument that answers "what generates
# the garbage", which sampling cannot. `sample` attributes CPU; collection work
# is triggered by allocation VOLUME but paid at whatever safepoint the mutator
# next reaches, so a call tree charges it to whoever polled rather than to
# whoever produced it. This meters bytes directly (vgc's monotone
# `gc_total_allocated`) across a ladder of rungs that each stop one stage
# earlier, so consecutive differences are one stage's allocation.
#
# It exists because leg 8 assumed a removed allocation would compound through
# the collector and it did not. Run it BEFORE choosing the next optimisation,
# and again after, with the same rung. Not a gate — a decision instrument.
#
# One rung per process (`LEG9_SHAPES=<name>`): three rungs in one process
# pollute each other's heap state and the jitter reads 45-70% of mean instead
# of ~90%. `LEG9_INPUT_MB` defaults to 64 — do not lower it below 16 or vgc's
# 1 MiB accounting flush swamps the reading (the probe says so itself).
bench-streamed-alloc: build-vcx
	$(PATCHED_V) -enable-globals -prod run deps/cx-core-code/vcx/tests/runners/streamed_for_alloc_probe.v

# check-bench-runners-compile (#1623, RULED: FIX-1) — every single-file bench /
# probe runner the bench-* targets above `v run` still COMPILES. The benches are
# decision instruments, owner-run and in no step (#804's census says so of
# itself: "Not a gate — a decision instrument"), so nothing noticed when
# cx.ChildValidation.node stopped taking a LazyRecord directly and
# streamed_for_alloc_probe.v stopped compiling — the census was dead until the
# day someone needed it. This step does not RUN them (load-sensitive, minutes
# each); it `v -check`s each one against the pins, the way the build would
# resolve it, so an instrument is always one command from a reading. The glob
# is the directory, not a list: a runner added beside them is checked with no
# edit here.
BENCH_RUNNERS := $(sort $(wildcard deps/cx-core-code/vcx/tests/runners/*.v) $(wildcard deps/cx-platform-net/vcx/tests/runners/*.v))
.PHONY: check-bench-runners-compile
check-bench-runners-compile:
	@test -n '$(strip $(BENCH_RUNNERS))' || { echo 'check-bench-runners-compile: no runner under deps/*/vcx/tests/runners/*.v — the pins are not synced (make deps-sync); a check over nothing is not a pass' >&2; exit 2; }
	@rc=0; n=0; for f in $(BENCH_RUNNERS); do \
	  n=$$((n+1)); \
	  log=$$(mktemp); if ! VFLAGS='$(VFLAGS_VCX)' $(PATCHED_V) -enable-globals -check "$$f" > "$$log" 2>&1; then \
	    echo "check-bench-runners-compile: $$f does NOT compile:" >&2; grep -A4 'error:' "$$log" | head -20 >&2; rc=1; \
	  fi; rm -f "$$log"; \
	done; \
	test $$rc -eq 0 || { echo 'check-bench-runners-compile FAILED — a bench runner no longer compiles against the pins (#1623)' >&2; exit 1; }; \
	echo "check-bench-runners-compile OK — $$n bench/probe runner(s) compile (v -check)"

# Gate 16 — HTTP service throughput (in-process substrate per §1.2):
# mean MUST be ≥ 10K req/s AND p99 ≤ 10 ms.
#
# `-prod` is load-bearing here for the same reason it is on gate 15 (#804,
# #835): the recipe depends on `build-vcx`, which builds the SHIPPED artifacts
# optimised — but the bench links the evaluator as V SOURCE and compiles it
# fresh, so without `-prod` the gate measured an unoptimised build of the very
# code under test. Measured on gate 15's corpus, the same shape of workload:
# 2.6 MB/s unoptimised vs 13.3 optimised, a 5.1x measurement error. Both gates
# passed either way, so this only ever moved them in the passing direction —
# but a gate that measures a build CX does not ship is not measuring the
# threshold it claims to.
bench-code-http: build-vcx deps-present
	$(PATCHED_V) -enable-globals -prod run deps/cx-platform-net/vcx/tests/runners/code_http_throughput_bench.v

# HTTP backend-direction isolation bench — settles whether the ~10k
# req/s ceiling is transport-bound (net.http socket stack) or
# interpreter-bound (code.eval + env.clone) before any backend rewrite.
# Two-point: in-process code.eval leg vs real net.http listener on :0
# with a trivial no-op handler. Prints a ratio + verdict, no PASS/FAIL.
#
# `-prod` for the #835 reason, and it matters MORE here than on a pass/fail
# gate: this bench exists to decide whether the ~10k req/s ceiling is
# transport-bound or interpreter-bound, and an unoptimised build inflates the
# INTERPRETER leg specifically — so the unoptimised verdict is biased toward
# the answer the bench is supposed to test for.
bench-code-http-isolation: build-vcx deps-present
	$(PATCHED_V) -enable-globals -prod run deps/cx-platform-net/vcx/tests/runners/code_http_isolation_bench.v

# Gate 7 — concurrency soak. Loops a buffered send/receive workload
# detecting deadlocks (per-iter wall-clock cap) and registry leaks
# across an extended run. Default is a 30 s smoke; release candidate
# runs the full 24 hours via `GATE7_DURATION_SEC=86400`.
bench-code-soak: build-vcx
	$(PATCHED_V) -enable-globals run deps/cx-core-code/vcx/tests/runners/code_concurrency_soak.v

# Gate 8 — async cancellation battery. 10 000-iteration battery
# against the canonical [?cancel] → [?await] pattern; zero non-
# deterministic failures required.
bench-code-cancel: build-vcx
	$(PATCHED_V) -enable-globals run deps/cx-core-code/vcx/tests/runners/code_async_cancel_battery.v

# abi.md §4 performance-budget driver (#805/AF-6 — the table's FIRST
# measuring artifact). In-process ABI-call timing, full call semantics;
# budgets verbatim from the spec, never trued; exit 1 on any red cell.
# First honest verdict (2026-08-13): six conversion cells RED at
# 7.9-16.7x over budget (the #804 engine ceiling extends here);
# cx_events_next PASS at ~9 ns/event. 100 MB tier opt-in: ABI_S4_100MB=1.
bench-abi-s4: build-vcx
	$(PATCHED_V) -enable-globals run deps/cx-core-code/vcx/tests/runners/abi_s4_bench.v

# Aggregate runner — drives all three v0.8.0 perf gates back-to-back.
# Exit code is the FIRST failing gate's exit code (make stops on
# first non-zero); use individual targets to triage in isolation.
bench-code-gates: bench-code-pattern-compile bench-code-streaming bench-code-http

# ── v0.8.0 §11.6 gate-evidence targets (5 / 6 / 9 / 12 / 28.7 / 28.8 / 30.5) ──
#
# Each target below corresponds to a §11.6 release gate that the master
# gate-check (`scripts/gate_check.sh`) invokes by name. The
# underlying test files all exist and already pass via the `test-vcx-suite`
# umbrella; these targets are narrowly-scoped gate-evidence pointers so
# the gate-check can verify each gate's coverage in isolation rather
# than relying on the umbrella having run a moment earlier. Per
# conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded).

# ── Gate 5 — resilience composition matrix ────────────────────────────────
# Drives the 67 resilience fixtures in conformance/code.txt (31 single-
# directive + 36 composition matrix) via deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v
# whose `supported_fixtures` whitelist covers all 67. The fixture runner
# parses each block, evaluates in_code with $doc bound, and compares the
# rendered result against out_text. Asserts at runtime that at least one
# fixture executed. Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 5.
# 1448-a REMOVED this target's by-construction red. It used to say: VFLAGS_VCX
# carries no `-d cx_db_sqlite -d cx_db_redis`, but the same
# code_eval_fixtures_test.v also walked every module corpus file, and
# db.cxd's cases 010-023 need those engines — so the target red 14 ENFORCED db
# fixtures (E_STORE_UNRESOLVED_BACKEND "this build carries no sqlite engine",
# and `no callable "redis-open"`) and exited 2 on a perfectly healthy tree.
# The module walk now lives in the shard files, and this file grades code.cxd,
# the packages and the four fast-path differs — none of which need a db engine.
# The §11.6 gate-5 corpus is in code.cxd, so this target grades exactly what
# its header claims and its exit code means what it says.
#
# To verify a module suite you added, run `make fixtures` (every shard plus this
# driver, under the pipelines' flags) and read the census line — never this
# target, which no longer reaches the module corpus directories at all.
.PHONY: test-vcx-resilience-matrix
test-vcx-resilience-matrix: build-vcx
	VFLAGS='$(VFLAGS_VCX)' v test deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v

# #63/#58 concurrency-soundness gate. Stresses the cooperative-safepoint collector
# (now the default) under multi-reactor HTTP + concurrent [?worker] threads and
# asserts ZERO sweep-while-live via the passive detector oracle (0xbf1) + crash
# count. The gate builds its own detector binary and has proven detection power
# (RED on the legacy -d vgc_legacy_stw collector, GREEN on the default). Skips the
# HTTP stressor gracefully if `wrk` is absent. See scripts/concurrency_soundness_gate.sh.
.PHONY: test-vcx-concurrency-soundness
test-vcx-concurrency-soundness:
	zsh scripts/concurrency_soundness_gate.sh

# cx-private#2018 (cx-private#1923 §2 row 4): cx-examples' stress corpus (16 programs; goroutines, many-workers and async-futures
# at widths 64 and 128) and the §1 [par] rows (csv-aggregate, json-codec, template-render, sql-roundtrips at k = 1, 8, 28)
# (scripts/sanitize_corpus.cx), after the concurrency-soundness gate's stressors — HTTP, churn,
# main loop, workers, vthread returns and the [par] stressor (vcx/tests/soundness/par_churn.cx) — run on
# an AddressSanitizer + UndefinedBehaviorSanitizer cli of this tree (TSan is blind to the residual
# object-level use-after-free of the cx-private#57 lineage; these see heap misuse). The cli is
# cx-core-code's `cli` recipe at -O1 with the sanitizers, to its own path; the collector's own functions
# are left uninstrumented for ASan (scripts/sanitize_ignorelist.txt says why). A sanitizer report aborts
# the run (abort_on_error), which the gate counts as a crash, so any report is red. Apple clang 21 on
# macOS 26.5 runs ASan (the abi-c-test note below predates it).
# PORTABLE=true (cx-private#2072): under devbox `cc` is the Nix clang, whose ASan runtime is a Nix-store
# dylib — portable_links.cx refuses that for a SHIPPED binary, and it refused this one at the `cli` recipe's
# last line on every post-merge run from 11-16, so no sanitizer ran. cx_sanitize is this box's test
# artifact at its own path, never shipped (as test-db-real's and the columnar kit's clis); the shipped
# cx is never relinked by this step and check-portable-links still grades every shipped artifact.
# cx-examples at a recorded commit: the stress corpus and the §1 [par] programs scripts/sanitize_corpus.cx runs on the cli
# (7c6768fe, cx-private#2038: scaling.cx reads the box per OS and the workload stack is locked per platform, so the same
# commit's [par] rows run in the Linux step too; the tz-transitions snapshot from tzdata 2026f). efc62090 (cx-examples#427,
# cx-private#2084): python-check asks the interpreter for its build isolated (python -I), so devbox's PYTHONPATH no longer
# makes the PGO+LTO 3.12 read as unoptimized and the [par] rows run under devbox
SANITIZE_EXAMPLES := efc620903e38ce3a70bced4deac097ca07bb2a33
SANITIZE_CLI := deps/cx-core-code/vcx/target/cx_sanitize
SANITIZE_CFLAGS := -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fsanitize-ignorelist=$(CURDIR)/scripts/sanitize_ignorelist.txt -fno-sanitize-recover=undefined -DNDEBUG -fwrapv
# cx-private#2084: the sanitizer runtime of the compiler the cli is built with is probed first (a C hello world
# with the same sanitizers, under a 15 s limit); one that hangs at start-up stops the step naming the compiler.
# On macOS that compiler is the system toolchain's clang (xcrun's, with devbox's DEVELOPER_DIR and SDKROOT
# unset: devbox points both at the Nix apple-sdk, so even /usr/bin/clang resolves to the Nix clang there), not
# devbox's Nix clang: compiler-rt 21.1.8's ASan runtime deadlocks in its own initializer on macOS 26.6
# (InitializeShadowMemory -> get_dyld_hdr -> dyld_shared_cache_iterate_text_swift -> _Block_copy -> malloc ->
# the ASan malloc zone -> AsanInitFromRtl, spinning on the init mutex its caller holds; `sample` of a hello
# world, 11-21), so no program built with it reaches main; Apple's runtime for the same OS starts. The step
# writes vcx/target/sanitize-cc/cc, a two-line wrapper that runs that clang with DEVELOPER_DIR unset and
# SDKROOT the host SDK (xcrun --show-sdk-path), probes it, and puts it first on PATH for the cli's `-cc cc` alone; the sanitizers, the flags, the
# rows and the corpus are unchanged, and the other binaries the soundness gate builds (no sanitizer) keep
# devbox's cc. Linux keeps `cc`.
SANITIZE_HOST_CC ?= $(if $(filter Darwin,$(shell uname -s)),$(shell env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun -f clang 2>/dev/null),$(shell command -v cc))
SANITIZE_HOST_SDK ?= $(if $(filter Darwin,$(shell uname -s)),$(shell env -u DEVELOPER_DIR -u SDKROOT /usr/bin/xcrun --show-sdk-path 2>/dev/null))
SANITIZE_CC_DIR := $(CURDIR)/vcx/target/sanitize-cc
.PHONY: test-vcx-sanitize
test-vcx-sanitize:
	@test -n "$(SANITIZE_HOST_CC)" || { echo 'test-vcx-sanitize: no host C compiler (xcrun -f clang / cc) found (cx-private#2084)' >&2; exit 2; }
	@mkdir -p $(SANITIZE_CC_DIR) && printf '#!/bin/sh\nexec env -u DEVELOPER_DIR -u SDKROOT %s %s "$$@"\n' '$(if $(SANITIZE_HOST_SDK),SDKROOT=$(SANITIZE_HOST_SDK))' '$(SANITIZE_HOST_CC)' > $(SANITIZE_CC_DIR)/cc && chmod +x $(SANITIZE_CC_DIR)/cc
	$(TOOL_CX) --allow-all scripts/sanitize_runtime_probe.cx $(SANITIZE_CC_DIR)/cc
	PATH="$(SANITIZE_CC_DIR):$$PATH" $(MAKE) -s -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx TOOL_CX=$(TOOL_CX) cli CLI=$(CURDIR)/$(SANITIZE_CLI) "PROD_CFLAGS=$(SANITIZE_CFLAGS)" PORTABLE=true
	ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1:abort_on_error=1 CX_CRASH_BIN=$(CURDIR)/$(SANITIZE_CLI) zsh scripts/concurrency_soundness_gate.sh
	ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1:abort_on_error=1 $(TOOL_CX) --allow-all scripts/sanitize_corpus.cx $(CURDIR)/$(SANITIZE_CLI) $(CURDIR)/vcx/target/sanitize-examples $(SANITIZE_EXAMPLES) $(TOOL_CX)

# ── Gate 6 — service + client round-trip ──────────────────────────────────
# Drives the 21 services + clients fixtures in conformance/code.txt via
# the same deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v whose `supported_fixtures`
# whitelist covers all 21 program-svc-NNN fixtures (HTTP verbs + status
# codes + TLS + streaming body + graceful-stop + handle lookup). Per
# conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 6.
# Since 1448-a that file grades code.cxd, the packages and the differs; the
# module-corpus walk is in the shard files (`make fixtures`).
.PHONY: test-vcx-services
test-vcx-services: build-vcx
	VFLAGS='$(VFLAGS_VCX)' v test deps/cx-core-code/vcx/tests/code_eval_fixtures_test.v

# ── Gate 9 — diagram round-trip (SVG / PNG / Mermaid) ─────────────────────
# Diagram round-trip coverage already lives under `test-code-diagram`
# (drives conformance/code_diagram.txt through cx_code_diagram +
# cx_code_tree with structural-equivalence — 29/29
# fixtures). This target is the §11.6-named alias plus the V-side
# diagram unit tests that exercise the emitter + round-trip directly.
# Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 9.
.PHONY: test-vcx-diagram-roundtrip
test-vcx-diagram-roundtrip: build-vcx
	$(MAKE) test-code-diagram
	VFLAGS='$(VFLAGS_VCX)' $(V) test deps/cx-core-code/vcx/tests/parser_units_umbrella_test.v \
		deps/cx-core-code/vcx/tests/code_units_umbrella_test.v

# ── Gate 12 — reference renderer (CLI + web + LSP) ────────────────────────
# Drives the V-side renderer test suite — `code_render_test.v` covers
# the production code renderer (deps/cx-core-code/vcx/code/render.v: body-quote selection,
# attribute serialisation, scalar typing, directive shape, structural
# vs. text round-trips); `path_renderer_test.v` covers the
# PathNode → source emitter introduced for the CXPath value kind. LSP CodeLens
# tests are not yet authored; this target tracks the V-side renderer
# coverage. Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 12.
.PHONY: test-renderer
test-renderer: build-vcx
	VFLAGS='$(VFLAGS_VCX)' v test deps/cx-core-code/vcx/tests/code_units_umbrella_test.v \
		deps/cx-core-code/vcx/tests/parser_units_umbrella_test.v

# ── Gate 28.7 — CXPath axis coverage (all 12 axes) ────────────────────────
# Drives the V-side per-axis test files: forward axes (21 tests:
# child / descendant / descendant-or-self / following-sibling / following
# / attribute / self / parent), reverse axes (17 tests: ancestor /
# ancestor-or-self / preceding-sibling / preceding), misc/expression
# scaffolding (21 tests: predicates, unions, integer-literal predicate,
# attribute-axis short-form), and dispatcher integration (3 tests:
# `[?find …/axis::…]` end-to-end). 62 tests total exercising the
# 12-axis vocabulary. Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 28.7.
# (test-cxpath-axis-coverage RETIRED at the #795 batch, 2026-08-15 — its
# files died with the placeholder axis engine at the #805 sweep; see
# vcx/Makefile's conform-ns-cxpath retirement note.)

# ── Gate 28.8 — [?modify] action coverage (all 11 actions) ────────────────
# Drives the V-side modify test files: `modify_eval_test.v` covers
# the structural evaluator with one positive case per
# action (:set / :delete / :using / :rename / :set-attr / :delete-attr /
# :append / :prepend / :insert-before / :insert-after / :replace) plus
# action-chain semantics, focus-miss-skip-not-error, pure-functional
# invariant, multi-match focus, and Z79g path-aware dispatcher hop;
# `modify_node_test.v` + `_codec_test.v` cover the ModifyNode shape
# + binary codec round-trip; `modify_parser_test.v` covers the
# `[?modify]` directive parser. Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate
# 28.8 (structural-sharing perf budget lives at gate 30.5).
.PHONY: test-modify-action-coverage
test-modify-action-coverage: build-vcx
	VFLAGS='$(VFLAGS_VCX)' v test deps/cx-core-code/vcx/tests/code_units_umbrella_test.v

# ── Gate 30.5 — [?modify] structural-sharing perf budget ──────────────────
# Drives deps/cx-core-code/vcx/tests/runners/code_modify_sharing_bench.v — single-match
# `:set` heap delta + 1000-match `:set-attr` heap delta + identity-hash
# invariant. Budget: < 1 KB new heap per matched node on
# 10 MB doc. v0.8.0 ships with sharing-ratio + identity invariants
# enforced; the absolute-byte budgets are ADVISORY per the bench
# header's Element + Attribute diet analysis (post-diet residual cost
# is spine-frame overhead that closes to v0.9.0+ with HAMT-backed
# items containers). Per conformance/GATE_REGISTER.md (the living register; the archived status doc is superseded) gate 30.5.
bench-code-modify-sharing: build-vcx
	$(PATCHED_V) -enable-globals run deps/cx-core-code/vcx/tests/runners/code_modify_sharing_bench.v

# ── Rosetta corpus cadence audit ──────────────────────────────
#
# `make corpus-audit` re-audits every program under corpus/rosetta/ against
# the current HEAD: runs each `NN-*.cx` via deps/cx-core-code/vcx/target/cx, classifies the
# live status (green / workaround / blocked / missing), and diffs against
# the table in corpus/rosetta/AUDIT.md. Exits 0 on full agreement, 1 on
# drift — drift is the cadence signal that a Wave-N fix has re-classified
# a program (or that AUDIT.md is stale). Closure of the
# task tracker's W1-H #32 item.
#
# Override knobs: CX_BIN=path (default deps/cx-core-code/vcx/target/cx),
# CORPUS_DIR=path (default corpus/rosetta).
.PHONY: corpus-audit
corpus-audit: build-vcx
	@$(TOOL_CX) --allow-read --allow-env --allow-subprocess scripts/corpus_audit.cx


# ── `cx fmt` corpus sweep (#1348) ───────────────────────────────────────────
#
# TWO sweeps, because one cannot be both: `fmt-sweep` is the CORRECTNESS
# census over every tracked `.cx` file INCLUDING `fixtures/bench/`, and
# `fmt-sweep-timed` is the wall-clock pass over the non-bench files, whose
# count stays comparable across runs. #1348 recorded that every fmt corpus
# measurement so far excluded the bench blobs because one 10 MB file made a
# 90 s sweep take half an hour — "which means the ONE class of input where
# formatter cost is worth measuring is the one class never measured".
#
# The correctness pass feeds every file as a copy with one leading blank line
# prepended, so `output == input` means the formatter DECLINED and cannot mean
# "already canonical". Without that, `cx fmt F == F` is the vacuous probe the
# #1318/#1320 record warns about: `cx fmt` fails closed by returning the
# SOURCE at exit 0, so a sweep comparing a file to itself scores every silent
# decline as a pass.
#
# A REPORT by default. `--max-declined N` / `--max-errors N` make it a
# ratchet, and it becomes a gate step once the census is a committed number.
#
# CX_SWEEP_BIN is the binary MEASURED and the binary that runs the sweep — one
# variable for both, because a census of one binary produced by another is a
# census of neither. It defaults to the shipped `deps/cx-core-code/vcx/target/cx`, which is what
# #1348's own figures were taken with; a step that only wants the correctness
# verdict can point it at `deps/cx-core-code/vcx/target/cx-dev`.
CX_SWEEP_BIN ?= deps/cx-core-code/vcx/target/cx
.PHONY: fmt-sweep fmt-sweep-timed
# --allow-clock is load-bearing for the timed pass and NOT optional: a denied
# clock capability makes `[$time:monotonic-now]` answer ABSENCE rather than
# fail, so every `ms` column came out empty and the total with it (measured in
# lane_A_1348). Granted to both recipes because either can be handed `--timed`
# through FMT_SWEEP_ARGS.
fmt-sweep: build-vcx
	@$(CX_SWEEP_BIN) --allow-read --allow-write --allow-subprocess --allow-clock \
	  scripts/fmt_corpus_sweep.cx --bin $(CX_SWEEP_BIN) $(FMT_SWEEP_ARGS)

fmt-sweep-timed: build-vcx
	@$(CX_SWEEP_BIN) --allow-read --allow-write --allow-subprocess --allow-clock \
	  scripts/fmt_corpus_sweep.cx --bin $(CX_SWEEP_BIN) --timed --no-bench $(FMT_SWEEP_ARGS)

# ── fmt-sweep-gate (RULED: 1348-c) — the census as a GATE ────────────────────
#
# The sweep above is a REPORT. This is the same instrument with the numbers
# committed, and it is in TEST_TARGETS: the Makefile note at the top of this
# section said it "becomes a gate step once the census is a committed number",
# and #1348's census is that number.
#
# The ERROR verdict is gated by a NAMED ROSTER, not by a count. A count has no
# lower bound: fix one of the five files that are supposed to fail and the
# total drops below the budget while the step stays green, and a genuinely new
# error is invisible until it is the sixth. The roster reds BOTH ways — a file
# that errors and is not listed, and a listed file that has STOPPED erroring.
# The second is the half a count cannot express, and it is load-bearing: a
# roster entry for a real gap (`tooling/vscode/test/grammar/basic.cx`, #1347's
# family, until it left with cx-tooling, RULED: RS-12) makes this step say the
# line must go when the gap is fixed. Same shape as the #1350 golden MANIFEST (`99c25169d`).
#
# DECLINED stays a count, ratcheted at the committed census, and it is a
# ONE-WAY ratchet by convention: whoever lowers it edits the number down in the
# same landing. UNSTABLE reds at >0 with or without --ratchet, because §7 says
# fmt_source fails closed rather than returning an unsettled candidate, so
# there is no number to ratchet against.
#
# Census measured at 3ef4d597e, the landing base:
#   SWEEP-FILES=272  FORMATTED=173  DECLINED=94  UNSTABLE=0  ERROR=5
# Re-measured at the examples/platform/ landing:
#   FORMATTED=181  DECLINED=105  UNSTABLE=0  ERROR=5  (see #1391)
# It is 272/94 and not the 271/93 of #1348's own census at 12abdac33 because
# #1317 added `bench/flow/served.cx`, which declines.
# 2026-09-09 (#1058 T1.9, RULED: 1058-T1.9-a) — def-body comments are placed:
#   SWEEP-FILES=272  FORMATTED=174  DECLINED=93  UNSTABLE=0  ERROR=5
# One file un-declines; the rest of the def-bearing corpus still declines on
# the layout's other limits (a head wider than the bound, a comment inside the
# last child of a form that fits), which are not this ruling's.
# RAISED 93 -> 105 by the examples/platform/ landing, and the reason is on
# the record rather than in a commit message: `cx fmt` FAILS CLOSED, silently,
# on any file where a bracketed or collection value stands in ARGUMENT or
# ATTRIBUTE position, and twelve of the new example programs are ordinary CX that
# does exactly that. Minimal repros, each a whole file that comes back
# unchanged at exit 0:
#
#     [x total=[* 2 3]]
#     [$scim:schemas {}]
#     [$array:first ('a','b')]
#
# The same operator as a CHILD (`[x [* 2 3]]`) and the same map in a `[?let]`
# binding both format. So it is the POSITION, not the construct — which is
# also why the census reads as 93 stubborn legacy files when it is one hole
# with 93 instances (`stdlib/flow.cx`, every `x/*.cx`, every
# `spec/03-approved/xap/demos/**/*.cx`, and `cx xap init`'s own generated
# `compose.cx`). Filed as #1391.
#
# Contorting the examples to dodge the hole was the alternative and it was
# rejected: `total=[* $qty $unit]` is how one multiplies, and an example
# written around a formatter limitation teaches the limitation. This number
# comes back down — by far more than twelve — when #1391 closes.
#
# RAISED 105 -> 107 by #1403's two new programs, scripts/sso_interop/idp.cx
# and scripts/sso_interop/rp_drive.cx. Same hole, measured the same way
# (declined=107 on the first sweep after they landed, +2 exactly): both carry
# bracketed values in argument position that #1391 declines —
# `[$crypto:jwt-sign $claims [$ec1-private] {alg: 'ES256', kid: 'ec-1'}]` and
# `[$http:get $url {follow-redirects: false}]` among them. Rewriting either to
# dodge the formatter would mean not calling the stdlib the way the stdlib is
# called, which is the one thing an interop step must not do.
#
# 107 -> 108 with #1396's scripts/sso_interop/proxy.cx, the forward proxy the
# step's three proxy rows run through: ONE more file, measured declined=108 on
# the first sweep after it landed. The same hole again — a collection in
# argument position, `[$http:request $method $target {headers: ..., body: ...,
# follow-redirects: false}]`.
#
# At the INT-2 batch the head had ratcheted 108 -> 111 for #1394's three new
# .cx files (stdlib/sso.cx, the sso deployment, scripts/sso_interop/deploy_drive.cx
# — a collection or bracketed call in ARGUMENT or ATTRIBUTE position, the very
# hole #1391 closes below); the batch's own sweep measures where they land.
#
# 108 -> 31 by #1391 (RULED: 1391-a), measured on the whole 297-file corpus:
#
#   SWEEP-FILES=297 FORMATTED=244 DECLINED=31 TREE-REFUSED=17 UNSTABLE=0 ERROR=5
#
# The ruling said "the number comes back down — by more than ten — when the
# hole closes"; it came down by 77. The hole was ONE vacuous comparison. The
# data candidate was SEEDED WITH THE SOURCE and overwritten only when the data
# parse succeeded, so a document the DATA grammar cannot read — a bracketed or
# collection value in ARGUMENT or ATTRIBUTE position — reached the acceptance
# test comparing the input against ITSELF: canonical text equal, shape equal,
# comments equal, by construction. The data path blessed the source as "the data
# format preserved meaning", returned it verbatim at exit 0, and never reached
# the program path that formats it.
#
# Every DECLINED row in the log now carries the refusal line that names the
# construct and its position (RULED: 1391-a) — a count with no names is what
# let one hole read as 93 stubborn legacy files. The 31 that remain are five
# reasons, and 26 of them are ONE:
#
#   26  the comment layout could not place every comment this file carries
#    2  the comment-bearing layout re-parses to a different program shape
#    1  the comment-bearing layout does not re-parse to the same canonical text
#    1  the data formatter does not carry every comment back
#    1  the canonical form is not its own fixed point (§7)
#
#
# 31 -> 34 at the INT-2 merge (RULED: INT-2, 1391-a), measured on the batch's
# own tree — fmt + #1421 + #1422 on the head — in run 2 of its pipeline:
#
#   SWEEP-FILES=301 FORMATTED=245 DECLINED=34 TREE-REFUSED=17 UNSTABLE=0 ERROR=5
#
# The +3 is the paragraph above coming due: #1394's stdlib/sso.cx and its
# deployment (examples/platform/sso/deployment/deployment.cx) no longer
# decline on the argument-position hole #1391 closed — they decline one
# stratum down, on an interior `[; …]` comment inside a form body the
# comment layout cannot place (sso.cx:232, deployment.cx:74) — and #1422's
# stdlib/audit.cx (audit.cx:359) is a new file in the same class. Its
# third file, scripts/sso_interop/deploy_drive.cx, formats. The class is
# 29 of the 34 now and has its own issue, #1436; the number comes back down
# when that closes. Rewriting the three files' comments to dodge the layout
# was not an option: a comment written where CX allows one must format.
# ── FMT_SWEEP_MAX_TREE_REFUSED (RULED: 1384-a) — the §1 guard's own column ───
#
# TREE-REFUSED is `cx-err:CXER0300`: `cx fmt` produced a canonical form whose
# node tree is NOT the input's, so the source came back and the refusal said
# so with the differing node's PATH and both values. It is its own column
# because it is neither of the other two things — not "a shape fmt cannot
# format" (DECLINED) and not "fmt fell over" (ERROR), but "fmt formatted the
# file and changed the document", which is an open defect with a file name and
# a node path. Folding it into DECLINED would hide a data-changing formatter
# inside a ratchet; folding it into ERROR would red the expected-error ROSTER,
# which exists for files `cx fmt` is SUPPOSED to refuse.
#
# 17 files at the landing, in four classes. NONE of them is silent any more,
# and none was visible before: every one of these formatted at exit 0 and
# changed the document.
#
#   * a SPACE inserted into a text run at a `[` boundary — #1384's OWN defect
#     class in a third shape (3: fixtures/bench/bench_{small,medium,large}.cx).
#     `[tags :string[] internal db cache]` shipped as
#     `[tags :string [] internal db cache]`, so the data reading's one Text
#     node `":string[] internal db cache"` became `":string"` plus an empty
#     array plus the rest. #1384's two shapes are fixed at the cause in this
#     same landing; this one is not, because the run rule cannot cross `[`,
#     which is a structural byte — fixing it needs the emitter to know the
#     atom and the `[]` were GLUED, which is an AST change and not 1384-a's.
#   * an interior COMMENT the formatter RE-ORDERS past the node it documents
#     (9: the two `render-ctx.cx`, both cxstore clients, `home-components.cx`,
#     both `tooling/cxfabric/*.config.cx`, `check_version_consistency.cx`, and
#     `check_v_fork_patches.cx` in the other direction).
#     `tooling/cxfabric/adapter.config.cx` is the clearest: the comment that
#     opens `[webhook-adapter]` and explains `[fabric …]` comes back AFTER it.
#     canonical.md §2.9 requires "comment placement preserved relative to
#     nodes", so the comment is still there and no longer documents anything.
#   * an ATTRIBUTE WRITTEN AFTER BODY TEXT, which the program reading hoists
#     to the head and the data reading reads as part of the text run
#     (2: `design/787/w1/surface.cx`, `spec/…/oriel/data/oriel-theme.cx`).
#   * program surface the data reading can only carry as TEXT or as an
#     unstructured collection (3): a CXPath `/@a` step re-spelled `@a`
#     (`checkout.flow.cx`, `packages/gtin/gtin.cx`) and a `(…)` sequence the
#     data grammar cannot read (`gen_guide/stdlib_docs_check.cx`). The two
#     spellings the ruling GRANTS — the quote character and an underscored
#     integer — are folded out of the comparison, so a file whose only
#     difference was one of those is not here.
#
# This number goes DOWN only. Each class wants its own issue; none is in
# 1384-a's scope, which is the guard plus #1384's own two measured shapes.
#
# 2026-09-16 (#1436 in part, RULED: FMT-1) — four comment-placement strata of
# the DECLINED class are fixed at the layout: a comment inside a DESCENDANT no
# longer leaves an enclosing form free to fit the bound and be written flat; a
# comment before a form's first child, and one trailing its last, are placed
# for every form and not only for a `[?def]`; and a head that already runs past
# the bound no longer refuses the break a comment needs. Measured on the
# branch's own binary, the sweep's own count lines:
#
#   SWEEP-FILES=310 FORMATTED=283 DECLINED=12 TREE-REFUSED=10 UNSTABLE=0 ERROR=5
#
# 12 -> 11 by the sso extraction (RULED: RS-12, #1591 item 11), and the number
# comes down here in the same landing per this block's own convention. The
# sweep is `git ls-files '*.cx'` of THIS repository, so the module and the
# seven example programs that left it are no longer swept; `stdlib/sso.cx` was
# one of the twelve. It is not a formatter improvement and does not read as
# one: the file still declines, in cx-platform-sso, where that repository's
# own `make lint` is what sees it.
#   SWEEP-FILES=306 FORMATTED=289 DECLINED=11 TREE-REFUSED=10 UNSTABLE=0 ERROR=5
#
# TREE-REFUSED 10 -> 9 by the flow extraction (RULED: RS-12, #1591 item 15),
# brought down in the same landing by the same convention: twenty `.cx`
# files left with cx-platform-flow, and one of them,
# examples/platform/flow/checkout/checkout.flow.cx, was the `/@a` -> `@a`
# member of the program-surface class above. Not a formatter improvement; the
# file is refused the same way in the repository that holds it. DECLINED is
# unmoved (stdlib/flow.cx formats). Measured on the branch's own binary:
#   SWEEP-FILES=297 FORMATTED=272 DECLINED=11 TREE-REFUSED=9 UNSTABLE=0 ERROR=5
#
# 11 -> 9 by the agent and ux extractions (RULED: RS-12, #1591 item 12), the same
# convention: `x/mcp-server.cx` and `x/ux-web.cx` were two of the eleven and
# left this repository with the rest of x/. Not a formatter improvement — both
# still decline, in cx-platform-agent and cx-platform-ux.
#   SWEEP-FILES=291 FORMATTED=268 DECLINED=9 TREE-REFUSED=9 UNSTABLE=0 ERROR=5
#
# DECLINED 34 -> 12 and TREE-REFUSED 17 -> 10, and both numbers below move to
# the measurement in the same commit as the fix, which is what FMT-1 says a
# ratchet move is. TREE-REFUSED falls by 9 (nine files whose interior comment
# the layout used to RE-ORDER now keep it where it was) and rises by 2 —
# `design/787/w5/shop/surface.cx` and `spec/…/oriel/surface.cx` stop declining
# and land on the PRE-EXISTING attribute-after-body-text defect the class above
# already names; `cx fmt` still refuses them, so nothing new is data-changing.
#
# #1436 does NOT close here. Seven files still decline on a comment the layout
# cannot place — four of them on a comment inside a MAP literal, whose `, key: `
# gap is the one gap `layout_separators` calls unbreakable (fmt-023 and fmt-037
# pin that as fail-closed today), and three on shapes not yet reduced:
# `design/787/w1/serve.cx`, `spec/…/oriel/tui.cx`, `x/ux-web.cx`. The other
# five declines are the census's OTHER classes, none of them #1436's.
#
# 9 -> 8 by the decisions/registry leave (RULED: RS-12, D59a; #1591 item K3):
# design/787/w1/serve.cx left whole for cx-decisions, one of the three
# not-yet-reduced files named just above (the other two are unmoved). Not a
# formatter improvement; the file still declines, in cx-decisions, where
# that repository's own `make lint` never runs `cx fmt` at all. Measured on
# the branch's own binary: SWEEP-FILES=226 FORMATTED=214 DECLINED=8
# TREE-REFUSED=4 UNSTABLE=0 ERROR=0
#
# 8 -> 6 and TREE-REFUSED 9 -> 3 by bug batch B (RULED: FMT-2, #1436): the map
# literal gains its break site after an entry's comma, and CXER0301 now names
# the comment the layout could not place. The two numbers move to the
# measurement (FMT-1); the six declines of this tree are unchanged in count —
# FMT-2 cleared the class in three component files (sso's deployment.cx,
# xap's shop-web-client/serve.cx, agent's mcp-server.cx), which no sweep here
# reads — and #1436's class here is bench_report.cx (a comment in a [?const]
# value, which 1318-A copies verbatim) and examples/vcore.cx (a map of
# declaration-only entries has no value spans to break between; since #1577
# the program reading reaches it). Measured on the branch's own binary:
# SWEEP-FILES=195 FORMATTED=186 DECLINED=6 TREE-REFUSED=3 UNSTABLE=0 ERROR=0
#
# 6 -> 3 and TREE-REFUSED 3 -> 0 by READR-1 (RULED: FMT-3, SLOT-1, PROSE-1,
# FIX-1; #1436): FMT-3's two break sites (between the entries of a map inside
# a directive's value, after a declaration-only map entry's trailing comment)
# place bench_report.cx's and vcore.cx's line-41 comments (fmt-072, fmt-073);
# the program emitter's three defects they exposed are fixed (fmt-074,
# fmt-075), so nav_shape_check.cx and run_bench_json.cx format; the §1 guard
# walks a map like every other container (fmt-076), so stdlib_docs_check.cx
# and primer_examples.cx format; contributor_facts.cx formats under SLOT-1
# and PROSE-1. TREE-REFUSED is empty. The three that still decline are each
# named by their refusal and none is FMT-3's: corpus/rosetta/06-bfs.cx (the
# comment-bearing layout re-parses to a different program shape),
# examples/code-tour.cx (not its own fixed point, formatting.md §7) and
# examples/vcore.cx — its line-41 comment is placed now; it declines on line
# 54's upper-case hex `0xCAFE`, the letter-case limit 1347-a declared out of
# scope (program_emit_head_ascription_test.v pins it fail-closed until a §2.5
# letter-case decision). Measured on the branch's own binary:
# SWEEP-FILES=206 FORMATTED=203 DECLINED=3 TREE-REFUSED=0 UNSTABLE=0 ERROR=0
FMT_SWEEP_MAX_DECLINED ?= 3
FMT_SWEEP_MAX_TREE_REFUSED ?= 0
FMT_SWEEP_EXPECTED_ERRORS ?= scripts/fmt_corpus_expected_errors.txt
.PHONY: fmt-sweep-gate
fmt-sweep-gate: build-vcx
	@$(CX_SWEEP_BIN) --allow-read --allow-write --allow-subprocess --allow-clock \
	  scripts/fmt_corpus_sweep.cx --bin $(CX_SWEEP_BIN) --ratchet \
	  --max-declined $(FMT_SWEEP_MAX_DECLINED) \
	  --max-tree-refused $(FMT_SWEEP_MAX_TREE_REFUSED) \
	  --expected-errors $(FMT_SWEEP_EXPECTED_ERRORS)


# ── REPR GUARD (#1119 W1, RULED: RP-5) — the CXDM live-memory ratchet ────────
# Parses a ~2 MB corpus per step (json / xml / cx) through the `cx` module,
# forces a collection with the tree still reachable, and asserts
# live bytes ÷ input bytes against a bound pinned to today's measurement with
# headroom. A RATIO, never a time and never an absolute byte count, so the
# verdict holds on a loaded machine and on other hardware — measured identical
# under eight saturating CPU burners. ~0.6 s once the driver is built; the
# driver rebuilds only when vcx/cx, bench/repr/repr.v, or the pinned V moves.
#
# It is in TEST_TARGETS because it is the measurement instrument the rest of
# the representation campaign is judged by: W5-W7 each re-pin these bounds
# DOWNWARD at their exit, and a wave that makes the tree bigger has to red this
# step before it can land. Contract + the numbers: bench/repr/README.md.
#
# `repr-guard` depends on `build-vcx` for one reason: the driver links the same
# vendored RE2 static archive the CLI does (`third_party/re2/obj/libre2.a`), so
# the step's prerequisites ARE build-vcx's. Free inside `make test` (the serial
# pre-build already ran), and it is what makes `make repr-guard` work in a fresh
# worktree, where that archive does not exist yet.
#
# THE RETRY CLASS (#1431, RULED: 1431-a). The step is on GAUGE_SERIAL_RETRY —
# "memory gauge under load", the class defined beside the two `v test` rosters
# above. A run whose ONLY failure is a bound exceedance re-measures once,
# serially (the driver is already built by then, so the second reading costs
# ~0.6 s), and the run fails if the second reading is over too. Anything else
# the script can fail with — an absent V, a driver exiting non-zero, a
# measurement that does not parse — is a real failure with no retry, so the
# class cannot absorb a broken instrument. The bound itself never moves here:
# re-pinning is a wave-exit obligation in run.cx (RP-5), never a reaction to a
# red. Every reading now carries the machine's load average, so the next such
# row is classifiable from the log alone.
#
# NO PIPE, AND A DEADLINE ON EVERY READING (#1766, RULED: RUN-5, CXF-1). Twice
# the post-merge run sat here until a pid was killed by hand (dfc9f12f9: 95 min;
# 8b63de0c7: 5 h 14 m): the shell driver's `out=$$(…)` capture left a subshell
# asleep holding its own pipe, and the recipe's `{ …; } | tee` waited on it.
# The driver is CX now (bench/repr/run.cx): every child it runs writes to a
# file under a `timeout-ms`, in a process group the deadline kills whole, its
# exit read directly, and a reading past CX_REPR_LANE_DEADLINE_S (default
# 300 s) reds the step BY NAME — "format <x> exceeded its N s deadline", which is
# not the bound-exceedance text below, so no retry absorbs a stall; and the
# driver exits 3 only when EVERY failure is a bound exceedance (1 otherwise),
# so a stall beside an exceedance is never re-measured away (REFUTE-1 r5). The recipe
# writes the driver's output to the log FILE and prints it back after the exit
# is read, so no pipe exists here either. `make repr-guard-selftest` proves the
# deadline, the held-pipe shape and every verdict on planted format drivers.
REPR_GUARD_GRANTS := --allow-read --allow-write --allow-subprocess --allow-env
.PHONY: repr-guard
repr-guard: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
repr-guard: build-vcx
	@log=deps/cx-core-code/vcx/target/repr-guard-run.log; \
	mkdir -p deps/cx-core-code/vcx/target; \
	"$(CX_BIN)" $(REPR_GUARD_GRANTS) bench/repr/run.cx > $$log 2>&1; st=$$?; \
	cat $$log; \
	if [ $$st -ne 0 ]; then \
	  if [ $$st -eq 3 ] && grep -aq 'exceeds the pinned bound' $$log; then \
	    rel=bench/repr/run.cx; \
	    $(RETRY_REASON_CASE); \
	    echo "──── serial retry ($$reason): $$rel ────"; \
	    "$(CX_BIN)" $(REPR_GUARD_GRANTS) bench/repr/run.cx > $$log.retry 2>&1; st=$$?; \
	    cat $$log.retry; \
	    [ $$st -eq 0 ] || exit 1; \
	    echo "──── the re-measurement is within every pinned bound; the first reading was load-induced (#1431) ────"; \
	  else \
	    echo "──── real failure (no retry class applies): bench/repr/run.cx exited $$st, not 3 (every failure a bound exceedance) — a stall, a non-zero driver or an unparsable reading is never re-measured away ────"; \
	  fi; \
	fi; exit $$st

# ── repr-guard-selftest (#1766, RULED: RUN-5, CXF-1) ─────────────────────────
# The driver's verdicts on PLANTED format drivers (CX_REPR_BIN; the build is
# skipped for them), so it is load-insensitive and costs seconds: a reading
# that sleeps past its deadline reds the step BY NAME inside the bound, a
# grandchild holding the format's stdout cannot hold the step (the 8b63de0c7
# shape — 5 h 14 m until a pid was killed by hand), and the bound-exceedance,
# non-zero, unparsable and keep/cleanup answers stay what they were. Its
# corpora live in a temp directory, so it runs beside `repr-guard` in a -j
# storm without touching bench/repr/_corpus. Cases: scripts/repr_guard_selftest.cx.
.PHONY: repr-guard-selftest
repr-guard-selftest: CX_BIN ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
repr-guard-selftest: build-vcx
	@"$(CX_BIN)" --allow-read --allow-write --allow-subprocess --allow-env --allow-clock scripts/repr_guard_selftest.cx

# ── bench-flow: the cx-platform/flow performance and scale step ────────────────
#
# §9 of spec/03-approved/platform/flow.md (RULED: WF-14), #1265 W1 packet C.
# Floors are set from the first measurement and ratcheted like bench/repr:
# ledger/bench_flow_first_measurement_2026_09_04.md records the numbers, the
# machine and the binary; bench/flow/run.sh carries the floors they set.
#
# DELIBERATELY NOT IN TEST_TARGETS. Half its rows are wall-clock durations
# (transitions/s, latencies, a map's wall time), and `make test` runs its
# targets under `-j` — a duration floor there reds on a busy machine rather
# than on a regression, which is how a gate stops being believed. bench/repr
# earns its TEST_TARGETS seat because its quantity is a RATIO of live bytes.
# The load-insensitive halves of this step ARE gated: the two per-item COUNT
# rows are pinned exactly in conformance/platform/flow.cxd (flow-040), which
# cx-platform-flow's own gate grades with `cx corpus` since the extraction, and
# the racing-advancer count in the repository's real/racing_advancers.cx,
# which `test-flow-umbrella` runs out of the pinned checkout in `make test`.
# Run this target deliberately — before a release, and at every #1265 wave
# exit, whose ledger row re-pins what it improved. Contract + numbers:
# bench/flow/README.md.
#
# THE BENCH MOVED WITH THE MODULE (RULED: RS-12, #1591 item 15): bench/flow/,
# the corpus row flow-040 and the umbrella are cx-platform-flow's, read out of
# the pinned checkout. run.sh derives its REPO from its own path, so inside the
# checkout it would look for a `deps/cx-core-code/vcx/target/cx-dev` that is not there; CX_BIN is
# what crosses, and it names THIS tree's dev binary, the one the step builds.
.PHONY: bench-flow
bench-flow: build-vcx-dev
	@test -f deps/cx-platform-flow/bench/flow/run.sh || { \
	  echo "bench-flow: deps/cx-platform-flow/ is not there — the bench lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@CX_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/cx-dev" deps/cx-platform-flow/bench/flow/run.sh

# ── Clean ──────────────────────────────────────────────────────────────────────

clean:
	$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx clean
	rm -rf $(DIST_DIR)
	# lang/rust, lang/python cleanup RETIRED with the bindings (RULED: RS-12,
	# RS-8; #1591 item K3) — cx-home/cx-binding-{rust,python} own their own
	# clean targets now.

## test-oriel  ORIEL, the reference XAP, as its own CI step (#869): boot
##                  the store at spec/03-approved/xap/demos/oriel/, run the
##                  five asserting instruments (drive 38, keys 9, voice,
##                  nokernel, diff drift=0), tear down. bench stays
##                  measured-not-asserted. Refuses if :8790 is already served.
##
##                  THE SCRIPT MOVED, THEN THE ESTATE DID TOO (RULED: RS-12,
##                  RS-8, RS-7, RS-20; #1591 items 12 and K3). scripts/
##                  oriel_real.sh is cx-platform-ux's; the ORIEL estate it
##                  drives (spec/03-approved/xap/demos/oriel/) was this
##                  tree's and is cx-platform-xap's now (K3's leave). So the
##                  step runs the script out of the UX pin, against THIS
##                  tree's binary, with ORIEL_ESTATE naming the XAP pin's
##                  checkout as the root it cds to. Both checkouts refuse by
##                  name with exit 2 and name `make deps-sync` when absent —
##                  never a skip.
.PHONY: test-oriel
test-oriel: build-vcx
	@test -f deps/cx-platform-ux/scripts/oriel_real.sh || { \
	  echo "test-oriel: deps/cx-platform-ux/ is not there — the step script lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@test -f deps/cx-platform-xap/spec/03-approved/xap/demos/oriel/serve.cx || { \
	  echo "test-oriel: deps/cx-platform-xap/ is not there — the ORIEL estate lives in the pinned repository now (RS-12, RS-8; #1591 item K3); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@ORIEL_ESTATE="$(CURDIR)/deps/cx-platform-xap" CX_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/cx" bash deps/cx-platform-ux/scripts/oriel_real.sh

## test-agent-real  The agent modules' four real-socket programs as their
##                  own step (RULED: RS-12, #1591 item 12): an MCP client and
##                  server, an A2A server and client, an Ollama-shaped chat
##                  endpoint — each a real loopback round trip between two
##                  cx processes. They were V test files this step copied
##                  under vcx/ to compile against testenv; the owner's D64c
##                  made them CX programs in cx-platform-agent (RULED: RS-31),
##                  runnable by a released cx alone, so this step runs them
##                  the way the repository does: from the checkout's root,
##                  with CX_BIN naming THIS tree's deps/cx-core-code/vcx/target/cx. The program
##                  names are the contract; one the checkout lacks refuses
##                  with exit 2 and names `make deps-sync` — never a skip.
##                  Real sockets: the shared runner's step.
AGENT_REAL_PROGS := llm_real.cx mcp_real.cx mcp_server_real.cx a2a_real.cx
.PHONY: test-agent-real
test-agent-real: build-vcx
	@for t in $(AGENT_REAL_PROGS); do \
	  test -f deps/cx-platform-agent/real/$$t || { \
	    echo "test-agent-real: deps/cx-platform-agent/real/$$t is not there — the programs live in the pinned repository (RULED: RS-12, RS-31); run \`make deps-sync\`" >&2; \
	    exit 2; }; \
	done
	@cd deps/cx-platform-agent && st=0; \
	for t in $(AGENT_REAL_PROGS); do \
	  CX_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/cx" CX_NOLIVE_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/profiles/cli/cx" "$(CURDIR)/deps/cx-core-code/vcx/target/cx" --allow-all real/$$t || st=1; \
	done; exit $$st

## test-connector-real  The connector package's V test files as
##                  their own step (RULED: RS-12, RS-8, RS-27; #1591 item
##                  K3): connector_live_test.v boots `reference/acme/
##                  acme.mock.cx` — an in-tree [?http-service] — and drives
##                  the example connector against it (connector.md §10,
##                  §13.3); connector_webhook_test.v opens a deployment whose
##                  only gateway is `kind=webhook` and drives real deliveries
##                  at it (connector.md §3.10); connector_bus_test.v (#1463)
##                  drives a `kind=bus` deployment over the EMBEDDED fabric
##                  — no socket, no net grant — through publish, the
##                  on-process walk, a second group, the dead-letter bound
##                  and the transient plane (connector.md §3.18); sync_live_test.v
##                  (#1434) runs cx-platform/sync's executing half across
##                  PROCESSES over one file:// journal — a restart reads the
##                  committed watermark back, a pause survives one — against
##                  the orders-db package's sqlite source, no socket (sync.md
##                  §10, RULED: SYNC-9); connector_mail_test.v (#1462) submits
##                  through a `kind=smtp` sink to cx-platform/smtp's in-process
##                  server on loopback (connector.md §3.8.1, RULED: 1430-e);
##                  connector_mail_login_test.v (cx-platform-connector#13)
##                  walks a `kind=imap` folder and delivers through an
##                  authenticated `kind=smtp` sink, both logged in over TLS by
##                  a STORED credential the secrets seam resolves (§3.16,
##                  §3.17, RULED: SEC-1).
##                  All six are V test files in the pinned repository's
##                  own vcx/tests/ — the first four left cx-private whole
##                  with the extraction, byte-identical, the fifth and sixth were born there —
##                  because they are the ONLY thing that grades the connector
##                  kit's networked half against a cx the front door built,
##                  which is a different question from the component
##                  repository's own gate (`cx lint` plus `cx corpus`,
##                  RS-16, over a released cx). THE TESTS MOVED AND THE STEP
##                  DID NOT (RULED: RS-12, #1591 item 11, the test-sso-
##                  interop shape): a `ships=package` repo carries no V
##                  toolchain of its own (RS-25), so `v test` runs the seven
##                  files straight out of the pinned checkout, from THIS
##                  tree's root, so every relative path inside them (the
##                  mock, the reference deployment) still resolves here.
##                  Refuses with exit 2 and names `make deps-sync` when the
##                  checkout is absent — never a skip.
CONNECTOR_REAL_TESTS := deps/cx-platform-connector/vcx/tests/connector_live_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_webhook_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_bus_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_live_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_mail_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_mail_login_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_http_policy_test.v
# The other test files of the connector's vcx/tests/ (https://github.com/cx-home/cx-private/issues/2182):
# before it no make step named them, so nothing graded them after a merge. Each read 1 passed
# on the landed head 10f6972dc (connector 0a79342, box-p 12-14, 0.9-25 s a file); the budget,
# alloc and instr files count (steps, bytes, instructions), they do not time, so they run here.
CONNECTOR_REAL_TESTS += deps/cx-platform-connector/vcx/tests/connector_auth_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_bus_lane_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_db_kept_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_db_call_instr_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_adapter_table_bytes_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_kept_facts_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_kept_walk_r7_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_kept_walk_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_lane_instr_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_read_refused_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_resume_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_run_budget_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_styles_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_drain_budget_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_walk_budget_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_crash_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_index_seg_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_page_budget_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_placed_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_run_flat_test.v \
                        deps/cx-platform-connector/vcx/tests/connector_publish_alloc_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_served_test.v \
                        deps/cx-platform-connector/vcx/tests/sync_index_flat_test.v
# connector-61-limits-001: the fixed limits of https://github.com/cx-home/cx-platform-connector/issues/61
# (RULING dispatcher 17:37 + 18:17 ET 12-19): 100,000 records as 500 page calls, 0 errors, every row
# present; loose gate bounds 10 us of user CPU a record, 32 MB peak, 16 B a record peak growth
# 100,000 -> 400,000 (box-p limits 2.5 us wall, 22 MB, 10 B are read at the close). One call a
# record reads 340 us of user CPU; 1-2 min on a loaded box-2 (2,000 full-flush commits at 400,000).
CONNECTOR_REAL_TESTS += deps/cx-platform-connector/vcx/tests/connector_db_limits_test.v
# connector_bus_served_limits_test.v: the fixed limits of https://github.com/cx-home/cx-platform-connector/issues/55
# (RULING (OPERATOR) APPLES-55B, limits CONFIRMED 17:45 ET 12-19): 10k + 100k x 1 KB at both ack modes over a
# served fabric, a fresh daemon a size; client growth <= 256 B/msg, peak <= 56 MB at the gate (the quiet box-p bar read,
# CX_LIM55_BAR=1: 64 B/msg, 40 MB; https://github.com/cx-home/cx-private/issues/2184), daemon growth <= 7,500 B/msg,
# 0 errors, all delivered; the gate's time limits are CPU (user + system) a message, client <= 1,000 us, daemon <= 1,000 us
# (wall time at box-2 load is the box's: https://github.com/cx-home/cx-platform-fabric/issues/36; box-p wall limits 85 / 18 us
# are read at the close). Its 100 x 4 MB case is strict since the fabric pin carrying https://github.com/cx-home/cx-platform-fabric/issues/37.
CONNECTOR_REAL_TESTS += deps/cx-platform-connector/vcx/tests/connector_bus_served_limits_test.v
# A *_test.v of that directory that no step runs, each with the issue that owns it;
# check-inmodule-test-roster refuses a file in neither list (cx-private#2182).
#   sync_served_test.v came back with connector 98609cc (row d over this tree's own daemon,
#   connector 5fe172e) and store 2ad06fa: rows a-e 3 of 3 on release 6e51d0f66
#   (https://github.com/cx-home/cx-platform-connector/issues/90).
#   sync_index_flat_test.v came back with store 70e55404 (https://github.com/cx-home/cx-platform-store/issues/209:
#   index-flat 4.51x against 5.3x; https://github.com/cx-home/cx-platform-connector/issues/92).
#   connector_publish_alloc_test.v came back with connector 98609cc: it meters 1,000 publishes
#   after 300 warm-up publishes in one process (a module-cache miss in one of two subtracted
#   processes read 1.87 B a byte cold; https://github.com/cx-home/cx-platform-connector/issues/92).
CONNECTOR_TESTS_EXCLUDED :=
.PHONY: test-connector-real
test-connector-real: build-vcx
	@for t in $(CONNECTOR_REAL_TESTS); do \
	  test -f $$t || { \
	    echo "test-connector-real: $$t is not there — the tests live in the pinned repository now (RULED: RS-12); run \`make deps-sync\`" >&2; \
	    exit 2; }; \
	done
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) test $(CONNECTOR_REAL_TESTS)

## test-xap-umbrella  cx-platform-xap's V umbrella, run out of the pin (#1689;
##                  RULED: RS-12, the test-connector-real shape).
##                  deps/cx-platform-xap/vcx/tests/xap_umbrella_test.v — the
##                  #1487 scaffold cases, comp-001…003, host / compose / init,
##                  the real-socket serve and host cases, and the closeable-
##                  runtime cases the corpus cannot carry (#1772) — left
##                  cx-private with the extraction and NO step ran it:
##                  test-vcx-suite reads deps/cx-core-code/vcx/tests/ only and
##                  the component's own `make check` runs no V test (a
##                  `ships=package` repository carries no V toolchain, RS-25).
##                  THE TEST MOVED AND THE STEP DID NOT: `v test` runs it
##                  straight out of the pinned checkout against the cx this
##                  tree built (testenv's cx-dev, hence build-vcx-dev). It
##                  binds loopback ports and boots fabric daemons, so it is a
##                  load-SENSITIVE step (flows/load.cxd). Refuses with exit 2
##                  and names `make deps-sync` when the checkout is absent —
##                  never a skip.
##                  The directory's six other test files ran on no step
##                  either (#1798): the fulfilment, host-courier, render,
##                  serve-capability, surface-routes and unservable-verb
##                  cases, several on ports — the same class. The step reads
##                  every *_test.v of the directory: render and
##                  surface-routes joined when cx-platform-xap issue 10 (the
##                  quoted printed spelling the serializer prints bare)
##                  landed (RULED: STREAM-1).
##                  cx-platform-xap#29: the module's own white-box file,
##                  vcx/xap/xap_test.v (module xap), ran on no step either; it
##                  rides here (the follow's expect-pos arm needs the module's
##                  internals, and the file's older cases pass with it).
XAP_UMBRELLA_TESTS = $(sort $(wildcard deps/cx-platform-xap/vcx/tests/*_test.v)) deps/cx-platform-xap/vcx/xap/xap_test.v
.PHONY: test-xap-umbrella
test-xap-umbrella: build-vcx-dev
	@test -f deps/cx-platform-xap/vcx/tests/xap_umbrella_test.v || { \
	  echo "test-xap-umbrella: deps/cx-platform-xap/vcx/tests/xap_umbrella_test.v is not there — the tests live in the pinned repository (RULED: RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(XAP_UMBRELLA_TESTS)

## test-fabric-umbrella  cx-platform-fabric's V umbrella, run out of the pin
##                  (#1689's class, #1771; RULED: RS-12). deps/cx-platform-
##                  fabric/vcx/tests/fabric_umbrella_test.v — the remote
##                  client surface against a real `cx fabric-serve`, the
##                  remote handle's pumps and verbs (#1650, #1771), the
##                  webhook adapter, the NATS bridge and the served tier's
##                  engine cases — ran on no step since fabric's extraction
##                  either (its rounds ran it by hand as an own step). Same
##                  shape and load class as test-xap-umbrella above.
FABRIC_UMBRELLA_TESTS := deps/cx-platform-fabric/vcx/tests/fabric_umbrella_test.v
.PHONY: test-fabric-umbrella
test-fabric-umbrella: build-vcx-dev
	@for t in $(FABRIC_UMBRELLA_TESTS); do \
	  test -f $$t || { \
	    echo "test-fabric-umbrella: $$t is not there — the test lives in the pinned repository (RULED: RS-12); run \`make deps-sync\`" >&2; \
	    exit 2; }; \
	done
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(FABRIC_UMBRELLA_TESTS)

## test-mail-real   cx-platform-mail's real-socket V tests, run out of the pin
##                  (#1807; #1689's class, RULED: RS-12). deps/cx-platform-mail/
##                  vcx/tests/imap_real_socket_test.v and smtp_real_socket_test.v
##                  — the IMAP and SMTP servers and clients on loopback sockets,
##                  STARTTLS over the loopback pair — and the testdata guard ran
##                  on no step since mail's extraction: mail's own `make check`
##                  runs no V test. Same shape and load class as
##                  test-xap-umbrella (flows/load.cxd: real listeners).
MAIL_REAL_TESTS = $(sort $(wildcard deps/cx-platform-mail/vcx/tests/*_test.v))
.PHONY: test-mail-real
test-mail-real: build-vcx-dev
	@test -f deps/cx-platform-mail/vcx/tests/imap_real_socket_test.v || { \
	  echo "test-mail-real: deps/cx-platform-mail/vcx/tests/imap_real_socket_test.v is not there — the tests live in the pinned repository (RULED: RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(MAIL_REAL_TESTS)

## test-net-real    cx-platform-net's V tests, run out of the pin (#1753;
##                  #1689's class, RULED: RS-12). The front door said they left
##                  with net's leave step and "its own CI grades them now"; net's
##                  gate.yml runs deps, deps-check, lint, corpus and build, and
##                  `make build` compiles vcx/ and runs nothing under vcx/tests/.
##                  So #1551's ephemeral-bind tests and the real-socket service
##                  tests ran only by hand. Every *_test.v of the pin's
##                  vcx/tests/ runs here (the bench runners under runners/
##                  are check-bench-runners-compile's): the last five joined
##                  when cx-platform-net issue 5 (quoted printed spellings, a
##                  GNU timeout) landed (RULED: STREAM-1). Against this tree's
##                  cx-dev; load-SENSITIVE (flows/load.cxd: real listeners,
##                  TLS, DTLS).
NET_REAL_TESTS = $(sort $(wildcard deps/cx-platform-net/vcx/tests/*_test.v))
.PHONY: test-net-real
test-net-real: build-vcx-dev
	@test -f deps/cx-platform-net/vcx/tests/net_real_socket_test.v || { \
	  echo "test-net-real: deps/cx-platform-net/vcx/tests/net_real_socket_test.v is not there — the tests live in the pinned repository (RULED: RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@$(JS_CLOSE) $(V) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_CACHE) test $(NET_REAL_TESTS)

## test-db-real  The whole db corpus on sqlite, postgres AND mysql, the
##                  two servers real, as its own step (RULED: DBLANE-1,
##                  DBSRV-1). The driver is cx-platform-db's,
##                  tooling/db_real.cx: it starts postgres and mysql in
##                  containers — the runtime is devbox's (colima's VM and the
##                  docker client, pinned in devbox.json; `devbox run
##                  containers` starts the VM, and the driver starts it itself
##                  when `colima status` says it is not running) — grades
##                  db.cxd, db_postgres.cxd and db_mysql.cxd, and removes the
##                  containers on every exit path. The step runs it out of the
##                  pinned checkout, the test-agent-real shape.
##                  THE BINARY. The step needs a cx with the postgres and mysql
##                  engines, which no shipped build carries (they link libpq and
##                  libmysqlclient, db_access.md §2), so DB_REAL_CX is built
##                  here from THIS tree's pins with -d cx_db_pg -d cx_db_mysql,
##                  on the SHIPPED recipe (`cli`: -Os, stripped; cx-private#1902 —
##                  the cli-dev build it used ran 4.9x slower than build-vcx, so
##                  every postgres/mysql program and cx-platform-reference's
##                  measure-check timed an unoptimised cx) at a path of its own
##                  (CLI=, its own .buildid): the shipped
##                  deps/cx-core-code/vcx/target/cx is never relinked with them.
##                  The client libraries are devbox.json's (libpq 18.6, mysql84's
##                  libmysqlclient 8.4.11, libcurl for libpq's pkg-config), and
##                  PKG_CONFIG_PATH names the profile's .pc files, which V's
##                  pkg-config reads after its defaults — mysql's header is
##                  found nowhere else. PORTABLE=true: the step binary loads
##                  those libraries from the Nix store on purpose; it is this
##                  box's test artifact and never shipped, and a shipped binary
##                  that loaded them is what portable_links.cx refuses.
##                  Refuses with exit 2 and names `make deps-sync` when the
##                  pinned checkout has no driver — never a skip. Real servers:
##                  the shared runner's step (flows/load.cxd).
##                  `make db-real-cx` builds the binary alone — cx-platform-db's
##                  own gate builds it through this front door, pinned, with its
##                  commit under test as the db pin, and runs its `make real`
##                  with it (its .github/workflows/gate.yml).
DB_REAL_CX := $(CURDIR)/deps/cx-core-code/vcx/target/cx-db-real
# THE OPENSSL cx-db-real LINKS (cx-platform-db#5; RULED: STREAM-1, DBSRV-1). libpq's
# .pc requires libssl/libcrypto, and V's pkg-config reads its BUILT-IN default
# paths — Homebrew's /opt/homebrew/lib/pkgconfig among them — BEFORE
# PKG_CONFIG_PATH, so the cx-db-real binary linked Homebrew's openssl@3 on a box that
# had one and could not be built the same on a box that did not. devbox.json pins
# openssl's dev output from the SAME nixpkgs commit as libpq and mysql84 (the
# openssl both libraries already load), and the profile goes FIRST through
# PKG_CONFIG_PATH_DEFAULTS, followed by the V pin's own default list read from
# it (so libcurl.pc, which libpq also requires, still resolves to the system's).
DB_REAL_PC := $(CURDIR)/.devbox/nix/profile/default/lib/pkgconfig
DB_REAL_PC_DEFAULTS = $(DB_REAL_PC):$(shell sed -n '/^const default_paths = \[/,/^]/p' third_party/v/vlib/v/pkgconfig/pkgconfig.v | grep -o "'[^']*'" | tr -d "'" | paste -sd: -)
.PHONY: db-real-cx test-db-real
db-real-cx: check-gate-lock deps-present
	@PKG_CONFIG_PATH="$(DB_REAL_PC)$${PKG_CONFIG_PATH:+:$$PKG_CONFIG_PATH}" \
	  PKG_CONFIG_PATH_DEFAULTS="$(DB_REAL_PC_DEFAULTS)" \
	  $(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx cli CLI=$(DB_REAL_CX) CX_DFLAGS='-d cx_db_pg -d cx_db_mysql' PORTABLE=true

# THE COLUMNAR cx (cx-platform-store#12; RULED: STREAM-1). store.md §8's
# document+file://…?encoding=parquet / arrow-ipc substrate is compiled in only
# under `-d cxstore_columnar -d cx_arrow_files`, and until this target no make
# target built a `cx` that carried it — test-vcx-columnar grades the backend in a
# V test, so no CX program and no reference application could land data
# columnar. `make columnar-cx` builds that binary, cx-columnar, the
# db-real-cx shape: the shipped `cli` recipe (-Os, stripped; cx-private#1902)
# with the two flags, at its own path. Apache Arrow
# (with Parquet) is PINNED from the nixpkgs commit devbox.json pins openssl
# from, realised by nix into a gc root under the core target dir, so every box
# links the same Arrow and a box without one fetches it (the binary cache
# carries it: arrow-cpp 24.0.0, ~12 MB download) rather than skipping. Its
# headers reach the C++ shim through ARROW_CXXFLAGS and its .pc files reach
# V's built-in pkg-config through PKG_CONFIG_PATH, so no pkg-config binary is
# needed on PATH. A box without nix refuses with exit 2 naming it, never a skip.
#
# THE RELEASE DECISION: the released `cx` stays Arrow-free (Arrow is a ~60 MB
# C++ runtime the default tiers never load; audit AF-7's gated-substrate
# posture). A program that lands data columnar runs under cx-columnar, and
# store.md §8 says so. `make test-columnar-cx` grades the built binary with
# cx-platform-store's tooling/columnar_check.cx (the db-real driver shape:
# the program lives in the pinned repository): a parquet and an arrow-ipc store
# put, reopen and read back, each file the standard format.
#
# THE ENGINES (cx-private#2003). A migration's initial load reads a legacy
# postgres or mysql database and writes the columnar store, so cx-columnar
# carries db-real-cx's engines too: -d cx_db_pg -d cx_db_mysql, linking the same
# devbox libpq and libmysqlclient through the same PKG_CONFIG_PATH and
# PKG_CONFIG_PATH_DEFAULTS (the profile's openssl first). Before it, no front-door
# binary did both, and cx-platform-reference#15's bulk-load ran its postgres
# source as two processes joined by a pipe. test-columnar-cx proves the engines
# are in: an open of a postgres and a mysql url with no server behind it answers
# CXER1101 (the engine tried to connect), never CXER1100 (no such engine).
#
# THE LINK HOLDS ONLY WHAT IS CALLED (cx-private#2022). Every library a binary
# links loads at every start, called or not: libpq's pkg-config line brought
# libcurl (and its fifteen dependencies) into cx-columnar, which binds no
# symbol from it — about 1.5 MB of peak RSS on a program that prints one
# element. The link drops a library nothing binds (Darwin -dead_strip_dylibs,
# Linux --as-needed), and test-columnar-cx holds it with
# scripts/columnar_cx_link_check.cx: every library cx-columnar links is one it
# binds a symbol from.
#
# ARROW ON FIRST USE (cx-private#2022). cx-columnar is built with -d cx_arrow_lazy: it links nothing of
# Arrow, and cx-core-data's Arrow file module loads the shim — libcx_arrow_shim, a shared library
# (cx-core-code's arrow-shim-shared) linked to the pinned libarrow and libparquet, built beside
# cx-columnar in its target directory — on the first Parquet or Arrow IPC file a program reads or
# writes. A program that never touches one never loads Arrow (about 5 MB of a hello world's peak);
# test-columnar-cx holds it (columnar_cx_link_check.cx --never libarrow,libparquet) and the
# store's Parquet put and read-back holds the first-use load working. The shim travels with
# cx-columnar: an install puts libcx_arrow_shim beside it (or names it in $CX_ARROW_SHIM).
#
# THE DATABASE CLIENTS ON FIRST USE (cx-private#2022). cx-columnar is built with -d cx_db_lazy: it
# links nothing of libpq or libmysqlclient, and cx-platform-db's postgres and mysql engines — the
# ones $sql-open runs and, since the owner's choice (a), the ones cx-platform-store's SQL-server
# substrate opens through — load each library on the first open of its scheme, from the path the
# build names (-d cx_libpq= / -d cx_libmysqlclient=, the devbox libraries the link used to name)
# or $CX_LIBPQ / $CX_LIBMYSQLCLIENT. A program that opens neither never maps them (about 5 MB of a
# hello world's peak, with the OpenSSL they pull in); test-columnar-cx holds it (--never libpq,
# libmysqlclient) and its engine probe (each scheme opened against port 1) holds the first-open
# load working: a library that does not load fails it, never a CXER1101 that hides it.
# AN EXECUTABLE BUILT FROM IT LANDS COLUMNAR TOO (cx-private#2025). `cx-columnar build [--native]`
# links OUT from a kit; from the plain kit (target/native-kit) the build exited 0 and OUT refused
# every columnar put-docs at run time (CXER1100). test-columnar-cx builds columnar_check.cx both
# ways with cx-columnar into $(COLUMNAR_BUILD_CHECK), beside it (where cx-columnar's Arrow shim is
# found), and runs each executable: it must land and read back as cx-columnar does.
COLUMNAR_CX := $(CURDIR)/deps/cx-core-code/vcx/target/cx-columnar
COLUMNAR_BUILD_CHECK := $(CURDIR)/deps/cx-core-code/vcx/target/cx-columnar-colcheck
COLUMNAR_COMMA := ,
COLUMNAR_LINK_TRIM := -ldflags $(if $(filter Darwin,$(UNAME_S)),-Wl$(COLUMNAR_COMMA)-dead_strip_dylibs,-Wl$(COLUMNAR_COMMA)--as-needed)
COLUMNAR_NIXPKGS := github:NixOS/nixpkgs/c27cdad491a991b11ed731760aa2ef8db0cb0410
COLUMNAR_ARROW := $(CURDIR)/deps/cx-core-code/vcx/target/arrow-cpp
# THE LIBRARY-DIRECTORY QUESTION columnar-cx asks of a .pc file (cx-private#2039):
# $(call COLUMNAR_PCDIR,<package>,<pkg-config path>) answers the directory the lazy
# build loads libpq / libmysqlclient from. check-columnar-pcdir asks it of
# tooling/pc-ubuntu-22.04/ (libpq-dev 14's libpq.pc and libmysqlclient-dev's
# mysqlclient.pc as Ubuntu 22.04 ships them) and expects /usr/lib/aarch64-linux-gnu
# for both; test-columnar-cx runs it first.
# The libdir variable first, else the -L of the Libs line: Ubuntu 22.04's libpq.pc
# defines no libdir, so --variable=libdir alone answered '' in the gate's Linux
# containers; the devbox files carry libdir and answer as before.
# tooling/pc-ubuntu-22.04/system-lib/libpq.pc is Ubuntu's file with its Libs -L at
# /usr/lib: in the container /usr/lib/<triplet> is one of pkg-config's own system
# library directories, and pkg-config drops a -L naming one unless
# PKG_CONFIG_ALLOW_SYSTEM_LIBS is set (box-1's Linux run, cx-private#2039
# issuecomment-6936453542); /usr/lib is one on every build, so any host shows it.
# COLUMNAR_PCDIR's -L read sets it.
COLUMNAR_PCDIR = $(shell d=$$(PKG_CONFIG_PATH='$(2)' pkg-config --variable=libdir $(1) 2>/dev/null); [ -n "$$d" ] || d=$$(PKG_CONFIG_ALLOW_SYSTEM_LIBS=1 PKG_CONFIG_PATH='$(2)' pkg-config --libs-only-L $(1) 2>/dev/null | sed -n 's/^.*-L\([^ ]*\).*$$/\1/p'); echo "$$d")
COLUMNAR_PQ_DIR = $(call COLUMNAR_PCDIR,libpq,$(DB_REAL_PC))
COLUMNAR_MY_DIR = $(call COLUMNAR_PCDIR,mysqlclient,$(DB_REAL_PC))
COLUMNAR_PC_FIXTURES := $(CURDIR)/tooling/pc-ubuntu-22.04
COLUMNAR_DB_LAZY = -d cx_db_lazy -d cx_libpq=$(COLUMNAR_PQ_DIR)/$(if $(filter Darwin,$(UNAME_S)),libpq.5.dylib,libpq.so.5) -d cx_libmysqlclient=$(COLUMNAR_MY_DIR)/$(if $(filter Darwin,$(UNAME_S)),libmysqlclient.dylib,libmysqlclient.so)
COLUMNAR_DFLAGS = -enable-globals -d cxstore_columnar -d cx_arrow_files -d cx_arrow_lazy -d cx_db_pg -d cx_db_mysql $(COLUMNAR_DB_LAZY)
# cx-columnar's link kit (cx-private#2025): `cx-columnar build [--native]` links OUT from it, so it
# is built with cx-columnar's -d flags (the link trim is the binary's own); the kit records them
# (kit.dflags) and cx build refuses a kit that lacks one of the building cx's backends.
COLUMNAR_KIT := $(CURDIR)/deps/cx-core-code/vcx/target/native-kit-col
.PHONY: columnar-arrow columnar-cx test-columnar-cx check-columnar-pcdir
check-columnar-pcdir:
	@command -v pkg-config >/dev/null 2>&1 || { echo "check-columnar-pcdir: pkg-config is not on PATH — never a skip" >&2; exit 2; }
	@pq='$(call COLUMNAR_PCDIR,libpq,$(COLUMNAR_PC_FIXTURES))'; my='$(call COLUMNAR_PCDIR,mysqlclient,$(COLUMNAR_PC_FIXTURES))'; \
	  if [ "$$pq" = /usr/lib/aarch64-linux-gnu ] && [ "$$my" = /usr/lib/aarch64-linux-gnu ]; then echo "check-columnar-pcdir OK — libpq and mysqlclient both answer /usr/lib/aarch64-linux-gnu on tooling/pc-ubuntu-22.04"; \
	  else echo "check-columnar-pcdir: columnar-cx's library-directory question answered libpq='$$pq' mysqlclient='$$my' on tooling/pc-ubuntu-22.04 (Ubuntu 22.04's libpq.pc names its directory in Libs only, no libdir) — expected /usr/lib/aarch64-linux-gnu for both (cx-private#2039)" >&2; exit 2; fi
	@pq='$(call COLUMNAR_PCDIR,libpq,$(COLUMNAR_PC_FIXTURES)/system-lib)'; \
	  if [ "$$pq" = /usr/lib ]; then echo "check-columnar-pcdir OK — libpq answers /usr/lib on tooling/pc-ubuntu-22.04/system-lib (a Libs -L naming a system directory)"; \
	  else echo "check-columnar-pcdir: columnar-cx's library-directory question answered libpq='$$pq' on tooling/pc-ubuntu-22.04/system-lib, whose Libs -L names /usr/lib, one of pkg-config's own system library directories — expected /usr/lib (pkg-config drops such a -L unless PKG_CONFIG_ALLOW_SYSTEM_LIBS is set; in the ubuntu:22.04 container /usr/lib/<triplet> is one, cx-private#2039)" >&2; exit 2; fi
columnar-arrow: deps-present
	@command -v nix >/dev/null 2>&1 || { echo "columnar-arrow: nix is not on PATH — Apache Arrow is pinned from $(COLUMNAR_NIXPKGS)#arrow-cpp (devbox installs nix); never a skip" >&2; exit 2; }
	@nix --extra-experimental-features 'nix-command flakes' build --out-link '$(COLUMNAR_ARROW)' '$(COLUMNAR_NIXPKGS)#arrow-cpp'
	@test -f '$(COLUMNAR_ARROW)/lib/pkgconfig/parquet.pc' || { echo "columnar-arrow: $(COLUMNAR_ARROW) carries no parquet.pc — the pinned arrow-cpp lost Parquet" >&2; exit 2; }
columnar-cx: check-gate-lock deps-present columnar-arrow
	@test -n '$(COLUMNAR_PQ_DIR)' && test -n '$(COLUMNAR_MY_DIR)' || { echo "columnar-cx: pkg-config under $(DB_REAL_PC) names no libpq or mysqlclient (libpq='$(COLUMNAR_PQ_DIR)' mysqlclient='$(COLUMNAR_MY_DIR)') — the devbox profile carries both; never a skip" >&2; exit 2; }
	@$(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx arrow-shim-shared ARROW_CXXFLAGS='-I$(COLUMNAR_ARROW)/include' ARROW_LDFLAGS='-L$(COLUMNAR_ARROW)/lib -larrow -lparquet'
	@PKG_CONFIG_PATH="$(COLUMNAR_ARROW)/lib/pkgconfig:$(DB_REAL_PC)$${PKG_CONFIG_PATH:+:$$PKG_CONFIG_PATH}" \
	  PKG_CONFIG_PATH_DEFAULTS="$(DB_REAL_PC_DEFAULTS)" \
	  $(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx cli CLI=$(COLUMNAR_CX) CX_DFLAGS='$(COLUMNAR_DFLAGS) $(COLUMNAR_LINK_TRIM)' PORTABLE=true
	@PKG_CONFIG_PATH="$(COLUMNAR_ARROW)/lib/pkgconfig:$(DB_REAL_PC)$${PKG_CONFIG_PATH:+:$$PKG_CONFIG_PATH}" \
	  PKG_CONFIG_PATH_DEFAULTS="$(DB_REAL_PC_DEFAULTS)" \
	  $(MAKE) -C deps/cx-core-code/vcx DEPS_CXD_PATH=$(CURDIR)/deps.cxd DEPS_ROOT_PATH=$(CURDIR)/deps CX_V_PIN=$(CURDIR)/third_party/v/v DEPS_THIRD_PARTY_PATH=$(CURDIR) TOOL_CX=$(VCX_TOOL_CX) CX_STAMP_ROOT=$(CURDIR) DEPS_EXTRA_VPATH=$(CURDIR)/vcx cli-kit CLI_KIT=$(COLUMNAR_KIT) CX_DFLAGS='$(COLUMNAR_DFLAGS)' PORTABLE=true
test-columnar-cx: check-columnar-pcdir columnar-cx
	@test -f deps/cx-platform-store/tooling/columnar_check.cx || { \
	  echo "test-columnar-cx: deps/cx-platform-store/tooling/columnar_check.cx is not there — the check lives in the pinned repository; run \`make deps-sync\`" >&2; \
	  exit 2; }
	@'$(VCX_TOOL_CX)' --allow-all scripts/columnar_cx_link_check.cx '$(COLUMNAR_CX)' --never libarrow,libparquet,libpq,libmysqlclient
	@'$(COLUMNAR_CX)' --allow-all deps/cx-platform-store/tooling/columnar_check.cx
	@for fl in '' --native; do \
	  '$(COLUMNAR_CX)' build $$fl --allow-all deps/cx-platform-store/tooling/columnar_check.cx -o '$(COLUMNAR_BUILD_CHECK)' > '$(COLUMNAR_BUILD_CHECK).build.log' 2>&1 || { echo "test-columnar-cx: cx-columnar build $$fl refused (cx-private#2025): $$(tail -3 '$(COLUMNAR_BUILD_CHECK).build.log')" >&2; exit 1; }; \
	  '$(COLUMNAR_BUILD_CHECK)' > '$(COLUMNAR_BUILD_CHECK).run.log' 2>&1 || { echo "test-columnar-cx: the executable cx-columnar build $$fl wrote does not land columnar (cx-private#2025): $$(tail -3 '$(COLUMNAR_BUILD_CHECK).run.log')" >&2; exit 1; }; \
	  echo "test-columnar-cx: cx-columnar build $$fl writes an executable that lands columnar"; \
	done
	@for e in postgres mysql; do \
	  out=$$('$(COLUMNAR_CX)' --allow-net=127.0.0.1 -e "[\$$sql-open \"$$e://u:p@127.0.0.1:1/db\"]" 2>&1); \
	  case "$$out" in *"cannot load"*) echo "test-columnar-cx: the $$e engine's library did not load at its first open (cx-private#2022): $$out" >&2; exit 1;; \
	    *CXER1101*) echo "test-columnar-cx: the $$e engine is in (CXER1101, no server)";; \
	    *) echo "test-columnar-cx: cx-columnar carries no $$e engine (cx-private#2003): $$out" >&2; exit 1;; esac; \
	done

# THE WEB PUSH LIVE KIT (cx-platform-xap#21's third bullet: live deliveries on
# Chrome, Firefox, Safari and an iOS home-screen install — a person at each
# browser, so the owner runs it). ONE command from a cx-private checkout:
#   make push-kit KIT_SUBJECT=mailto:<your address>
# builds this tree's cx, then serves the pinned xap's push-kit
# (deps/cx-platform-xap/examples/platform/xap/push-kit, xap.md §29) on
# http://localhost:8790/ until Ctrl-C. The VAPID key is kept OUTSIDE the
# pinned checkout ($(PUSH_KIT_KEY), made on the first run and reused after), so
# a deps-sync never drops it and a browser's subscription stays valid across
# runs. KIT_HOST, KIT_PORT, KIT_TLS_CERT and KIT_TLS_KEY pass through (the
# kit's README: an iPhone needs https with a trusted certificate). The first
# line is the kit's own: cx-xap: serving tenant "kit" on http://… ; a push
# that still fails after its retries prints a cx-xap: … undelivered: line.
KIT_SUBJECT ?= mailto:push-kit@example.com
PUSH_KIT_KEY ?= $(HOME)/.cx-push-kit/vapid-key.cx
.PHONY: push-kit
push-kit: build-vcx
	@mkdir -p '$(dir $(PUSH_KIT_KEY))'
	@cd deps/cx-platform-xap/examples/platform/xap/push-kit && \
	  KIT_SUBJECT='$(KIT_SUBJECT)' KIT_KEY_FILE='$(PUSH_KIT_KEY)' \
	  '$(CURDIR)/deps/cx-core-code/vcx/target/cx' --allow-net --allow-read --allow-write --allow-clock --allow-random --allow-env serve.cx

# THE CI/CD DOGFOOD (cx-private#734's exit; cx-platform-flow flow.md §4.26).
# The conformance corpus as a CX pipeline: scripts/ci_dogfood.cx makes every
# hermetic corpus file a [flow] stage whose act is $flow:hermetic-run over a
# [corpus path=] step, graded by `cx corpus --ceiling=` inside the step's work
# directory and cached by identity in $(CI_DOGFOOD_CACHE) — the second run
# serves every unchanged file from the cache (measured on the 30 hermetic files
# of cx-core-code's conformance/stdlib: 106 s graded, then 30 of 30 cached).
# A file whose cases are granted the world or load a module by a relative path
# is listed as effectful and left to the gate's own corpus run. Not a
# TEST_TARGETS step: it is the profile's proof, run on demand.
CI_DOGFOOD_CACHE ?= $(CURDIR)/deps/cx-core-code/vcx/target/ci-cache
CI_DOGFOOD_FILES ?= $(patsubst deps/cx-core-code/%,%,$(wildcard deps/cx-core-code/conformance/stdlib/*.cxd))
.PHONY: ci-dogfood
ci-dogfood: build-vcx
	@cd deps/cx-core-code && '$(CURDIR)/deps/cx-core-code/vcx/target/cx' --allow-read --allow-write --allow-subprocess \
	  '$(CURDIR)/scripts/ci_dogfood.cx' --root=. --cache='$(CI_DOGFOOD_CACHE)' $(CI_DOGFOOD_FILES)

# THE CONNECTOR'S DB CASES (RULED: 1455-a, #1459). kind=db executes every backend
# the build has, so the connector kit's walk on postgres and mysql is graded
# HERE, on the same servers by the same driver: DB_REAL_EXTRA names
# cx-platform-connector's two real-server files as ENGINE=FILE arguments,
# paths from the db pin's root. A file the pinned connector does not carry
# refuses with exit 2 — never a skip. (cx-platform-store's two — the postgres://
# and mysql:// store substrates — went with those store locations,
# cx-platform-store#144.)
DB_REAL_EXTRA := postgres=../cx-platform-connector/conformance/platform/connector_db_postgres.cxd \
                 mysql=../cx-platform-connector/conformance/platform/connector_db_mysql.cxd
test-db-real: build-vcx db-real-cx
	@test -f deps/cx-platform-db/tooling/db_real.cx || { \
	  echo "test-db-real: deps/cx-platform-db/tooling/db_real.cx is not there — the driver lives in the pinned repository (RULED: DBLANE-1); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@cd deps/cx-platform-db && CX_BIN="$(DB_REAL_CX)" "$(DB_REAL_CX)" --allow-all tooling/db_real.cx $(DB_REAL_EXTRA)

## test-ortho-files  The io calls against FIVE REAL SERVERS — read / write /
##                  update x local, http, https, ftp, ftps, sftp, s3 (21 cells)
##                  + missing / no permission / read-only / refused (27 cells,
##                  one io code each) + the standing check that no scheme
##                  answers "not built" (7) — the closing read of
##                  https://github.com/cx-home/cx-private/issues/2125 (design
##                  row P5, RULING BAR-2125 (a)). The driver is
##                  scripts/ortho_files.cx; the servers are ONE Linux
##                  container built from scripts/ortho_files/ (OpenSSH sftp,
##                  vsftpd ftp + explicit-TLS ftps, nginx http + https with
##                  dav PUT / DELETE and a read-only location, MinIO), the
##                  image tagged by the hash of that directory and built when
##                  missing, one fresh container per address form, removed on
##                  every exit path. The runtime is devbox's (colima + docker,
##                  DOCKER_HOST from devbox.json): run it under `devbox run --`.
##                  colima is started when it is down and NEVER stopped (shared).
##                  THE BINARY is ORTHO_CX: by default this tree's build; the
##                  closing read names the platform tarball `make
##                  release-profile-gate` stages, extracted as docs/install
##                  does (ORTHO_CX=<dir>/cx). FTPS_REQUIRE_REUSE=NO only for a
##                  build without cx-platform-net#30. The grid lands in
##                  ORTHO_OUT/grid.txt with every cell's program and answer.
##                  Not in TEST_TARGETS: it needs a container runtime.
ORTHO_CX ?= $(CURDIR)/deps/cx-core-code/vcx/target/cx
ORTHO_OUT ?= $(CURDIR)/deps/cx-core-code/vcx/target/ortho-files
ORTHO_IMAGE ?= cx-ortho-files:$(shell cat scripts/ortho_files/Dockerfile scripts/ortho_files/seed.sh scripts/ortho_files/start.sh | shasum | cut -c1-12)
.PHONY: test-ortho-files
test-ortho-files:
	@test -x "$(ORTHO_CX)" || { \
	  echo "test-ortho-files: no cx at ORTHO_CX=$(ORTHO_CX) — run \`make build-vcx\`, or name the binary under test (the closing read: the platform tarball \`make release-profile-gate\` stages, extracted)" >&2; \
	  exit 2; }
	@ORTHO_CX="$(ORTHO_CX)" ORTHO_IMAGE="$(ORTHO_IMAGE)" "$(TOOL_CX)" --allow-all scripts/ortho_files.cx "$(ORTHO_OUT)"

## test-sso-interop  Identity-provider interop as its own CI step
##                  (#1403): boot the in-tree identity provider at
##                  scripts/sso_interop/idp.cx, drive a real relying party
##                  against it (discovery, the issuer mix-up refusal, all
##                  FIVE client-authentication methods including
##                  client_secret_jwt, PKCE, JWKS key selection by kid AND
##                  the §5.1 one bounded re-fetch across a provider that
##                  publishes TWO SUCCESSIVE key sets (#1405), refresh
##                  rotation AND §12.2 revalidation, UserInfo, the RFC
##                  9207 `iss` refusal, the machine grant, SAML over the
##                  wire, and SAML with the assertion ENCRYPTED
##                  end to end), tear down. Refuses if :8793 is already
##                  served. This is the ONLY step that grades the
##                  networked half of the SSO stack.
##
##                  THE SCRIPT MOVED AND THE STEP DID NOT (RULED: RS-12,
##                  #1591 item 11). The script and the four programs it
##                  drives are cx-platform-sso's now; the step runs them
##                  out of the pinned checkout deps.cxd names, against
##                  THIS tree's binary. It stays here because it is the
##                  only thing that grades the networked half against a
##                  cx the front door built: the component repository's
##                  own gate is `cx lint` plus `cx corpus` (RS-16) over a
##                  RELEASED cx, which is a different question. The script
##                  cds to its own directory, so every path inside it
##                  resolves in the checkout; CX_BIN is what crosses.
.PHONY: test-sso-interop
test-sso-interop: build-vcx
	@test -f deps/cx-platform-sso/scripts/sso_interop.sh || { \
	  echo "test-sso-interop: deps/cx-platform-sso/ is not there — the script lives in the pinned repository now (RS-12); run \`make deps-sync\`" >&2; \
	  exit 2; }
	@CX_BIN="$(CURDIR)/deps/cx-core-code/vcx/target/cx" bash deps/cx-platform-sso/scripts/sso_interop.sh

# ── <cx-diagram> web-component offline step (#1015) ────────────────────────────
# Sibling of the playground's no-CDN gate (#1007), for the OTHER surface that
# was still script-loading mermaid@10 from jsDelivr: tooling/web/cx-diagram.js,
# cx-tooling's since its leave and staged from its pinned checkout under deps/
# (RULED: RS-12, D59a) beside the one vendored mermaid this tree keeps.
#
# ONE ARTIFACT, NOT TWO PINS — the same discipline #1007 set. The repo keeps a
# single vendored mermaid (scripts/gen_guide/playground/vendor/, pin of record in
# its README: 10.9.8 UMD, SHA-256 recorded). This target does NOT add a second
# 3.3 MB copy to git; it STAGES that one file beside the component, exactly as
# `build-playground` stages the playground's docroot. The component resolves
# `./vendor/mermaid.min.js` against its own script URL, so the staged layout is
# what a consumer copying the pair out would reproduce.
#
# Deliberately its own target rather than a hook in build-playground: the two
# surfaces ship separately, and this one needs no emcc and no wasm.
.PHONY: stage-web-component
stage-web-component:
	@echo "[stage-web-component] staging dist/web-component-preview/"
	@rm -rf dist/web-component-preview
	@mkdir -p dist/web-component-preview/vendor
	@cp deps/cx-tooling/tooling/web/cx-diagram.js dist/web-component-preview/
	@cp deps/cx-tooling/tooling/web/demo.html dist/web-component-preview/
	@cp scripts/gen_guide/playground/vendor/mermaid.min.js dist/web-component-preview/vendor/
	@cp scripts/gen_guide/playground/vendor/LICENSE-mermaid.txt dist/web-component-preview/vendor/
	@echo "[stage-web-component] docroot ready — open dist/web-component-preview/demo.html"

## test-web-component-offline  The #1015 no-CDN gate for <cx-diagram>: the
##                  component carries no off-origin URL, demo.html loads no
##                  off-origin script, and the staged renderer is the ONE
##                  vendored bundle byte-for-byte (never a second pin).
# On a run (#1763): a TEST_TARGETS step, so code.md §10.1.4's MUST — the
# component renders client-side with no server round-trip — is graded by the
# post-merge run, not by hand (scripts/spec_invariants_exempt.cxd names it).
.PHONY: test-web-component-offline
test-web-component-offline: stage-web-component
	@$(TOOL_CX) --allow-all scripts/test_web_component_offline.cx

# ── #1370 — the shim archives are linkable by Apple's ld ──────────────────────
# Every object member of deps/cx-core-code/vcx/target/libcx_re2_shim.a (and libcx_arrow_shim.a
# when it exists) begins on an 8-byte boundary. The devbox `ar` pads to 2 and
# Apple's ld refuses such an archive, so a checkout built inside devbox could
# not be linked with the OS toolchain — and nothing said so until the link.
# The shim rules run the same check when they write the archive; this step
# catches the archive a checkout already HAS. Not an archive at all (a build
# that never produced one) is a red too: the step grades the artifact.
.PHONY: check-shim-archives
check-shim-archives: build-vcx-dev
	@"$(TOOL_CX)" --allow-all scripts/check_archive_alignment.cx deps/cx-core-code/vcx/target/libcx_re2_shim.a $(wildcard deps/cx-core-code/vcx/target/libcx_arrow_shim.a)
	@echo "check-shim-archives: every shim archive member is 8-byte aligned"
