SHELL  := /bin/bash
# Use the patched V from third_party/v/ which carries the
# vlang/v#27178 (shared-lib GC thread-init) + #27179 (gc.h
# standalone-C) fixes plus the macOS hardened-runtime libgc
# source-compile bypass. Falls back to PATH-resolved `v` ONLY under an explicit
# CX_ALLOW_PATH_V=1 — see the refusal below (#1063).
CX_V_PIN := $(CURDIR)/../third_party/v/v
V      := $(if $(wildcard $(CX_V_PIN)),$(CX_V_PIN),v)
# The tcc V ships beside the pinned v (thirdparty/tcc: tcc.exe + lib/libtcc1.a)
# is the run-time native tier's compiler (cx-private#2050): a `cx run` script's
# hot functions compile with it in tens of milliseconds. Its directory is baked
# into cx (-d cx_tcc_dir, VERSION_DEFINES) and copied into the link kit
# (native-kit/tcc, cli-kit); empty when the tree has none, and the tier then
# builds with cc as before.
CX_TCC_DIR := $(if $(wildcard $(CX_V_PIN)),$(abspath $(dir $(CX_V_PIN))thirdparty/tcc),$(shell d=$$(dirname "$$(readlink -f "$$(command -v v)" 2>/dev/null)"); test -x "$$d/thirdparty/tcc/tcc.exe" && echo "$$d/thirdparty/tcc"))
# CX_TCC_HOST: the directory's tcc is the HOST's — its tcc.exe runs here and its
# -v names this host's arch and OS ('tcc version … (AArch64 Darwin)'; uname -m's
# arm64 is tcc's AArch64). A kit of another OS or arch, or a tcc.exe that does
# not run here (a Linux build in a container over a macOS V tree: Mach-O
# tcc.exe and libtcc.a), is no kit — linking it left every tcc_* call undefined
# (https://github.com/cx-home/cx-core-code/issues/318).
CX_TCC_HOST := $(if $(wildcard $(CX_TCC_DIR)/tcc.exe),$(shell m=$$(uname -m); test "$$m" = arm64 && m=aarch64; "$(CX_TCC_DIR)/tcc.exe" -v 2>/dev/null | grep -qiF "($$m $$(uname -s))" && echo yes))
# CX_TCC_KIT: the tcc directory cx bakes in and its kit carries — set only when it
# holds both tcc.exe and lib/libtcc1.a (what native_tcc_dir looks for) and that
# tcc is the host's (CX_TCC_HOST); a V tree without libtcc1.a (an x86 V's
# thirdparty/tcc) or with another host's tcc builds with cc as before.
CX_TCC_KIT := $(if $(and $(CX_TCC_HOST),$(wildcard $(CX_TCC_DIR)/tcc.exe),$(wildcard $(CX_TCC_DIR)/lib/libtcc1.a)),$(CX_TCC_DIR))
# CX_LIBTCC_DEFINE: the kit's V tree carries libtcc (lib/libtcc.a, the same V
# that builds cx: @VEXEROOT/thirdparty/tcc) — cx links it and the tier's first
# build compiles in memory, with no library file, signature or dlopen
# (vcx/code/native_tcc_mem_notd_wasm32_emcc.v, cx-private#2088)
CX_LIBTCC_DEFINE := $(if $(and $(CX_TCC_KIT),$(wildcard $(CX_TCC_KIT)/lib/libtcc.a),$(wildcard $(CX_TCC_KIT)/include/libtcc.h)),-d cx_libtcc)
TARGET := target

# DEPS_CXD_PATH / DEPS_ROOT_PATH — overridable so the front door that pins
# this repository (deps/cx-core-code/vcx, K7a) can point this Makefile at
# ITS OWN deps.cxd/deps/ (which names every product this build assembles),
# not this repository's own two-line one; a standalone build of this
# repository keeps the defaults, which name only cx-core-data.
DEPS_CXD_PATH  ?= ../deps.cxd
DEPS_ROOT_PATH ?= ../deps
# DEPS_THIRD_PARTY_PATH — same reason: third_party/re2 and third_party/v
# are repo=cx (RULED: D68a); the front door's recursive build points this
# at ITS OWN third_party/, a standalone build of this repository keeps
# looking one directory up (its own worktree convention).
DEPS_THIRD_PARTY_PATH ?= $(CURDIR)/..

# ── the pinned V roots (RULED: RS-7, RS-12, RS-24) ───────────────────────────
# Every deps.cxd row carrying v-fork= (cx-core-data's cx/cli/fixtures/arrow,
# cx-platform-net's cxnet/transport) is compiled from its pin through -path:
# a NEW V repository is one deps.cxd row, nothing here edited. Derived by
# grep, not `cx`, so a `make clean` tree with its deps/ still builds with no
# cx present.
CX_EMPTY        :=
CX_SPACE        := $(CX_EMPTY) $(CX_EMPTY)
CX_DEPS_V_REPOS := $(shell grep -oE '\[dep [^]]*v-fork=[0-9a-f]+' $(DEPS_CXD_PATH) 2>/dev/null | grep -oE 'repo=[^] ]+' | sed 's/^repo=//')
DEPS_EXTRA_VPATH ?=
DEPS_EXTRA_CMD_DIR ?=
CX_DEPS_VPATH   := $(subst $(CX_SPACE),|,$(strip $(DEPS_EXTRA_VPATH) $(foreach r,$(CX_DEPS_V_REPOS),$(abspath $(DEPS_ROOT_PATH))/$(r)/vcx) @vmodules @vlib))
export VFLAGS   := -path "$(CURDIR)|$(or $(CX_DEPS_VPATH),@vmodules|@vlib)"
# The module directories of every pinned V root, so a build-input roster that
# watches them hashes the pinned bytes and a pin bump relinks (RULED: RS-7).
DEPS_V_ROOTS := $(filter-out @%,$(subst |, ,$(CX_DEPS_VPATH)))
# Left as absolute paths, deliberately (K7a): a relative shortening needs to
# know how many ../ separate CURDIR from DEPS_ROOT_PATH, and that count is
# NOT fixed -- one ../ in a standalone build (DEPS_ROOT_PATH defaults to
# ../deps, one level up plus the literal "deps"), two in the front door's
# assembled build (DEPS_ROOT_PATH is passed as the front door's OWN deps/,
# already two levels up from deps/cx-core-code/vcx with no "deps" literal
# to descend into again). `v` and every $(wildcard) consumer here take an
# absolute directory exactly as well as a relative one; check-build-input-
# roster normalizes both DEPS_V_DIRS and the roster it is compared against
# to the same short label independently, below.
DEPS_V_DIRS  := $(filter-out %/target %/tests,$(patsubst %/,%,$(foreach r,$(DEPS_V_ROOTS),$(filter %/,$(wildcard $(r)/*/)))))

# XAP_DIR — the build ENTRY directory (a positional arg to `v`, not an
# import): xap composes the platform (RS-24, D31a) so it is what libcx and
# the CLI build FROM. K3 (cx-platform-xap's leave): vcx/xap/ is no longer
# local, so this falls back to the pinned checkout `-path` already resolves
# imports through; a repo that has not done its own leave keeps the local
# directory (RS-8: the mover fixes only the wall its own leave opens).
XAP_DIR := $(if $(wildcard xap),xap,$(firstword $(filter %/xap,$(DEPS_V_DIRS))))

# LIB_ENTRY — the directory libcx builds FROM (lib, lib-dev, check-prod and
# check-build-input-roster's libcx row): xap by default. A front door whose
# own module registers the package repositories' bundled sources passes the
# entry that imports xap AND that module as CX_LIB_ENTRY (cx-core-code#72
# step 3, RULED: STREAM-1): xap, a repository of its own, cannot import a
# front-door module, and `code` no longer embeds those sources itself.
LIB_ENTRY := $(or $(CX_LIB_ENTRY),$(XAP_DIR))

# cx-core-data's pinned checkout specifically (RULED: RS-7, RS-12): its V
# modules (cx, cli, fixtures, arrow, the data profile's cmd_data and the re2
# shim) are compiled from here through -path, named directly by the recipes
# below, and its data-language corpus is graded from here — nothing of it is
# tracked in this tree any more. deps.cxd names the sha.
CXD   := $(DEPS_ROOT_PATH)/cx-core-data
CXD_V := $(CXD)/vcx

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
ifneq ($(origin NIX_HARDENING_ENABLE),undefined)
export NIX_HARDENING_ENABLE := $(filter-out fortify fortify3,$(NIX_HARDENING_ENABLE))
endif

# v0.9.0 — cx's DEFAULT memory model is architecture E (`-gc e`): the
# Perceus-disciplined RC front line + the precise STW vgc tracing backstop.
# Every cx build (lib + cli, prod + dev) passes it explicitly. The flip lives at
# the cx build level — NOT V's global pref.v default — so the patched V stays a
# general-purpose compiler whose own default (boehm) keeps the full V test suite
# green; cx is simply E's first first-class adopter. Concurrent mark remains a
# separate opt-in (`-d vgc_concurrent`); STW E is the default path. Override for
# debugging with e.g. `make CX_GC='-gc boehm' build`.
CX_GC  ?= -gc e

# ── Platform detection ────────────────────────────────────────────────────────

UNAME_S := $(shell uname -s)
# AR_STATIC writes a static archive Apple's ld will read (#1370). Inside devbox
# the first `ar` on PATH is the nix GNU-style one, which pads members to 2
# bytes; Apple's ld requires every 64-bit Mach-O member on an 8-byte boundary
# and REFUSES the archive ("member 'cx_re2_shim.o' not 8-byte aligned"). So on
# darwin the archive is written by the OS libtool (an absolute path — the nix
# PATH may carry a GNU libtool with a different CLI), and every shim rule then
# proves its members aligned (scripts/check_archive_alignment.sh) so a bad
# archive fails here, at the rule, not at a link three steps later.
ifeq ($(UNAME_S), Darwin)
  AR_STATIC := /usr/bin/libtool -static -o
else
  AR_STATIC := ar rcs
endif
# The alignment proof is for Apple's ld alone: GNU ar on Linux pads members to
# 2 bytes and GNU ld reads them (the v0.18.0-pre.1 cut's linux-arm64 build
# failed at this rule on an archive Linux links fine), so off darwin the check
# is a no-op.
# CXMACH-1: the front door converts its scripts to cx. When it passes TOOL_CX (a
# cx that runs scripts/*.cx) and the cx form of a build helper is in its tree,
# the helper runs as that cx program; otherwise the shell form runs, as before.
# Either order of landing works: this file never names a form that is absent.
# A clean machine with no cx yet builds through the shell forms until the
# front door retires them, and from then on it needs TOOL_CX (a released cx).
# TOOL_CX must not be an artifact this file repairs in place (target/cx): a
# copy of it, or another build, runs the helper.
TOOL_CX ?=
cx_helper = $(if $(and $(TOOL_CX),$(wildcard $(DEPS_THIRD_PARTY_PATH)/scripts/$(1).cx)),$(TOOL_CX) --allow-all $(DEPS_THIRD_PARTY_PATH)/scripts/$(1).cx,$(2) $(DEPS_THIRD_PARTY_PATH)/scripts/$(1).sh)
ifeq ($(UNAME_S), Darwin)
  CHECK_AR_ALIGN := $(call cx_helper,check_archive_alignment,sh)
else
  CHECK_AR_ALIGN := true
endif
ifeq ($(UNAME_S), Darwin)
  LIB_EXT  := dylib
  LIB_NAME := libcx.dylib
  STRIP    := strip -x
  # #1102 — repoint Nix-store load paths at the OS copy after every link, so
  # a macOS artifact is loadable off the build machine. No-op on Linux,
  # which links by soname. See scripts/portable_links.sh for the why.
  PORTABLE := $(call cx_helper,portable_links,)
else
  LIB_EXT  := so
  LIB_NAME := libcx.so
  STRIP    := strip --strip-unneeded
  PORTABLE := true
endif

LIB  := $(TARGET)/$(LIB_NAME)
CLI  := $(TARGET)/cx
# The dev CLI is a SEPARATE artifact at a SEPARATE path (#1312), exactly as
# LIB_DEV is to LIB. `make test` runs prod steps and dev steps in ONE -j storm;
# while both wrote $(TARGET)/cx they clobbered each other mid-exec.
CLI_DEV := $(TARGET)/cx-dev

ifeq ($(UNAME_S), Darwin)
  LIB_ARROW_NAME := libcx_arrow.dylib
else
  LIB_ARROW_NAME := libcx_arrow.so
endif
LIB_ARROW := $(TARGET)/$(LIB_ARROW_NAME)

# Production C flags: -O2 (FLAGS-1), all debug overhead removed.
# -Os    : optimize for size (smaller than -O3 for this codebase)
# -DNDEBUG -DNO_DEBUGGING : remove assertions and V debug helpers
# -fwrapv: defined integer overflow semantics (matches -prod behaviour)
# FLAGS-1 (owner 2026-10-13, cx-private#1928, #136): -O2, not -Os. -Os dated from an
# April "production-optimised builds" commit with no ruling; measured at one sha on ep-2
# (-Os vs -O2, interleaved, 3 rounds): csv-aggregate -11.8 %, json parse +13/+14 %, json
# emit +21/+26 %, sql insert +12.7 %, template-render +7.3 %, HTTP c128 +4.1 %; peak RSS
# +1-3 % on the batch rows, -15.7 % at c10k; binary 19.2 -> 23.3 MB. Note that V's -prod
# (lib only, see the cli comment) would add -O3 -flto; an explicit -O here wins over
# the -O3, and -flto stays on the lib. PGO is the second step (build-pgo).
PROD_CFLAGS := -O2 -DNDEBUG -DNO_DEBUGGING -fwrapv

# cx-core-code#145: the cli's link order. A run touches ~1,000 of the cli's functions, and ld64 lays them out in source
# order across 27 MB of __TEXT, so each sits on a 16 KB page of its own: `cx --version` kept 6.2 MB of code resident,
# fannkuch-redux 11 at the default width 6.8 MB of its 14 MB warm peak. cli.order (written by `make cli-order`: the
# functions a training run enters, first entry first) puts them together; -falign-functions=64 keeps each function's
# loops on the cache-line offsets the compiler chose — the order alone moved them and cost 3-7 % of wall time on the same
# run, both together read even (box-2, informal x4: warm 2.88-2.89 s both; peak 13.87-14.21 -> 10.93-11.33 MB, cold
# 16.75-17.26 -> 13.74-14.26 MB; `cx --version` 7.14 -> 5.73 MB). Mach-O's linker only (-order_file); build-pgo
# passes its own order (PGO_ORDER_CFLAGS) and clears this one.
CLI_ORDER := $(CURDIR)/cli.order
ifeq ($(UNAME_S),Darwin)
ifneq ($(wildcard $(CLI_ORDER)),)
CLI_LAYOUT_CFLAGS := -falign-functions=64 -Wl,-order_file,$(CLI_ORDER)
endif
endif

# https://github.com/cx-home/cx-examples/issues/249: the cli's hot string literals. A run reads few of the cli's
# 1.3 MB of string literals — `cx --version` 779 of them, 12 KB; an interpreted mandelbrot 1,438, 26 KB (map keys
# hashed at start-up, builtin and directive names) — and the linker lays every literal out where the generated C first
# names it, so they lay on 57 and 64 of the section's 80 16 KB pages: ~1 MB of every run's resident set (box-2 arm64,
# core 943a430b, scripts/cli_order/strings_trace.c). cli.strings.c (written by `make cli-strings`: the literals a
# training run reads, first read first) names them, each at a 16-byte place; its object (CLI_STRINGS_OBJ, compiled by the
# cli's rule) is handed to the linker before the generated C's (-Wl,<object>: V passes -cflags ahead of its own source, and
# to its third-party objects' compiles too, where a second source is refused and a linker input ignored), and ld64 keeps
# each literal at the place of its most strictly aligned copy, the first object's on a tie — the list's are 16-aligned, so
# a static library's 16-aligned __cstring (Homebrew's libsqlite3.a) takes none of them (cx-core-code#320) — and the read
# ones lie together (8 pages for `cx --version`). Mach-O only, as the
# order file; build-pgo and cli-order clear CLI_LAYOUT_CFLAGS and with it this.
CLI_STRINGS := $(CURDIR)/cli.strings.c
ifeq ($(UNAME_S),Darwin)
ifneq ($(wildcard $(CLI_STRINGS)),)
CLI_STRINGS_OBJ := $(abspath $(TARGET))/cli.strings.o
CLI_LAYOUT_CFLAGS += -Wl,$(CLI_STRINGS_OBJ)
endif
endif

CONFORMANCE_CORE := $(CXD)/conformance/core.cxd
CONFORMANCE_EXT  := $(CXD)/conformance/extended.cxd
CONFORMANCE_XML  := $(CXD)/conformance/xml.cxd
CONFORMANCE_MD   := $(CXD)/conformance/md.cxd
CONFORMANCE_DIFF := $(CXD)/conformance/diff.cxd
CONFORMANCE_LINT := $(CXD)/conformance/lint.cxd
CONFORMANCE_NS       := $(CXD)/conformance/namespaces.cxd
CONFORMANCE_TABLE    := $(CXD)/conformance/table.cxd
CONFORMANCE_TABLE_TRANSPARENCY := $(CXD)/conformance/table_transparency.cxd
CONFORMANCE_IDENTITY := $(CXD)/conformance/identity.cxd
# corpus audit G1/G4 (C8/I0): Tier-1 hash + binary-AST codec families.
CONFORMANCE_IDENTITY_HASH := $(CXD)/conformance/identity_hash.cxd
CONFORMANCE_AST_BIN       := $(CXD)/conformance/ast_bin.cxd
# I1 manifest row 8 (audit C4): pre-I1 operator-head pins.
CONFORMANCE_OPERATOR_HEADS := $(CXD)/conformance/operator_heads.cxd
# v0.8.0: atom scalar kind.
CONFORMANCE_ATOMS    := $(CXD)/conformance/atoms.cxd
CONFORMANCE_DELIMITED := $(CXD)/conformance/delimited.cxd
CONFORMANCE_YAML      := $(CXD)/conformance/yaml.cxd
CONFORMANCE_CONVERSIONS := $(CXD)/conformance/conversions.cxd
CONFORMANCE_DATA_BIN_CHUNKED  := $(CXD)/conformance/data_bin_chunked.cxd
CONFORMANCE_DATA_BIN_COMPRESS := $(CXD)/conformance/data_bin_compression.cxd
CONFORMANCE_DATA_BIN_SCHEMA   := $(CXD)/conformance/data_bin_schema_driven.cxd
CONFORMANCE_DATA_BIN_ARROW    := $(CXD)/conformance/data_bin_arrow.cxd
CONFORMANCE_SCHEMA_VALIDATE   := $(CXD)/conformance/schema_validate.cxd
# #421: [?cx include] no-resolution baseline (inc-001..inc-003). The suite
# existed but was never wired into `conform`, so the gate stayed silently
# green while the CLI's program reading regressed on [?cx …].
CONFORMANCE_INCLUDE  := $(CXD)/conformance/include.cxd
# G12 (corpus audit, pre-I2): the streaming-write family gets a V step — the
# reference implementation was untested against its own 17 fixtures (incl.
# the W001–W013 negative contract); only the FFI harnesses drove them.
CONFORMANCE_STREAMING_WRITE := $(CXD)/conformance/streaming_write.cxd
# G10 (corpus audit, pre-I2): the lockfile Ring-0 document surface.
CONFORMANCE_LOCKFILE := $(CXD)/conformance/lockfile.cxd
# fmt.cxd — the G6 formatting suite (I3); runner tests/runners/fmt/.
CONFORMANCE_FMT := $(CXD)/conformance/fmt.cxd

.PHONY: all build build-dev check-prod lib lib-dev lib-arrow lib-arrow-dev arrow-shim arrow-shim-shared lib-arrow-files lib-arrow-files-dev re2-shim cli cli-dev conform conform-streaming-write conform-lockfile conform-core conform-ext conform-xml conform-md conform-diff conform-lint conform-ns conform-table conform-table-transparency conform-identity conform-identity-hash conform-ast-bin conform-operator-heads conform-atoms conform-delimited conform-yaml conform-conversions conform-data-bin-chunked conform-data-bin-compress conform-data-bin-schema conform-data-bin-arrow conform-schema-validate conform-include conform-fmt clean

# ── Targets ───────────────────────────────────────────────────────────────────

all: build

build: re2-shim lib cli

# ── build-pgo — profile-guided optimization of the product (FLAGS-1, cx-private#1928, #136) ──
# 1. the instrumented build: PROD_CFLAGS + -fprofile-generate into $(PGO_DIR)/raw;
# 2. scripts/pgo_train.sh runs it over the conformance corpus and the Benchmarks Game at
#    small size; 3. the profile; 4. the profile-use build. The profile is regenerated by
# this target every time, never checked in and never stale (the directory is emptied
# first); a training run that writes no profile FAILS the target — there is no silent
# fallback to the plain -O2 build. What the release builds (PGO-1: scripts/tag_release.sh,
# scripts/release_linux.sh through cx-private's build-vcx-pgo).
# Two compilers, one target (PGO-1): clang (macOS, devbox) writes .profraw files that
# llvm-profdata merges into one .profdata; gcc (the Linux release container) writes one
# .gcda per object under the same directory and reads that directory back as it is
# (-fprofile-partial-training keeps the code the training run never reached optimized for
# speed, as clang's profile does). Both builds run V with -keepc under VTMP=$(PGO_DIR)/vtmp,
# so the generated C has ONE path in both: V names it with a fresh ULID otherwise, and a
# profile keys every static function (clang: "<file>;<fn>", ~600 of them) and every gcc
# .gcda file by that path — the use build would match none of them. The per-function notes a partial profile produces are
# quieted; they do not hide a missing profile. Measured on ep-2 at 13b95ca04 against -Os:
# see cx-private#1928 (the -O2 and the PGO tables).
PGO_DIR := $(abspath $(TARGET)/pgo)
PGO_PROFILE := $(PGO_DIR)/cx.profdata
PGO_CLANG := $(shell cc --version 2>/dev/null | grep -qi clang && echo 1)
LLVM_PROFDATA ?= $(shell xcrun -f llvm-profdata 2>/dev/null || command -v llvm-profdata || echo llvm-profdata)
ifeq ($(PGO_CLANG),1)
PGO_GEN_CFLAGS = -fprofile-generate=$(PGO_DIR)/raw
# https://github.com/cx-home/cx-core-code/issues/464: no machine outliner (-mno-outline). With a profile, clang moves
# repeated instruction runs of the whole program into shared OUTLINED_FUNCTIONs (39,000 of them, 458,000 calls), hot
# functions included, and which functions it takes them from changes with any small change of the profile: two builds of one
# core differed by 8 % in instructions on JSON to JSON because builtin__array_push made 28 outlined calls in one and none in
# the other. Off, on the same two profiles: that row -6.5 / -2.6 % instructions, `cx --version` 6.00 -> 5.31 MB
# resident (the shared pieces lay on pages of their own), the stripped binary 30.3 -> 33.8 MB (plain -O2: 36.7).
PGO_USE_CFLAGS = -fprofile-use=$(PGO_PROFILE) -mno-outline -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date
PGO_FOUND = ls $(PGO_DIR)/raw/*.profraw >/dev/null 2>&1
PGO_MERGE = $(LLVM_PROFDATA) merge -output=$(PGO_PROFILE) $(PGO_DIR)/raw/*.profraw
# cx-private#1977 (L4): the link order. A typical program's code (start-up, the module loader,
# the evaluator, the codecs) was spread over the 25 MB __text in source order, and every
# 16 KB page that holds one function it runs stays resident: json-codec 1 KB kept 6.96 MB of
# cx's own __TEXT resident against Python's 2.82 MB. scripts/pgo/records.cx (a record-shaped
# program of its own data) runs once more on the instrumented build into a profile of its
# own, and scripts/pgo/order.cx lists the functions it entered, most entered first, as the
# profile-use build's order file: 6.06 MB resident, json-codec 1 KB peak RSS 15.20 -> 14.53 MB
# and csv-aggregate 100 MB 34.2 -> 32.7 MB on box-2. Mach-O's linker only (-order_file).
ifeq ($(shell uname -s),Darwin)
PGO_ORDER := $(PGO_DIR)/cx.order
PGO_ORDER_STEP = rm -rf $(PGO_DIR)/order && mkdir -p $(PGO_DIR)/order/work \
	&& LLVM_PROFILE_FILE=$(PGO_DIR)/order/records-%p.profraw $(abspath $(CLI)) --allow-read --allow-write --allow-clock $(CURDIR)/../scripts/pgo/records.cx $(PGO_DIR)/order/work >/dev/null \
	&& $(LLVM_PROFDATA) merge --text -output=$(PGO_DIR)/order/records.txt $(PGO_DIR)/order/records-*.profraw \
	&& LLVM_PROFILE_FILE=$(PGO_DIR)/order/tool-%p.profraw $(abspath $(CLI)) --allow-read --allow-write $(CURDIR)/../scripts/pgo/order.cx $(PGO_DIR)/order/records.txt $(PGO_ORDER) \
	&& test -s $(PGO_ORDER) || { echo "build-pgo: no link order written to $(PGO_ORDER)" >&2; exit 1; }
PGO_ORDER_CFLAGS = -Wl,-order_file,$(PGO_ORDER)
else
PGO_ORDER_STEP = @true
PGO_ORDER_CFLAGS =
endif
else
# gcc's counters are plain increments unless asked: cx trains on many threads (the collector's
# markers, [par], the executors), and racing increments left store__journal_stdlib_builtin's
# arcs "not flow-consistent" — a hard error at -fprofile-use (the release_linux.sh proof,
# 21:4xZ 10-13). Atomic updates make the counts exact; -fprofile-correction stays as gcc's
# documented guard for a multithreaded profile.
PGO_GEN_CFLAGS = -fprofile-generate=$(PGO_DIR)/raw -fprofile-update=atomic
PGO_USE_CFLAGS = -fprofile-use=$(PGO_DIR)/raw -fprofile-partial-training -fprofile-correction -Wno-missing-profile
PGO_FOUND = find $(PGO_DIR)/raw -name '*.gcda' | grep -q .
PGO_MERGE = @echo "build-pgo: gcc reads the .gcda files under $(PGO_DIR)/raw as written"
endif
.PHONY: build-pgo
build-pgo:
	rm -rf $(PGO_DIR) && mkdir -p $(PGO_DIR)/raw $(PGO_DIR)/vtmp
	VTMP=$(PGO_DIR)/vtmp $(MAKE) build VQUIET="$(VQUIET) -keepc" CLI_LAYOUT_CFLAGS= PROD_CFLAGS="$(PROD_CFLAGS) $(PGO_GEN_CFLAGS)"
	sh $(CURDIR)/../scripts/pgo_train.sh $(abspath $(CLI))
	@$(PGO_FOUND) || { echo "build-pgo: the training run wrote no profile under $(PGO_DIR)/raw" >&2; exit 1; }
	$(PGO_MERGE)
	$(PGO_ORDER_STEP)
	VTMP=$(PGO_DIR)/vtmp $(MAKE) build VQUIET="$(VQUIET) -keepc" CLI_LAYOUT_CFLAGS= PROD_CFLAGS="$(PROD_CFLAGS) $(PGO_USE_CFLAGS) $(PGO_ORDER_CFLAGS)"
	@echo "build-pgo: $(CLI) built with the profile of this tree's training run"

# Unoptimised dev build (lib + cli without -prod/-Os). Functionally
# identical for testing; compiles much faster. The test path uses this;
# the shipped binary uses `build`.
# #1212: -dev accepts shapes -prod REJECTS (e.g. a reference stored into a value
# slot, `el = parent_node.element()`) — a targeted -dev step can be green on code
# the shipped build refuses. `make check-prod-build` (root Makefile, ~2 s) is the
# checker; scripts/test_changed.sh now runs it on every changed set.
build-dev: re2-shim lib-dev cli-dev

# ── RE2 shim (Phase 7.74c-schema-validator-v-core) ───────────────────────────
# Compiles the C++ wrapper at vcx/deps/re2_shim/re2_shim.cc into a
# static archive that libcx + cli link against. RE2 itself is VENDORED
# (#573): third_party/re2, submodule-pinned to the last pre-abseil
# release (2023-03-01) and built as a static archive in-tree — so the
# shipped binaries carry no system-re2 dependency (the Homebrew re2
# dylib drags ~60 abseil dylibs; bare runners aborted at dyld until
# `brew install re2`) and the build is fully source-deterministic.
# The shim uses only the stable compile/match/replace RE2 API, which is
# identical across that pin and later releases. See spec/abi.md §3
# capability bit 25 + spec/schema.md §7 for the centralisation
# rationale; BSD-3 license text ships with the release tarballs.

RE2_SHIM_SRC := $(CXD_V)/deps/re2_shim/re2_shim.cc
RE2_SHIM_LIB := $(TARGET)/libcx_re2_shim.a
RE2_VENDOR   := $(DEPS_THIRD_PARTY_PATH)/third_party/re2
RE2_STATIC   := $(RE2_VENDOR)/obj/libre2.a
RE2_INC      := -I$(RE2_VENDOR)

# ── the pinned V roots and the native link inputs (RULED: RS-7, RS-12) ──────
# RS-7: a pinned repository is "read by the V build via `-path`". Every V
# compile below gets `-path "<this dir>|<pinned roots>|@vmodules|@vlib"`
# through VFLAGS, which V reads ahead of its own arguments — so the recipes,
# `v test`'s per-file compiles and -print-v-files all resolve `import cx` the
# same way, and a recipe line did not have to change to get it.
#
# CX_DEPS_VPATH is the value `cx deps sync --vpath` prints for ../deps.cxd, with
# absolute roots (spec §3.3: deps/<repo>/vcx per V repository row, in document
# order, then @vmodules|@vlib), derived by grep so a tree with no cx still
# builds; the root Makefile's deps-present refuses a tree where it disagrees
# with what `cx deps sync --vpath` answers. THIS directory comes first because V already searches
# it first for every file under it (it is the v.mod folder) — stating it makes
# the order a reader sees the order V applies. A module that LEFT this tree is
# therefore found in its pin, and a stale untracked copy left under vcx/ would
# shadow it: the root Makefile's deps-present refuses that tree before V runs.
#
# A NEW V REPOSITORY IS ONE deps.cxd ROW. Its root joins CX_DEPS_VPATH, its
# module directories join DEPS_V_DIRS below and so every build-input roster
# and the build identity hash, with nothing in this file edited.
#
# CX_NATIVE_DEFINES: module `cx` links the RE2 shim archive and the vendored
# libre2 the two rules above build. It used to name them as @VMODROOT/target
# and @VMODROOT/../third_party/re2 -- this tree's layout, which a pinned
# checkout does not have: V resolves @VMODROOT from the nearest v.mod above
# the source file and stops at a .git, so from deps/ it refuses the file. The
# module now spells both as $d() values with @DIR-relative defaults (its own
# repository's layout), and this build says where it wrote them. Module
# `arrow`'s file-I/O build (-d cx_arrow_files) names its shim archive the
# same way (cx_arrow_shim_lib); the value is read only when that file compiles.
CX_EMPTY        :=
CX_SPACE        := $(CX_EMPTY) $(CX_EMPTY)
CX_DEPS_V_REPOS := $(shell grep -oE '\[dep [^]]*v-fork=[0-9a-f]+' $(DEPS_CXD_PATH) 2>/dev/null | grep -oE 'repo=[^] ]+' | sed 's/^repo=//')
DEPS_EXTRA_VPATH ?=
DEPS_EXTRA_CMD_DIR ?=
CX_DEPS_VPATH   := $(subst $(CX_SPACE),|,$(strip $(DEPS_EXTRA_VPATH) $(foreach r,$(CX_DEPS_V_REPOS),$(abspath $(DEPS_ROOT_PATH))/$(r)/vcx) @vmodules @vlib))
CX_V_SEARCH       := $(CURDIR)|$(or $(CX_DEPS_VPATH),@vmodules|@vlib)
CX_NATIVE_DEFINES := -d cx_re2_lib_dir=$(abspath $(TARGET)) -d cx_re2_static=$(RE2_STATIC) -d cx_arrow_shim_lib=$(abspath $(TARGET))/libcx_arrow_shim.a
export VFLAGS     := -path "$(CX_V_SEARCH)" $(CX_NATIVE_DEFINES)
# The module directories of every pinned V root, spelled relative to this
# directory the way the rosters below spell ../stdlib — every directory, not
# only the ones a given artifact compiles: an input watched and not read costs
# a hash, one read and not watched costs a stale binary (#984, #1071, #1616).
DEPS_V_ROOTS := $(filter-out @%,$(subst |, ,$(CX_DEPS_VPATH)))
# Left as absolute paths, deliberately (K7a): a relative shortening needs to
# know how many ../ separate CURDIR from DEPS_ROOT_PATH, and that count is
# NOT fixed -- one ../ in a standalone build (DEPS_ROOT_PATH defaults to
# ../deps, one level up plus the literal "deps"), two in the front door's
# assembled build (DEPS_ROOT_PATH is passed as the front door's OWN deps/,
# already two levels up from deps/cx-core-code/vcx with no "deps" literal
# to descend into again). `v` and every $(wildcard) consumer here take an
# absolute directory exactly as well as a relative one; check-build-input-
# roster normalizes both DEPS_V_DIRS and the roster it is compared against
# to the same short label independently, below.
# Directories only, and never a build's own output (#1616). GNU make 3.81 (the
# macOS /usr/bin/make) answers `$(wildcard <r>/*/)` with the FILES of <r> as
# well as its directories, and in the front door this repository's own vcx is a
# pinned V root, so its `target/` (where the build writes cx, libcx and their
# .buildid files) was a watched input: every build moved CX_SRC_HASH. MEASURED
# on cx-private 069b93f57: two unchanged `make build-vcx` runs in a row both
# relinked (CX_SRC_HASH cd2de74f -> d208f4ca -> df72d4ec).
# Never a root's tests/ either (https://github.com/cx-home/cx-core-code/issues/446): no shipped
# artifact compiles from one (check-build-input-roster derives that from V), and a merge gate writes
# there. `v run tests/runners/<x>/<x>.v` (address-baseline-gate, the conformance runners) puts its
# binary beside the source and removes it at exit, so a make that hashed meanwhile relinked libcx and
# the next one relinked it back (merges 521 and 522: CX_SRC_HASH 4b3e4772 -> 35e599c4 -> 4b3e4772).
# This repository's own standalone roster (the relative names below) never listed tests/.
DEPS_V_DIRS  := $(filter-out %/target %/tests,$(patsubst %/,%,$(foreach r,$(DEPS_V_ROOTS),$(filter %/,$(wildcard $(r)/*/)))))

# XAP_DIR — the build ENTRY directory (a positional arg to `v`, not an
# import): xap composes the platform (RS-24, D31a) so it is what libcx and
# the CLI build FROM. K3 (cx-platform-xap's leave): vcx/xap/ is no longer
# local, so this falls back to the pinned checkout `-path` already resolves
# imports through; a repo that has not done its own leave keeps the local
# directory (RS-8: the mover fixes only the wall its own leave opens).
XAP_DIR := $(if $(wildcard xap),xap,$(firstword $(filter %/xap,$(DEPS_V_DIRS))))

# LIB_ENTRY — the directory libcx builds FROM (lib, lib-dev, check-prod and
# check-build-input-roster's libcx row): xap by default. A front door whose
# own module registers the package repositories' bundled sources passes the
# entry that imports xap AND that module as CX_LIB_ENTRY (cx-core-code#72
# step 3, RULED: STREAM-1): xap, a repository of its own, cannot import a
# front-door module, and `code` no longer embeds those sources itself.
LIB_ENTRY := $(or $(CX_LIB_ENTRY),$(XAP_DIR))

.PHONY: re2-static
re2-static: $(RE2_STATIC)

$(RE2_STATIC):
	# -fPIC: the archive links into libcx.so — Linux refuses non-PIC
	# objects in a shared library ("dangerous relocation"); macOS is
	# PIC-by-default so the flag is explicit-but-harmless there.
	# -std=c++17: re2's own Makefile passes no -std (CXXFLAGS?=-O3 -g) and
	# trusts the compiler's default. devbox's nix clang defaults to a
	# standard new enough to accept this vendor snapshot's [[clang::fallthrough]]
	# (util/util.h) and uniform-init (bitmap256.h/.cc); the public GitHub
	# macOS runner's bare Apple clang does not (SITE-1, run 36362512638:
	# "re2/bitmap256.cc:30:7: error: expected expression" building
	# obj/re2/bitmap256.o). C++17 is what the rest of cx's native code
	# building against this archive already uses (the re2 shim two rules
	# below, CX_re2_shim.o); CXX=c++ resolves the compiler the same way
	# that shim invocation does, instead of re2's own Makefile default
	# (CXX?=g++, which is not guaranteed to be the same compiler as `c++`
	# on every runner).
	$(MAKE) -C $(RE2_VENDOR) CXX=c++ CXXFLAGS="-O3 -g -fPIC -std=c++17" obj/libre2.a

re2-shim: $(RE2_SHIM_LIB)

# Makefile is a prerequisite so an archive written by an OLDER rule (the
# 2-byte-padded one every checkout carries from before #1370) is rebuilt by
# the next build instead of persisting, stale but tolerated, until Apple's ld
# meets it.
$(RE2_SHIM_LIB): $(RE2_SHIM_SRC) $(CXD_V)/deps/re2_shim/re2_shim.h $(RE2_STATIC) Makefile | $(TARGET)
	c++ -std=c++17 -O2 -fPIC $(RE2_INC) -I$(CXD_V)/deps/re2_shim -c $(RE2_SHIM_SRC) -o $(TARGET)/cx_re2_shim.o
	rm -f $(RE2_SHIM_LIB)
	$(AR_STATIC) $(RE2_SHIM_LIB) $(TARGET)/cx_re2_shim.o
	$(CHECK_AR_ALIGN) $(RE2_SHIM_LIB)

$(TARGET):
	mkdir -p $(TARGET)

# Shared library — production build: -O2 (FLAGS-1), stripped.
#
# Passes `-prod` when using the patched V at third_party/v/ — that build
# carries the vlang/v#27178 / #27179 fixes plus the macOS-hardened-runtime
# libgc source-compile bypass (skips the precompiled gc.o that requires
# rwx pages). Falls back to the workaround (PROD_CFLAGS only, no -prod)
# when using a system V without the patches. Detected by checking for
# our patched-V marker file.
PROD_FLAGS := $(if $(wildcard $(CX_V_PIN)),-prod,)
# P4 guard (evict_cx_from_v): third_party/v/v is the patched V that BOTH supplies
# the -gc e/vgc runtime AND is what flips -prod on above. If it is absent the
# build falls back to PATH `v` with PROD_FLAGS empty — NO -prod — so binaries run
# ~5x slower and may link an unpatched GC. That degradation is easily mistaken
# for a real perf regression (see the worktree-prod-bench trap).
#
# #1063 — that fallback now REFUSES. It used to warn and exit 0, and
# warned-but-green means every consumer treats the build as good: `make` said
# success, the artifact existed, and the flag-dropping substitution was visible
# only to whoever read the scrollback. It hid the #994 -prod break for a day, and
# it sent another agent chasing ghosts during #1059. The pinned-fork discipline
# is load-bearing for red/green work — a build that quietly compiled with a
# DIFFERENT compiler than the one under test cannot red-prove or green-prove
# anything — so a fail-open here is the wrong direction by construction.
#
# CX_ALLOW_PATH_V=1 keeps the deliberate case available and degrades it to
# exactly the old warn path: the mode is documented and occasionally wanted, it
# just may not be reached BY DEFAULT or by accident.
#
# The refusal is a parse-time $(error), which is why it exempts goals that cannot
# produce a binary: `clean` (the top-level `clean` recurses in here, and a
# V-less tree must still be cleanable) and `print-%` (the release scripts ask the
# Makefile which state it chose; provenance questions are answerable without a
# compiler). Every other goal either compiles or runs the compiled cx, so every
# other goal needs the pin.
CX_V_FREE_GOALS := clean print-%
CX_V_NEEDED := $(strip $(filter-out $(CX_V_FREE_GOALS),$(if $(MAKECMDGOALS),$(MAKECMDGOALS),all)))
ifeq ($(wildcard $(CX_V_PIN)),)
  ifeq ($(CX_ALLOW_PATH_V),1)
$(warning *** [cx build] patched V NOT FOUND at third_party/v/v — CX_ALLOW_PATH_V=1 given, so falling back to PATH `v` with -prod DROPPED (≈5x slower, GC may be unpatched). This is NOT a code regression, and it is NOT the pinned compiler: do not red/green-prove anything against this build. ***)
  else ifneq ($(CX_V_NEEDED),)
$(error *** [cx build] patched V NOT FOUND at third_party/v/v — REFUSING to build with PATH `v`, which would silently drop -prod (≈5x slower) and may link an unpatched GC. Populate the pin: `git submodule update --init --recursive third_party/v && $(MAKE) -C ../third_party/v`. In a git worktree, symlink the main checkout's third_party/v (or clone --shared from .git/modules/third_party/v and check out the pinned sha). To build against PATH `v` DELIBERATELY: `make CX_ALLOW_PATH_V=1 $(CX_V_NEEDED)`. Refused goal(s): $(CX_V_NEEDED). ***)
  else
# print-%/clean proceed on a pin-less tree, but not SILENTLY: a release
# script asking `print-V`/`print-PROD_FLAGS` here gets the degraded answers
# (bare `v`, empty -prod), and an unremarked degraded answer to a provenance
# question is the #1063 shape one hop removed.
$(warning *** [cx build] patched V NOT FOUND at third_party/v/v — proceeding for $(if $(MAKECMDGOALS),$(MAKECMDGOALS),all) only; V/PROD_FLAGS answers describe the DEGRADED PATH-v fallback, not the pinned compiler ***)
  endif
endif
# Quiet the V compiler's informational notices (-n) and warnings (-w) from the
# build output — they're benign (unused stub params, signed-shift notices) and
# drown the real signal. Override with `make VQUIET= …` to see them.
VQUIET ?= -n -w
# Default DB engines (#520): every shipped-shape build carries sqlite + redis.
# sqlite adds only V's binding code — the library stays a dynamic link to the
# system libsqlite3 (macOS: SDK header + /usr/lib dylib; Linux: libsqlite3-dev
# at build time, libsqlite3 at run time); redis is a pure-V RESP client linking
# nothing. Measured cost on the stripped CLI: +155 KB (+2.1%). pg/mysql stay
# opt-in via CX_DFLAGS ('-d cx_db_pg' → libpq, '-d cx_db_mysql' →
# libmysqlclient) because they add runtime library deps the installer base
# can't assume. Override CX_ENGINES='' for an engine-free build (size audits,
# constrained targets); the wasm path (scripts/wasm/) never passes this
# variable, so wasm stays engine-free. `cx -v` reports the compiled-in set.
CX_ENGINES ?= -d cx_db_sqlite -d cx_db_redis
# The sqlite engine links an UPSTREAM SQLite statically when one is found
# (cx-platform-db#8: the engine owns its link; -d cx_sqlite_static/-include).
# macOS's /usr/lib/libsqlite3 (3.51, purgeable page cache, locking-style VFS)
# cost sql-roundtrips 15 % time and 2x peak RSS against an upstream 3.53
# archive (core's br146/br147 rows, 2026-10-14). First found wins:
# CX_SQLITE_A (override; CX_SQLITE_A=none keeps the system link), the devbox
# profile's archive, Homebrew's sqlite keg, the distro's static archive.
# Nothing found = the link db.sqlite made (pkg-config / -lsqlite3), unchanged.
CX_SQLITE_A ?=
ifeq ($(CX_SQLITE_A),)
CX_SQLITE_A := $(firstword $(wildcard \
  $(DEPS_THIRD_PARTY_PATH)/.devbox/nix/profile/default/lib/libsqlite3.a \
  /opt/homebrew/opt/sqlite/lib/libsqlite3.a \
  /usr/local/opt/sqlite/lib/libsqlite3.a \
  /usr/lib/$(shell uname -m)-linux-gnu/libsqlite3.a))
endif
ifneq ($(filter-out none,$(CX_SQLITE_A)),)
# The header's REAL directory (https://github.com/cx-home/cx-private/issues/2165): the same archive reached
# through another tree's .devbox profile (a step that runs devbox in a merge worktree mid-gate) kept the
# profile path in CX_ENGINES, so every build id moved and libcx, cx and both dev builds relinked (TRAIN 472
# chunk 8, 1174 s). realpath names one store directory whichever profile found it.
CX_SQLITE_INC := $(firstword $(patsubst %/sqlite3.h,%,$(realpath $(wildcard \
  $(abspath $(dir $(CX_SQLITE_A))/../include)/sqlite3.h \
  $(abspath $(dir $(realpath $(CX_SQLITE_A)))/../include)/sqlite3.h))) /usr/include)
CX_ENGINES += -d cx_sqlite_static=$(realpath $(CX_SQLITE_A)) -d cx_sqlite_include=$(CX_SQLITE_INC)
endif

# ── §4 profile gates (I4, #651/#516) ─────────────────────────────────────────
# CX_PROFILE_PLATFORM compiles the Ring-2 platform verb surface + the
# platform module import into cmd/ (`*_d_cx_platform.v`): the DEFAULT cx is
# the platform profile — today's shipped shape, unchanged. A cmd/ build
# WITHOUT it is the cli profile (no Ring-2 code in the artifact).
# CX_PACKS_OFF is the embed profile's exclusion set: the nine Ring-1
# local-effect packs (spec §4's seven + the http-client pack + sched by
# dependency closure), each behind a `_notd_cx_no_pack_*` file gate in
# vcx/code. Default builds pass NO exclusion flags, so every existing step
# keeps the full Ring-1 composition; only the embed targets pass this set.
CX_PROFILE_PLATFORM := -d cx_platform
CX_PACKS_OFF := -d cx_no_pack_io -d cx_no_pack_env -d cx_no_pack_process \
	-d cx_no_pack_time -d cx_no_pack_random -d cx_no_pack_log \
	-d cx_no_pack_term -d cx_no_pack_http_client -d cx_no_pack_sched -d cx_no_pack_ffi
# Build target = vcx/xap/ (I3 module split, #651/#516; RS-24 made it xap, the
# product that composes the platform and pins every other one). xap imports the
# platform products and code, which imports cx — so every
# cx_* export from vcx/cx/cabi.v ships in the same libcx, plus the
# v0.8.0 cx_code_eval* family exported from vcx/code/cabi.v and the
# iowatch C-callback exports riding in the platform modules (N4) — libcx keeps
# the FULL 0-2 surface during I3 (the ABI gate pins all 713 symbols).
# Building from vcx/cx/ in isolation would leave the
# code-eval family out of the shared library.
# BUILD_INPUT_DIRS — everything whose bytes reach the shipped artifacts:
# V sources (all module dirs incl. transport/deps), the $embed_file()
# estates (../stdlib, ../docs/llm, the pinned sources), VERSION (feeds CX_VERSION), this
# Makefile, and the V compiler binary itself. Used by the up-to-date
# guards below; a path missed here is a STALE-BINARY hazard, so prefer
# over-inclusion.
# `cli` and `arrow` joined the list with #984: cmd/ and cmd_data/ both import
# `cli` (it is where the #979 version headline lives), and arrow/ is the
# libcx_arrow input — so both were build inputs the guard did not watch. An edit
# to vcx/cli/version_stamp.v changed no watched path and changed no define, so
# the guard skipped the relink and handed back a binary built from the old
# headline code: the stale-binary hazard this list exists to prevent.
# `cxstore` joined with the v0.17.0 audit (version-literal-ok): 39 first-party
# .v files imported by platform/ (store_erase, stdlib_store, store_cxpack,
# store_objgraph, the sqlite backend) that neither guard clause could see — an
# edit there shipped a STALE libcx under a green guard (cx recovered only when
# CX_COMMIT happened to flip clean→dirty). Third roster shortfall (cli/arrow
# were #984); #1071 asked for the class to be closed by derivation or by a gate.
# BUILD_INPUT_DIRS is now the UNION — the fail-closed refusal check below
# hashes it, and check-build-input-roster proves both the per-artifact rosters
# under it (#1065) and the union itself, against every artifact whose relink
# guard watches it (#1071). It is no longer what the cx/libcx guards watch.
# DEPS_EMBED_SRC — the bundled CX sources this build embeds from a PINNED
# REPOSITORY (RULED: RS-7, RS-12, #1591 item 11). Since the first extraction
# `vcx/code/stdlib_bundle.v` carries
# `$embed_file('../../deps/<repo>/stdlib/<name>.cx')` — and, since the x/
# graduation left for cx-platform-agent and cx-platform-ux (#1591 item 12),
# `'../../deps/<repo>/x/<name>.cx'` — which is an input to
# every artifact `code` reaches and is invisible to `-print-v-files` for the
# same reason ../stdlib is.
#
# IT IS A ROSTER SHORTFALL OF EXACTLY THE #984 / #1071 CLASS, found by the
# extraction's own union: with the pinned source patched in the checkout, the
# cx guard answered `up to date (identity + inputs unchanged; relink skipped)`
# and handed back a binary built from the OLD module bytes. A pin bump would
# have shipped a stale cx under a green guard. The named files rather than
# `../deps`: the checkout carries a `.git`, and hashing an object store on
# every guard evaluation is both slow and not a statement about the build.
#
# #1616 — the same class a THIRD time, so the list is now DERIVED. The front
# door's `vcx/cmd/xap_scaffold_templates.v` embeds cx-platform-flow's
# `data/patterns/*.cxd` and `data/skeletons/*.cxd`, its `vcx/cmd/deps.v` embeds
# the front door's own `scripts/deps_sync.cx` and `scripts/deps_pins.cx`, and
# `cmd/primer.v` embeds the front door's `docs/llm/primer.md` — none of them
# under a stdlib/ or x/ glob, and `../docs/llm` names `deps/cx-core-code/docs`,
# which a pin does not carry. MEASURED on cx-private 069b93f57: a byte planted
# in a pinned flow pattern left `make build-vcx` answering `up to date`.
# EMBED_SRC is therefore every file a V source of this build names in a
# `$embed_file('…')`, resolved against that source's directory the way V
# resolves it (a front-door file is symlinked into cmd/, so its own
# `../../../../` climbs from here). A comment that spells a placeholder path
# resolves to no file and drops out; over-inclusion costs a hash, a miss costs
# a stale binary. `check-build-input-roster` proves the result per artifact,
# from the files `v -print-v-files` says each one compiles.
#
# The scan names its files by GLOB, expanded by the shell, never as a word list
# in the command (https://github.com/cx-home/cx-private/issues/2144 item 6): a
# front door's list (2,811 files, 206 KB on box-2; ~144 KB under the linux
# container's /build) went into ONE `bash -c` argument, past Linux's 128 KiB
# single-argument limit — every vcx sub-make in the container printed
# `/bin/bash: Argument list too long`, EMBED_SRC read empty there, and the
# $embed_file'd sources fell out of the linux build's input hash. A glob that
# matches nothing stays literal and grep -s drops it, as $(wildcard) did.
EMBED_SCAN_GLOBS := $(addsuffix /*.v,cmd code corpus cxstore mail cxdb store identity fabric xap testenv cli arrow $(DEPS_V_DIRS))
EMBED_SCAN_V := $(wildcard $(EMBED_SCAN_GLOBS))
EMBED_SRC := $(sort $(abspath $(shell grep -sHEo "[$$]embed_file.['\"][^'\"]+" $(EMBED_SCAN_GLOBS) /dev/null 2>/dev/null | sed -E "s/:.embed_file../ /" | while read -r f p; do [ -f "$${f%/*}/$$p" ] && printf '%s\n' "$${f%/*}/$$p"; done)))
DEPS_EMBED_SRC := $(sort $(wildcard $(DEPS_ROOT_PATH)/*/stdlib/*.cx) $(wildcard $(DEPS_ROOT_PATH)/*/x/*.cx) $(EMBED_SRC))
#
# DEPS_V_DIRS (defined beside CX_DEPS_VPATH) is the same statement for a V
# repository's modules, which are compiled from the pin rather than embedded:
# every module directory of every pinned V root joins all three rosters, so the
# build identity hashes the pinned bytes and a pin bump relinks (RULED: RS-7).

# ../third_party/libwebp: the vendored WebP codec cx-stdlib/image compiles in
# through #flag objects (cx-home/cx-core-code#112, WEBP-1 = (a)); its .c/.h are
# inputs of every artifact that compiles module code.
BUILD_INPUT_DIRS := cmd code corpus cxstore mail cxdb store identity fabric xap testenv v.mod Makefile ../stdlib ../docs/llm ../VERSION ../third_party/libwebp $(DEPS_EMBED_SRC) $(DEPS_V_DIRS) $(V)

# Up-to-date guard (#902's race, root-fixed): every target here is .PHONY,
# so each recursive `$(MAKE) build-vcx` RELINKED the shipped cx/libcx
# unconditionally (the cx_build_date define changes per invocation) — while
# a parallel `make -j12 test` step was exec'ing/dlopening it. Measured
# fallout on the v0.16.0 cut: 'Exec format error' in the extraction gate
# (twice), and cli_run_surface reading rc-0/empty-output from a mid-relink
# binary (once) — all green on quiet re-runs. The guard skips the relink
# iff the artifact exists, the define IDENTITY (everything except the
# build date) is unchanged, and no input is newer than the artifact.
# A real source/define/compiler change still rebuilds — checked by find
# -newer over BUILD_INPUT_DIRS, the same mechanism real file targets use.
#
# The identity clause carries CX_SRC_HASH (#1064) — the CONTENT of that same
# input set. Read the two together: the mtime clause is the cheap check that
# fires first, and the content field is what makes the SKIP arm's claim true
# rather than merely plausible. Alone, `find -newer` cannot see an edit that
# landed DURING the build it is checking, because that edit is older than the
# artifact the build wrote; the argument and the measured escape are at the
# CX_SRC_HASH variable. Do not remove either clause.
#
# The mtime clause reads FILES, never directories (`! -type d`, cx-private#1903).
# A directory's mtime moves when any entry is created or removed in it, and
# something in a parallel test run creates and removes transient entries in
# code/: measured on cx-private 26c9746ac's landing gate (2026-10-09 19:55-20:08Z),
# code/'s mtime moved 43 times with no file in it changed. Each move made the
# next build-vcx relink cx and libcx for ~225 s, logged as `input newer than
# artifact: code`. A deleted or added source changes CX_SRC_HASH, the content
# of the whole input set, so the identity clause still relinks on it. A file
# edit is still newer than the artifact.
#
# BOTH arms announce themselves (#995). The guard used to echo only on the SKIP
# path; the BUILD path identified itself with nothing, because the recipes are
# written `@$(call UPTODATE_GUARD,…)` (no command echo) and V runs under
# $(VQUIET) (`-n -w`, silent on success). A build log therefore showed an
# IDENTICAL empty region whether the shipped artifact was served from cache or
# relinked — measured on #984, where `make -C vcx lib` burned 109 s CPU on a
# full -prod relink and printed not one line between make's Entering/Leaving.
# That is not cosmetic: #902's guard exists to make "which build is under test"
# a decision rather than a race, and a gate log that cannot answer "did this
# relink?" cannot be used to check that the guard behaved — nor to read relink
# frequency, now a measured cost input (see the LIB_VERSION_DEFINES block).
#
# The relink arm names WHICH clause failed, and for an identity mismatch it
# names the differing FIELDS by name — argument (4) is the `|`-separated field
# roster parallel to the build id in (2), so the log says `CX_RELEASE dev ->
# true` rather than leaving the reader to diff two opaque strings. If the two
# lists ever fall out of step the awk falls back to printing the raw id delta,
# so drift degrades the message and never the verdict. One line per artifact,
# so gate logs stay readable.
#
# PROVENANCE (#1056). Alongside the identity stamp the build arm writes
# `<artifact>.writer` — the make TARGET that built it, a UTC timestamp and the
# make pid — and the SKIP arm quotes it. The stamp alone cannot answer "who
# wrote this?", and that question went unanswered once at real cost: a
# 556 ms / 15.7 MB `vcx/target/cx` carrying ~1600 symbols a `make cli` build
# does not (zstd, +3.4 MB __text) had a .buildid CHARACTER-IDENTICAL to the
# honest build's. It red the v0.17.0 tag twice and cost cli_umbrella
# 5.6 s -> 141.6 s, and its provenance was never identified despite clearing
# the source stamp, the V binary, vlib/builtin, -usecache, -no-skip-unused,
# location and codesign. A recipe-name field is what turns that into a
# one-line answer. It is a SIDECAR rather than a second field in .buildid so
# the identity comparison above is untouched — a writer change must never look
# like an identity change.
#
# The `(or deletes) the stamp` half of #1056 needs nothing further: exactly one
# recipe writes $(CLI) now (verified over every `-o $(CLI)` in this file), and
# it goes through this guard, because #1312 moved `cli-dev` to $(CLI_DEV).
#
# Argument (6) is the NAME the two announcement lines use, and it defaults to
# the artifact's basename — which is all this guard ever had, and all the two
# shipped artifacts need. It exists because #1449 put the guard on the §4
# profile matrix, where three artifacts are named `cx` and two `libcx.dylib`:
# a log line reading `cx: relinking (…)` cannot say WHICH of four binaries
# relinked, and a relink frequency nobody can attribute is the measurement
# #995 added these lines to make possible. Profile recipes pass their path.
#
# RELINK LOCK (https://github.com/cx-home/cx-private/issues/2176): several steps
# of one merge chunk reach the same artifact through their prerequisites
# (abi-gc-gate and test-extraction-gate both build lib-core-dev). When its
# identity changed (every new train worktree: the V path is in it), two
# sub-makes linked it at once and repaired it in place, and install_name_tool
# read a half-written dylib: 'portable-links: FAILED to set the install name of
# target/libcx-core.dylib' (merges 466, 467, 471). The guard now holds
# `<artifact>.relink-lock` (a directory, mkdir is atomic; its pid file names the
# holder) from its check through the link, so a second make waits, then reads
# the guard again and answers `up to date`. A lock whose holder is gone is
# taken over; the lock goes on every exit of the recipe shell.
#
# The artifact's DIRECTORY is made first (https://github.com/cx-home/cx-core-code/issues/416): a mkdir of the
# lock fails on every try when its parent does not exist, the loop read that as `lock held` and took the lock
# over every 5 s forever. `make cli-order` hit it each run (`cli-kit CLI_KIT=<its scratch dir>/kit-cov`, a
# directory nothing makes before the guard), as did a fresh train worktree's target/native-kit.
define UPTODATE_GUARD
	mkdir -p '$(dir $(1))' || exit 1; \
	rl_lk='$(1).relink-lock'; rl_n=0; \
	while ! mkdir "$$rl_lk" 2>/dev/null; do \
		rl_p="$$(cat "$$rl_lk/pid" 2>/dev/null)"; \
		if { [ -n "$$rl_p" ] && ! kill -0 "$$rl_p" 2>/dev/null; } || { [ -z "$$rl_p" ] && [ $$rl_n -ge 5 ]; }; then \
			echo "$(if $(6),$(6),$(notdir $(1))): takes over a stale relink lock (pid $${rl_p:-none})"; rm -rf "$$rl_lk"; rl_n=0; continue; fi; \
		[ $$rl_n = 0 ] && echo "$(if $(6),$(6),$(notdir $(1))): waits for the relink held by pid $${rl_p:-?}"; \
		rl_n=$$((rl_n + 1)); sleep 1; \
	done; \
	echo $$$$ > "$$rl_lk/pid"; trap 'rm -rf "$$rl_lk"' EXIT; trap 'rm -rf "$$rl_lk"; exit 130' INT TERM HUP; \
	rl_was=''; rl_id='$(2)'; rl_dirs='$(5)'; \
	if [ ! -e "$(1)" ]; then \
		rl_why="artifact absent"; \
	elif [ ! -f "$(1).buildid" ]; then \
		rl_why="no buildid stamp beside the artifact"; \
	elif rl_was="$$(cat '$(1).buildid')"; [ "$$rl_was" != "$$rl_id" ]; then \
		rl_why="build identity changed: $$(awk -v w="$$rl_was" -v n="$$rl_id" -v m='$(4)' 'BEGIN{ \
			cw=split(w,W,"|"); cn=split(n,N,"|"); cm=split(m,M,"|"); \
			if (cw!=cn || cn!=cm) { printf "was [%s] now [%s]", w, n; exit } \
			o=""; \
			for (i=1;i<=cn;i++) if (W[i]!=N[i]) \
				o=o (o==""?"":"; ") M[i] " " (W[i]==""?"(empty)":W[i]) " -> " (N[i]==""?"(empty)":N[i]); \
			printf "%s", (o==""?"(fields equal; id string differs)":o); }')"; \
	elif rl_new="$$(find $$rl_dirs ! -type d -newer '$(1)' -print -quit 2>/dev/null)"; [ -n "$$rl_new" ]; then \
		rl_why="input newer than artifact: $$rl_new"; \
	else \
		rl_why=''; \
	fi; \
	if [ -z "$$rl_why" ]; then \
		echo "$(if $(6),$(6),$(notdir $(1))): up to date (identity + inputs unchanged; relink skipped$$(if [ -f '$(1).writer' ]; then printf '; built by %s' "$$(cat '$(1).writer')"; fi))"; \
	else \
		echo "$(if $(6),$(6),$(notdir $(1))): relinking ($$rl_why)"; \
		$(3) && { printf '%s' "$$rl_id" > '$(1).buildid'; \
			printf '%s at %s (make pid %s)' "$@" "$$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$$$$" > '$(1).writer'; }; \
	fi
endef

# ── Build-stamped version info ───────────────────────────────────────────────
# Injected as V compile-time string defines, shown by `cx --version` and — since
# #984 — reported by the C-ABI `cx_version()`. CX_VERSION is the single declared
# source of truth: the repo-root VERSION file (the release tag is derived FROM
# and checked AGAINST it; see scripts/bump_version.sh + the
# check-version-consistency gate). CX_COMMIT is the build commit (distinguishes
# dev builds); CX_RELEASE says whether this build IS the release VERSION names
# (#979, below); CX_VFORK is the third_party/v gitlink; CX_GC_NAME is the active
# collector. Each value is a single shell token.
#
# This block sits ABOVE the lib/cli targets because LIB_BUILD_ID and
# CLI_BUILD_ID are immediate (`:=`) and must see the values.
CX_VERSION    := $(shell cat $(DEPS_THIRD_PARTY_PATH)/VERSION 2>/dev/null || echo 0.0.0-dev)
# -dirty suffix (#666): a stamp naming a commit that does not reproduce the
# artifact is unfalsifiable — rev-parse is silent about uncommitted changes,
# so a binary built from an edited tree claimed the clean commit. Any tracked
# modification (the submodule gitlink counts in the parent's porcelain) marks
# the stamp. Downstream pins (BOM record == checkout) depend on this.
#
# CX_STAMP_ROOT (D91a, #1591 item K14): the repository whose tree `commit`
# names. Default unchanged — $(CURDIR)/.., this checkout's own root, exactly
# what CX_COMMIT always read — so a standalone or core-only build is stamped
# exactly as before. A front door driving this Makefile
# (`$(MAKE) -C deps/cx-core-code/vcx CX_STAMP_ROOT=$(CURDIR) …`) passes ITS
# OWN root instead, so `commit` names the front door's HEAD (the tag lives
# there, not here — CO-4/#979's "tag == VERSION == artifact commit" only
# holds when `commit` is read from the tree the tag is actually on).
# The commit stamps take a FIXED abbreviation (--short=10; https://github.com/cx-home/cx-private/issues/2165):
# git's automatic length follows the object count, so a repack or a fetch moved core's stamp from
# 04776a73b to 04776a73 between two chunks of TRAIN 472's gate and cx + cx-dev relinked (chunk 9, 726 s)
# with no input changed. CX_EMBED_REPOS below takes the same length.
CX_STAMP_ROOT ?= $(CURDIR)/..
CX_DIRTY      := $(shell test -n "$$(git -C $(CX_STAMP_ROOT) status --porcelain --untracked-files=no 2>/dev/null)" && echo -dirty)
CX_COMMIT     := $(addsuffix $(CX_DIRTY),$(shell git -C $(CX_STAMP_ROOT) rev-parse --short=10 HEAD 2>/dev/null || echo unknown))
# CX_CORE_COMMIT (D91a): this repository's OWN HEAD, unconditionally — never
# CX_STAMP_ROOT. A front-door build's `commit` line names the front door and
# its new `core` line (vcx/cmd/main.v) names this pin, beside the existing
# `V fork` line; a core-only build has CX_STAMP_ROOT == $(CURDIR)/.. by
# default, so CX_COMMIT and CX_CORE_COMMIT agree there and the `core` line
# is redundant with `commit` rather than wrong.
CX_CORE_DIRTY := $(shell test -n "$$(git -C $(CURDIR)/.. status --porcelain --untracked-files=no 2>/dev/null)" && echo -dirty)
CX_CORE_COMMIT := $(addsuffix $(CX_CORE_DIRTY),$(shell git -C $(CURDIR)/.. rev-parse --short=10 HEAD 2>/dev/null || echo unknown))
CX_VFORK_DIRTY := $(shell test -n "$$(git -C $(DEPS_THIRD_PARTY_PATH)/third_party/v status --porcelain --untracked-files=no 2>/dev/null)" && echo -dirty)
CX_VFORK      := $(addsuffix $(CX_VFORK_DIRTY),$(shell git -C $(DEPS_THIRD_PARTY_PATH)/third_party/v rev-parse --short=10 HEAD 2>/dev/null || echo unknown))
# CX_VSTAMP_SRC / CX_VSTAMP_BIN (cx-core-code#409): the compiler BINARY that
# builds this cx, beside CX_VFORK, which only names the V tree's commit — one
# commit can be compiled by a stale binary (cx-home/v#120). cx-private#2175's
# guard writes third_party/v/vstamp beside the pinned compiler: `src <sha256 of
# the cmd/v + vlib/v source manifest>`, `bin <sha256 of the binary>`, `rev
# <sha>`. Each value here is the first 12 hex characters of its line, or `none`.
# A stamp names a compiler only when its `bin` IS the sha256 of $(V), the
# compiler in use: a missing stamp, one whose lines are not 64 hex, and one left
# beside another binary (rebuilt by hand, or another V given) all read `none`.
# CX_VSTAMP_FILE is `?=` so a test can point it at a fixture.
CX_VSTAMP_FILE ?= $(DEPS_THIRD_PARTY_PATH)/third_party/v/vstamp
CX_VSTAMP     := $(shell f='$(CX_VSTAMP_FILE)'; \
	s=$$(sed -n 's/^src \([0-9a-f]\{64\}\)$$/\1/p' "$$f" 2>/dev/null | head -1); \
	b=$$(sed -n 's/^bin \([0-9a-f]\{64\}\)$$/\1/p' "$$f" 2>/dev/null | head -1); \
	a=; \
	if [ -n "$$s" ] && [ -n "$$b" ]; then \
	  v='$(V)'; [ -f "$$v" ] || v=$$(command -v "$$v" 2>/dev/null); \
	  a=$$( (shasum -a 256 "$$v" 2>/dev/null || sha256sum "$$v" 2>/dev/null) | cut -d' ' -f1); \
	fi; \
	if [ -n "$$a" ] && [ "$$a" = "$$b" ]; then echo "$$(echo $$s | cut -c1-12) $$(echo $$b | cut -c1-12)"; else echo "none none"; fi)
CX_VSTAMP_SRC := $(word 1,$(CX_VSTAMP))
CX_VSTAMP_BIN := $(word 2,$(CX_VSTAMP))
# Release provenance (#979, RULED: CO-4): release-ness DERIVES from git state
# at build time. There is no second hand-maintained "is this a release" value —
# VERSION + git only (the derive-don't-multiply rule). The headline claims
# `cx v<VERSION>` ONLY when HEAD sits exactly at the ANNOTATED tag matching the
# repo-root VERSION *and* the tree is clean; every other build stamps
# `cx v<VERSION>-dev+<commit>`. That is not a cosmetic suffix: unreleased source
# IS a semver PRE-RELEASE of VERSION, so it orders BEFORE the release it will
# become, and a work-in-progress binary stops claiming a release that was never
# cut (the whole point — the VERSION file flips to the next version at the
# START of a line's development, so every build in between wore the release's
# name).
#
# `git describe --exact-match` consults ANNOTATED tags only — exactly the shape
# scripts/tag_release.sh creates — and --match pins the probe to THIS VERSION's
# tag, so no other tag reachable in history can vouch for this build. The
# clean-tree half reuses CX_DIRTY (#666), which already counts the third_party/v
# gitlink.
#
# Off a git checkout (a source tarball; release_linux.sh's lean container copy,
# which carries no .git) the probe is silent and the state is `dev` — the same
# fail-honest direction as CX_COMMIT's `unknown`. The linux step overrides
# CX_RELEASE on the make command line the way it already overrides CX_COMMIT.
#
# The probe reads CX_STAMP_ROOT — the tree CX_COMMIT and CX_DIRTY read, and the
# tree the release tag is made on (#356). A front door's tag makes its build
# the release; a tag on this checkout does not. Standalone, CX_STAMP_ROOT is
# $(CURDIR)/.., so a core-only build reads its own tag exactly as before.
CX_HEAD_TAG   := $(shell git -C $(CX_STAMP_ROOT) describe --exact-match --match 'v$(CX_VERSION)' HEAD 2>/dev/null)
CX_RELEASE    := $(if $(CX_DIRTY),dev,$(if $(CX_HEAD_TAG),release,dev))
CX_BUILD_DATE := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)
CX_GC_NAME    := $(lastword $(CX_GC))

# CX_PRIMER_HASH (#1009) — the CONTENT of the `cx primer` embed, as a build
# identity field.
#
# vcx/cmd/primer.v carries `$embed_file('../../docs/llm/primer.md')`, so the
# primer text is baked into the cli at COMPILE time. The guard's third clause
# watches ../docs/llm through BUILD_INPUT_DIRS — but that clause compares
# MTIMES, and an mtime ordering cannot see an in-flight build:
#
#   t0  `make build-vcx` starts; V reads primer.md (old text) into the embed
#   t1  `make docs` rewrites docs/llm/primer.md          (primer.md mtime = t1)
#   t2  the t0 build finishes and writes target/cx        (artifact mtime = t2)
#
# At t2 the artifact is NEWER than every input, and the define identity did not
# move, so the next guard invocation reports "up to date" and serves a binary
# carrying the PRE-t1 primer. Nothing downstream catches it: `make docs-check`
# proves the FILE against its templates, never the EMBED, and only
# release-verify's `cx primer | diff - docs/llm/primer.md` row compares the two
# — a check that runs at cut time, not on the loop where this bit twice (#698).
#
# A content hash closes it because it is a function of the BYTES rather than of
# a timestamp: the t0 build stamps the hash of the text it actually embedded, so
# the moment primer.md's bytes change the stamped hash stops matching and the
# guard relinks — no matter which order the mtimes landed in. (The reverse
# skew — parse at t0, rewrite before V reads the file — stamps a hash that does
# not match what was embedded either, so it forces one extra relink. Wrong in
# the SAFE direction: this field can cost a relink, never skip a needed one.)
#
# Same class as #995's silent-relink finding and #984's unwatched-input finding:
# a build input the guard could not see. Truncated to 16 hex (64 bits) to keep
# the `|`-joined id readable in the guard's relink line; `absent` when the file
# is missing (a docs-less source tree), which is itself a distinct identity.
CX_PRIMER_MD   := $(DEPS_THIRD_PARTY_PATH)/docs/llm/primer.md
CX_PRIMER_HASH := $(shell { shasum -a 256 '$(CX_PRIMER_MD)' 2>/dev/null || sha256sum '$(CX_PRIMER_MD)' 2>/dev/null || echo absent; } | cut -c1-16)

# CX_SRC_HASH (#1064) — the CONTENT of the WHOLE build input set, as a build
# identity field. This is the clause that makes the guard's green MEAN "this
# artifact was built from exactly these bytes" rather than "this artifact is
# younger than these bytes".
#
# The guard's third clause (`find $(BUILD_INPUT_DIRS) -newer $(1)`) compares
# source mtimes against the mtime of the FINISHED artifact — and an edit that
# lands WHILE the build is running is, by construction, OLDER than the artifact
# that same build goes on to write:
#
#   t0  `make -C vcx cli` starts; V parses cmd/ (pre-edit bytes)
#   t1  a cmd/ source is edited                    (source mtime = t1)
#   t2  the link finishes, writes target/cx        (artifact mtime = t2 > t1)
#
# At t2 no input is newer than the artifact and the define identity has not
# moved, so every later guard invocation reports "up to date" and keeps serving
# a binary that does not contain the t1 edit. MEASURED (#1064 red-proof, this
# Makefile, 2026-08-27): the build logged `cx: relinking (input newer than
# artifact: cmd)` and exited 0, and the binary it produced carried a pre-t0 edit
# to store_serve_d_cx_platform.v while MISSING the t1 edit to
# fabric_serve_d_cx_platform.v — two files of the SAME module, one in, one out —
# after which `make -C vcx cli` answered "up to date (relink skipped)" forever.
# Only `rm -f target/cx` recovered. That is worse than a build failure: a fix
# looks landed and is not, and nothing downstream contradicts it.
#
# No cache is involved — not V's `-usecache` (the build step never passes it),
# not the C objects. The stale layer is this guard. The fix is therefore here.
#
# It is the same mtime-blindness the CX_PRIMER_HASH block above argues for one
# $embed_file input, and the answer is that argument generalised to every input:
# a hash of the BYTES cannot be fooled by an mtime ordering. The hash is taken
# at make PARSE time — before V reads anything — and stamped as part of the
# build id, so both orderings resolve safely:
#
#   quiet build     the stamped hash equals the next invocation's hash
#                   -> "up to date". Correct, and no extra relink.
#   edit at t1      the stamped hash describes pre-edit bytes, the next
#                   invocation hashes post-edit bytes -> RELINK. Escape closed.
#   edit lands
#   after the hash
#   but before V
#   reads the file  the stamped hash does not describe what V read either, so
#                   the next invocation relinks once more. Wrong in the SAFE
#                   direction: this field can COST a relink, never skip one.
#
# Cost: 79 ms, stable across runs, measured over the 452-file / ~17 MB input set
# (V sources + the three $embed_file estates + the V binary) on the reference
# machine — against the 40-100 s relink it guards. It adds no relink FREQUENCY
# over the mtime clause in the quiet case, because a content change moves the
# mtime too and the mtime clause was already relinking; it adds relinks exactly
# where mtime lied. The mtime clause stays: it is cheaper, it fires first, and
# nothing is gained by removing a check that never skips a needed relink.
#
# Fail-CLOSED in both degenerate directions. An unreadable/truncated tree hashes
# a different file set, so the field stops matching a stamp made from the real
# tree and the guard relinks. If the pipeline yields NOTHING at all (no sha tool
# on PATH) the build REFUSES outright ($(error) below) — the earlier
# `unhashable-<build date>` fallback claimed to differ per invocation, but the
# degenerate PATH that kills both sha tools kills `date` too, leaving a
# CONSTANT that matches its previous self: the fail-open shape this closes.
#
# Subsumption note: CX_PRIMER_HASH is now covered by this field (../docs/llm is
# a BUILD_INPUT_DIR). It stays because it names the primer BY NAME on the relink
# line, which is the diagnostic #1009 was filed for; this field can only say
# "some input's bytes moved".
CX_SHA256       := $(shell command -v shasum >/dev/null 2>&1 && echo 'shasum -a 256' || echo sha256sum)
CX_SRC_HASH_RAW := $(shell find $(BUILD_INPUT_DIRS) -type f -exec $(CX_SHA256) {} + 2>/dev/null | LC_ALL=C sort | $(CX_SHA256) 2>/dev/null | cut -c1-16)
# An unhashable tree is a hard refusal, not a synthetic stamp: the audited
# fallback (`unhashable-$(CX_BUILD_DATE)`) claimed to differ per invocation,
# but the same degenerate PATH that kills both sha tools kills `date` too,
# and `unhashable-` is a CONSTANT that matches its previous self — the exact
# fail-open the field exists to close. A tree that cannot be hashed cannot
# be vouched for.
ifeq ($(strip $(CX_SRC_HASH_RAW)),)
# clean / print-% introspection may proceed unhashed; any building goal
# (including the empty default) refuses. NONBUILD_GOALS is empty exactly
# when goals were given and all are clean/print-%.
NONBUILD_GOALS := $(if $(MAKECMDGOALS),$(filter-out clean print-%,$(MAKECMDGOALS)),build)
ifeq ($(NONBUILD_GOALS),)
CX_SRC_HASH := unhashable
else
$(error CX_SRC_HASH: no sha tool produced a hash over BUILD_INPUT_DIRS — refusing to build with an unverifiable input set (install shasum or sha256sum, or fix PATH))
endif
else
CX_SRC_HASH := $(CX_SRC_HASH_RAW)
endif

# ── PER-ARTIFACT INPUT ROSTERS (#1065) ──────────────────────────────────────
#
# The guards used to watch ONE shared list, so a `cmd/`-only edit forced the
# ~96 s -prod libcx relink even though libcx builds from `xap/` and cannot
# see `cmd/` at all. Both guard clauses were affected and BOTH had to move: the
# mtime clause (`find <dirs> -newer`) and the IDENTITY clause, because the
# build id carries a content hash and that hash was taken over the same shared
# list. Narrowing only the first would have changed nothing.
#
# DERIVED, NOT GUESSED — and derived UNDER THE DEFINES EACH ARTIFACT IS BUILT
# WITH, which is the part that makes this safe. `$if cx_platform` changes the
# import graph: `v -print-v-files cmd/` reports `cli code cx`, and
# `v -print-v-files -d cx_platform cmd/` reports `cli code cx cxstore platform
# transport`. A roster derived without the define would have been short by
# three modules — which is exactly how this list acquired its history of
# stale-binary escapes (#984 added cli/arrow, the v0.17.0 audit added cxstore,
# each after shipping a stale artifact under a green guard).
#
# `check-build-input-roster` re-derives both sets on every gate run and fails
# if a roster is short, so the class is closed by a gate rather than by
# vigilance. Same shape as check-inmodule-test-roster (#1209).
#
# Two input kinds are INVISIBLE to `-print-v-files` and are therefore listed by
# hand, with the reason each belongs:
#   ../stdlib         $embed_file() estate of `code` -> both artifacts
#   $(DEPS_EMBED_SRC) the $embed_file()'d bundled sources of a PINNED
#                     repository (RS-12) -> both artifacts. Same estate as
#                     ../stdlib, at a different address
#   ../docs/llm       $embed_file() estate of `cmd`   -> the CLI only
#   deps              the re2 shim, LINKED not imported -> both artifacts
# and `testenv` is in NEITHER: it is imported only by *_test.v files, so it is
# not an input to either shipped artifact.
LIB_INPUT_DIRS := xap mail cxdb store identity fabric code cxstore v.mod Makefile ../stdlib $(DEPS_EMBED_SRC) $(DEPS_V_DIRS) ../VERSION $(V)
CLI_INPUT_DIRS := cmd code corpus cxstore mail cxdb store identity fabric xap v.mod Makefile cli.order cli.strings.c ../stdlib ../docs/llm $(DEPS_EMBED_SRC) $(DEPS_V_DIRS) ../VERSION $(V)

# CX_SRC_HASH_OF — the content hash of ONE artifact's input set, same pipeline
# as the union hash above. Referenced through a LAZY (`=`) variable so it runs
# only for the artifact actually being built, and the guard captures the build
# id into a shell variable exactly once so a lazy id is not re-hashed per use.
CX_SRC_HASH_OF = $(shell find $(1) -type f -exec $(CX_SHA256) {} + 2>/dev/null | LC_ALL=C sort | $(CX_SHA256) 2>/dev/null | cut -c1-16)
LIB_SRC_HASH = $(call CX_SRC_HASH_OF,$(LIB_INPUT_DIRS))
CLI_SRC_HASH = $(call CX_SRC_HASH_OF,$(CLI_INPUT_DIRS))

# check-build-input-roster (#1065) — prove each per-artifact roster above is
# still COMPLETE, by re-deriving it from the compiler under that artifact's own
# defines.
#
# This is the gate that closes the class, and the class is real: the shared
# list acquired `cli` and `arrow` at #984 and `cxstore` at the v0.17.0 audit,
# each AFTER an edit there shipped a stale artifact under a green guard. A
# hand-maintained roster is one import away from being wrong, and the failure
# is silent. `v -print-v-files` is the compiler's own answer to "what does this
# artifact compile?", so the roster is checked against the truth rather than
# against someone's memory.
#
# Under-inclusion FAILS the gate. Over-inclusion does not: the embed estates
# (../stdlib, ../docs/llm) and the linked re2 shim (deps) are real inputs
# that no import graph can see, so extra entries are reported and allowed.
#
# V's OWN vlib is dropped by the V ROOT the compiler actually used, resolved
# from `$(V)` through `pwd -P`, and not only by the literal spelling
# `/third_party/v/vlib/` (RULED: 1421-a). The two agree in the main checkout.
# They do NOT agree in a worktree that bumps the fork pin: there `third_party/v`
# is a SYMLINK to the fork's own worktree, so the compiler prints its vlib as
# `…/v-<issue>/vlib/…`, the literal filter keeps all ~700 of those files, and
# the mapping below collapses every one of them to a single module named `../`
# — which no roster lists, so the guard fails with a name that points at
# nothing. That is a false SHORT report, and a guard whose failure cannot be
# read is one people learn to route around, which is the opposite of what #984
# bought. Nothing is loosened: the only files newly dropped are the ones under
# the compiler's own vlib root, which is exactly what this filter always meant.
#
# #1071 — the SEVEN artifacts, not two. `check-build-input-roster` proved the two
# per-artifact rosters (LIB_INPUT_DIRS, CLI_INPUT_DIRS) and left the five §4
# profile artifacts — libcx-core, the data/cli/embed CLIs and the embed libcx —
# vouched for by nothing: their relink guards watch the UNION, BUILD_INPUT_DIRS,
# and the comment at PROFILE_CLI_BUILD_ID said so in as many words ("no gate
# proves a roster for these five the way check-build-input-roster proves cx and
# libcx"). The union is itself hand-kept and has been SHORT three times — `cli`
# and `arrow` at #984, `cxstore` at the v0.17.0 audit — each time after a stale
# artifact shipped under a green guard, and each shortfall was found by an audit
# rather than by a gate. So every artifact's entry point is derived here, under
# ITS OWN defines, against the roster its guard actually watches: two against the
# per-artifact rosters, five against the union. `cmd/` is derived three times
# because the three CLI profiles compile it under three different define sets,
# and `$if` changes the import graph — deriving once would be deriving the wrong
# graph twice.
.PHONY: check-build-input-roster
check-build-input-roster:
	@fail=0; \
	vroot=$$(cd "$$(dirname $(V))" 2>/dev/null && pwd -P); \
	for spec in "libcx.dylib!$(LIB_ENTRY)!$(CX_ENGINES) $(CX_DFLAGS)!$(LIB_INPUT_DIRS)" \
	            "cx!cmd!$(CX_PROFILE_PLATFORM) $(CX_ENGINES) $(CX_DFLAGS)!$(CLI_INPUT_DIRS)" \
	            "libcx-core (BUILD_INPUT_DIRS)!$(CXD_V)/cx!$(CX_DFLAGS) $(LIB_CORE_DFLAGS)!$(BUILD_INPUT_DIRS)" \
	            "cx data profile (BUILD_INPUT_DIRS)!$(CXD_V)/cmd_data!$(CX_DFLAGS)!$(BUILD_INPUT_DIRS)" \
	            "cx cli profile (BUILD_INPUT_DIRS)!cmd!$(CX_DFLAGS)!$(BUILD_INPUT_DIRS)" \
	            "cx embed profile (BUILD_INPUT_DIRS)!cmd!$(CX_PACKS_OFF) $(CX_DFLAGS)!$(BUILD_INPUT_DIRS)" \
	            "libcx embed (BUILD_INPUT_DIRS)!code!$(CX_PACKS_OFF) $(CX_DFLAGS)!$(BUILD_INPUT_DIRS)"; do \
	  name=$${spec%%!*}; r=$${spec#*!}; entry=$${r%%!*}; r=$${r#*!}; defs=$${r%%!*}; roster_raw=$${r#*!}; \
	  roster=" $$(printf '%s\n' $$roster_raw \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/deps/cx-core-code/||" \
	    | sed "s|^$$(cd .. && pwd)/||" \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/||" \
	    | awk -F/ '{ if ($$1=="deps" && $$3=="vcx" && NF>=4) print "../deps/"$$2"/vcx/"$$4; else if ($$1=="vcx" && NF>=2) print $$2; else print }' \
	    | tr '\n' ' ') "; \
	  raw=$$($(V) -print-v-files $$defs $$entry/ 2>/dev/null | sed 's|:.*$$||'); \
	  derived=$$(printf '%s\n' "$$raw" \
	    | sed 's|:.*$$||' | grep -v '/third_party/v/vlib/' \
	    | awk -v here="$$(pwd)" '{ if ($$0 !~ /^\//) $$0 = here "/" $$0; print }' \
	    | sed 's|/vcx/\.\./|/|' \
	    | { if [ -n "$$vroot" ]; then grep -v "^$$vroot/vlib/"; else cat; fi; } \
	    | sed 's|/vcx/\.\./|/|' \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/deps/cx-core-code/||" \
	    | sed "s|^$$(cd .. && pwd)/||" \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/||" \
	    | awk -F/ '{ if ($$1=="deps" && $$3=="vcx" && NF>4) print "../deps/"$$2"/vcx/"$$4; else if ($$1=="vcx" && NF>2) print $$2; else if ($$1!="vcx" && NF>1) print "../"$$1 }' \
	    | sort -u); \
	  [ -z "$$derived" ] && { echo "check-build-input-roster: derived NOTHING for $$name — v -print-v-files failed, refusing to vouch"; exit 1; }; \
	  entry_label=$$(printf '%s\n' "$$entry" \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/deps/cx-core-code/||" \
	    | sed "s|^$$(cd .. && pwd)/||" \
	    | sed "s|^$(DEPS_THIRD_PARTY_PATH)/||" \
	    | awk -F/ '{ if ($$1=="deps" && $$3=="vcx" && NF>=4) print "../deps/"$$2"/vcx/"$$4; else if ($$1=="vcx" && NF>=2) print $$2; else print }'); \
	  for d in $$derived $$entry_label; do \
	    case "$$roster" in *" $$d "*) ;; *) echo "  MISSING from $$name roster: $$d"; fail=1 ;; esac; \
	  done; \
	  vsrc=$$(printf '%s\n' "$$raw" | grep -v '/third_party/v/vlib/' \
	    | awk -v here="$$(pwd)" '{ if ($$0 !~ /^\//) $$0 = here "/" $$0; print }' \
	    | { if [ -n "$$vroot" ]; then grep -v "^$$vroot/vlib/"; else cat; fi; }); \
	  emb=$$(grep -HEo "[$$]embed_file.['\"][^'\"]+" $$vsrc /dev/null 2>/dev/null | sed -E "s/:.embed_file../ /" \
	    | while read -r f p; do t="$${f%/*}/$$p"; [ -f "$$t" ] && printf '%s/%s\n' "$$(cd "$${t%/*}" && pwd -P)" "$${t##*/}"; done | sort -u); \
	  roster_phys=" $$(for e in $$roster_raw; do if [ -d "$$e" ]; then (cd "$$e" && pwd -P); elif [ -f "$$e" ]; then printf '%s/%s\n' "$$(cd "$$(dirname "$$e")" && pwd -P)" "$$(basename "$$e")"; fi; done | tr '\n' ' ') "; \
	  nemb=0; for t in $$emb; do \
	    nemb=$$((nemb + 1)); ok=0; \
	    for e in $$roster_phys; do case "$$t" in "$$e"|"$$e"/*) ok=1; break ;; esac; done; \
	    [ $$ok -eq 1 ] || { echo "  MISSING from $$name roster: $$t (a \$$embed_file target, #1616)"; fail=1; }; \
	  done; \
	  echo "check-build-input-roster: $$name embeds $$nemb file(s), each checked against its roster"; \
	  echo "check-build-input-roster: $$name derives [$$(echo $$derived $$entry | tr '\n' ' ')]"; \
	done; \
	if [ $$fail -ne 0 ]; then \
	  echo "check-build-input-roster: a roster is SHORT — the guard would vouch for an artifact built from"; \
	  echo "  inputs it does not watch, which is the stale-binary escape #984 and the v0.17.0 audit each"; \
	  echo "  paid for. Add the module(s) or embedded file(s) to the roster named beside the artifact above —"; \
	  echo "  LIB_INPUT_DIRS, CLI_INPUT_DIRS or BUILD_INPUT_DIRS — in vcx/Makefile."; \
	  exit 1; \
	fi; \
	echo "check-build-input-roster OK — every compiled module and every embedded file of all SEVEN artifacts is watched by its guard"

# ── The stamp SPLIT (#984) ───────────────────────────────────────────────────
# libcx received NO version defines at all until #984, so the C-ABI
# `cx_version()` answered the unstamped `0.0.0-dev` in every build, release
# artifacts included. The library now gets a stamp — but a NARROWER one than the
# binaries, and the split is deliberate:
#
#   LIB_VERSION_DEFINES  version + release state.  Both change RARELY:
#     CX_VERSION on a bump (which already relinks — ../VERSION is a
#     BUILD_INPUT_DIR), CX_RELEASE only when a tag lands on, or leaves, a clean
#     tree. Carrying them in LIB_BUILD_ID therefore costs ~one relink per cut,
#     and it is REQUIRED: whatever an artifact stamps must be part of its build
#     identity, or the up-to-date guard hands back a binary whose stamp lies.
#
#   CX_COMMIT / CX_CORE_COMMIT / CX_BUILD_DATE / CX_GC_NAME / CX_VFORK / CX_VSTAMP_*  stay OFF the library.
#     Not because tracking them is expensive to write, but because either
#     branch of carrying the commit is wrong. Track it in LIB_BUILD_ID and the
#     shipped -prod dylib relinks on every commit and every clean<->dirty
#     transition — MEASURED at 1m36s wall / 94s CPU per relink on the reference
#     machine (#984), imposed on commits that do not touch a single build input
#     (a docs-only or ledger-only commit), and each relink reopens the #902
#     window where a test step dlopens a dylib mid-write. Leave it OUT of
#     LIB_BUILD_ID and the guard serves a library stamped with a commit it was
#     not built from — precisely the unfalsifiable stamp #666 and #979 exist to
#     remove. The third way is to not make the claim: the ABI has no provenance
#     surface (spec/abi.md §2.1 is version/abi-version/features — commit, core
#     commit, build date, gc and V fork are `cx --version` lines and nothing
#     else), semver ignores build metadata in precedence so `X.Y.Z-dev` orders
#     identically to `X.Y.Z-dev+<commit>`, and omitting it keeps libcx a
#     deterministic function of source + flags + VERSION + tag state. See
#     cx.version_stamp in vcx/cx/cabi.v, which both surfaces compose through.
LIB_VERSION_DEFINES := -d cx_version=$(CX_VERSION) -d cx_release=$(CX_RELEASE)
# CX_EMBED_REPOS (https://github.com/cx-home/cx-private/issues/2166): the
# repository, at the sha it was built from, of every module text the binary
# embeds -- `cx version --embedded` prints it beside each module's sha256, so
# a binary copied away from its checkout still names what it carries. One
# `<repo>@<short sha>[-dirty]` per git checkout under DEPS_ROOT_PATH (the
# front door's deps/, every product and package repository a module is
# embedded from), comma-joined; a directory that is no checkout of its own is
# skipped. Core's own modules are named from CX_CORE_COMMIT. Twenty-five git
# reads take about a second, so the value is computed on first use and kept
# (the $(eval) below), never at parse time: a `make print-X` or a goal that
# builds no cx pays nothing for it, and VERSION_DEFINES is recursive for the
# same reason.
CX_EMBED_REPOS = $(eval CX_EMBED_REPOS := $$(shell for d in $(DEPS_ROOT_PATH)/*/; do s=$$$$(git -C $$$$d rev-parse --short=10 HEAD 2>/dev/null) || continue; test "$$$$(git -C $$$$d rev-parse --show-toplevel 2>/dev/null)" = "$$$$(cd $$$$d && pwd -P)" || continue; test -n "$$$$(git -C $$$$d status --porcelain --untracked-files=no 2>/dev/null)" && s=$$$$s-dirty; printf "%s%s@%s" "$$$$sep" $$$$(basename $$$$d) $$$$s; sep=,; done))$(CX_EMBED_REPOS)
# CX_EMBED_OWNERS (cx-private#2166): the repository of each embedded module, `<module>:<repo>`
# comma-joined: tools/embed_owners.sh reads every register_bundled_embed site under DEPS_ROOT_PATH and
# DEPS_EXTRA_VPATH (a product embeds `../../stdlib/<m>.cx`, which names no repository, and V keeps no
# absolute path of an embedded file). `cx version --embedded` joins it with CX_EMBED_REPOS. Computed on
# first use and kept, as CX_EMBED_REPOS.
CX_EMBED_OWNERS = $(eval CX_EMBED_OWNERS := $$(shell sh $(CURDIR)/tools/embed_owners.sh $(DEPS_ROOT_PATH) $(DEPS_EXTRA_VPATH)))$(CX_EMBED_OWNERS)
VERSION_DEFINES = $(LIB_VERSION_DEFINES) -d cx_commit=$(CX_COMMIT) -d cx_core_commit=$(CX_CORE_COMMIT) -d cx_build_date=$(CX_BUILD_DATE) -d cx_gc=$(CX_GC_NAME) -d cx_vfork=$(CX_VFORK) -d cx_vstamp_src=$(CX_VSTAMP_SRC) -d cx_vstamp_bin=$(CX_VSTAMP_BIN) $(if $(CX_TCC_KIT),-d cx_tcc_dir=$(CX_TCC_KIT),) $(CX_LIBTCC_DEFINE) -d cx_embed_repos=$(CX_EMBED_REPOS) -d cx_embed_owners=$(CX_EMBED_OWNERS)

# print-<VAR> — read one derived build variable without building anything.
# The release scripts and the provenance step ask the Makefile which state it
# chose instead of re-deriving it, so there is exactly ONE implementation of the
# rule. Call it quietly, or `-C` brackets the value with Entering/Leaving lines:
#   make -s --no-print-directory -C vcx print-CX_RELEASE
print-%:
	@echo '$($*)'

# CX_VERSION|CX_RELEASE join the lib identity for the reason CX_RELEASE joins
# CLI_BUILD_ID below: they are STAMPED INTO the artifact, so a build id that
# ignored them would let the guard hand back a library claiming the wrong
# version — or claiming a release from before the tag existed.
#
# CX_SRC_HASH joins it for the reason argued at the variable (#1064): without a
# content field the guard's green means only "the artifact is younger than these
# sources", which an edit landing mid-build defeats permanently.
# cx-private#1439 (owner 2026-10-21, (a)): libcx exports exactly its published surface. V's
# -shared exports every C symbol the runtime and stdlib emit (1,213 at cx-private 6ae511be7; the
# intended ones are 186), so the link takes an export list generated from the ABI gate's surface
# file (the cx_* entry points include/cx.h declares, and the vgc_* the embedding contract
# exposes): Apple ld's -exported_symbols_list, a GNU ld version script elsewhere. The list's hash
# is a build-id field, so a surface change relinks; cx-private's libcx-abi-gate asserts the
# exported set equals the surface file.
LIB_EXPORTS_SRC := $(CURDIR)/tests/runners/abi_gate/libcx_abi_surface.txt
LIB_EXPORTS := $(abspath $(TARGET))/libcx.exports
LIB_EXPORTS_HASH := $(shell shasum -a 256 < $(LIB_EXPORTS_SRC) | cut -c1-16)
ifeq ($(UNAME_S), Darwin)
  LIB_EXPORTS_LDFLAGS := -ldflags "-Wl,-exported_symbols_list,$(LIB_EXPORTS)"
else
  LIB_EXPORTS_LDFLAGS := -ldflags "-Wl,--version-script,$(LIB_EXPORTS)"
endif
.PHONY: lib-exports
# The scratch names carry the shell's pid: two make processes over this tree (cx-private's
# parallel gate runs `make -C vcx` from several targets at once) each write their own pair and
# rename the result into place, so one never reads a file the other removed.
lib-exports: $(TARGET)
	@t=$(LIB_EXPORTS).$$$$; \
	  grep -E '^(cx_|vgc_)[A-Za-z0-9_]+$$' $(LIB_EXPORTS_SRC) > $$t.names && \
	  if [ "$(UNAME_S)" = Darwin ]; then sed 's/^/_/' $$t.names > $$t.tmp; \
	  else { echo '{ global:'; sed 's/$$/;/' $$t.names; echo 'local: *; };'; } > $$t.tmp; fi && \
	  rm -f $$t.names && mv -f $$t.tmp $(LIB_EXPORTS)

# cx-private#1439, the other -shared links (libcx-core, the embed profile's libcx, libcx_arrow):
# each publishes only cx_/vgc_ entry points too, but a subset of the surface file's (libcx-core
# carries no platform half, libcx_arrow its own cx_arrow_*), and an exact list naming a symbol a
# library does not define fails the link. So they link with the pattern list — cx_* and vgc_*,
# wildcards both linkers take — which exports every cx_/vgc_ symbol the library defines and
# nothing of the V stdlib, runtime or vendored statics. The pattern joins each one's build id.
LIB_EXPORTS_GLOB := $(abspath $(TARGET))/libcx.exports-glob
ifeq ($(UNAME_S), Darwin)
  LIB_GLOB_LDFLAGS := -ldflags "-Wl,-exported_symbols_list,$(LIB_EXPORTS_GLOB)"
else
  LIB_GLOB_LDFLAGS := -ldflags "-Wl,--version-script,$(LIB_EXPORTS_GLOB)"
endif
.PHONY: lib-exports-glob
lib-exports-glob: $(TARGET)
	@t=$(LIB_EXPORTS_GLOB).$$$$; \
	  if [ "$(UNAME_S)" = Darwin ]; then printf '_cx_*\n_vgc_*\n' > $$t; \
	  else printf '{ global: cx_*; vgc_*; local: *; };\n' > $$t; fi && mv -f $$t $(LIB_EXPORTS_GLOB)

LIB_BUILD_ID = $(V)|$(PROD_FLAGS)|$(CX_GC)|$(CX_ENGINES)|$(CX_DFLAGS)|$(PROD_CFLAGS)|$(CX_VERSION)|$(CX_RELEASE)|$(LIB_SRC_HASH)|$(LIB_EXPORTS_HASH)|lib
# Field roster parallel to LIB_BUILD_ID (#995) — names the differing field on
# the guard's relink line. Keep the two in step; a length mismatch degrades the
# message to a raw id delta, it never changes the relink decision.
LIB_BUILD_ID_FIELDS := V|PROD_FLAGS|CX_GC|CX_ENGINES|CX_DFLAGS|PROD_CFLAGS|CX_VERSION|CX_RELEASE|CX_SRC_HASH|LIB_EXPORTS|kind
# ATOMIC (https://github.com/cx-home/cx-core-code/issues/445). lib linked and
# stripped $(LIB) in place under the guard, then ran the portable-links helper
# on the live $(LIB) OUTSIDE the relink lock, on every make — one that answered
# `up to date` too. While one make relinked, each sibling's helper read a
# half-written dylib ('portable-links: FAILED to set the install name of
# target/libcx.dylib', five steps of TRAIN 521's gate within 3 s). It now has
# lib-dev's shape: link, strip and repair in a per-pid side directory under
# the artifact's own basename, inside the guard, and rename the result over
# $(LIB). A make that answers `up to date` does not touch the dylib.
# scripts/dev_relink_guard_check.cx case 10 proves it.
lib: re2-shim $(TARGET) lib-exports
	@$(call UPTODATE_GUARD,$(LIB),$(LIB_BUILD_ID),mkdir -p $(TARGET)/.lib.$$$$ && $(V) $(VQUIET) $(PROD_FLAGS) $(CX_GC) $(CX_ENGINES) $(CX_DFLAGS) $(LIB_VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" $(LIB_EXPORTS_LDFLAGS) -shared -o $(TARGET)/.lib.$$$$/$(notdir $(LIB)) $(LIB_ENTRY)/ && $(STRIP) $(TARGET)/.lib.$$$$/$(notdir $(LIB)) && $(PORTABLE) $(TARGET)/.lib.$$$$/$(notdir $(LIB)) && mv -f $(TARGET)/.lib.$$$$/$(notdir $(LIB)) $(LIB) && rm -rf $(TARGET)/.lib.$$$$ || { rm -rf $(TARGET)/.lib.$$$$; false; },$(LIB_BUILD_ID_FIELDS),$(LIB_INPUT_DIRS))

# Unoptimised build for local development (faster compile, debuggable).
# `-cc cc` (clang): tcc on macOS cannot compile the patched builtin's C11 atomics
# (`atomic_fetch_*_explicit`) or `@[thread_local]` TLS (see the `cli` note). `-prod`
# builds already force clang; the dev builds must opt in explicitly.
# CX_DFLAGS — extra `-d` build flags for opt-in, gated backends that link an
# external library the default build must NOT pull in (e.g. `-d cx_db_pg` →
# libpq). Default empty, so
# the standard build links nothing beyond the CX_ENGINES defaults above.
# Works on the shipped-shape targets too (#520):
#   make -C vcx build CX_DFLAGS='-d cx_db_pg'
CX_DFLAGS ?=
# #902 — the dev library gets its OWN path. It used to write $(LIB), the same
# file the -prod `lib` recipe writes, so under `make test -j` one recipe could
# be writing (or stripping) the dylib while another step dlopened it — and,
# worse, WHICH build the steps tested was decided by which recipe finished
# last. Nothing links this artifact (cli-dev compiles cmd/ directly); it exists
# only so a dev build leaves a loadable library behind, so giving it a distinct
# name costs nothing and makes the collision impossible by construction.
LIB_DEV := $(TARGET)/$(basename $(LIB_NAME))-dev$(suffix $(LIB_NAME))

#
# GUARDED + ATOMIC (https://github.com/cx-home/cx-private/issues/2165). lib-dev
# and cli-dev relinked on EVERY call: the front door's merge gate runs
# `make build-vcx build-vcx-dev build-vcx-kit` before each chunk of its selection
# run, and lib/cli answered `up to date` while libcx-dev and cx-dev relinked from
# scratch, ~11 min a chunk, ~10 chunks a merge. They now carry UPTODATE_GUARD with
# their own build identity (LIB_DEV_BUILD_ID / CLI_DEV_BUILD_ID: the dev flags, the
# content hash of the same input roster lib/cli watch, kind lib-dev / cli-dev), so
# a chunk with unchanged inputs links nothing. And lib-dev ran the portable-links
# helper IN PLACE on the live $(LIB_DEV): a second build-vcx-dev in the same tree
# raced it ('portable-links: FAILED to set the install name of
# target/libcx-dev.dylib', test-vcx-cmd in merges 470 and 471). It now links into
# a per-pid side directory under the artifact's own basename (the helper's
# install name is @rpath/<basename>), repairs that copy and renames it over
# $(LIB_DEV), the way cli-dev already did. scripts/dev_relink_guard_check.cx
# proves both.
LIB_DEV_BUILD_ID = $(V)|$(CX_GC)|$(CX_ENGINES)|$(CX_DFLAGS)|$(CX_VERSION)|$(CX_RELEASE)|$(LIB_SRC_HASH)|$(LIB_EXPORTS_HASH)|lib-dev
LIB_DEV_BUILD_ID_FIELDS := V|CX_GC|CX_ENGINES|CX_DFLAGS|CX_VERSION|CX_RELEASE|CX_SRC_HASH|LIB_EXPORTS|kind
lib-dev: re2-shim $(TARGET) lib-exports
	@$(call UPTODATE_GUARD,$(LIB_DEV),$(LIB_DEV_BUILD_ID),mkdir -p $(TARGET)/.lib-dev.$$$$ && $(V) $(VQUIET) -cc cc $(CX_GC) $(CX_ENGINES) $(CX_DFLAGS) $(LIB_VERSION_DEFINES) $(LIB_EXPORTS_LDFLAGS) -shared -o $(TARGET)/.lib-dev.$$$$/$(notdir $(LIB_DEV)) $(LIB_ENTRY)/ && $(PORTABLE) $(TARGET)/.lib-dev.$$$$/$(notdir $(LIB_DEV)) && mv -f $(TARGET)/.lib-dev.$$$$/$(notdir $(LIB_DEV)) $(LIB_DEV) && rm -rf $(TARGET)/.lib-dev.$$$$ || { rm -rf $(TARGET)/.lib-dev.$$$$; false; },$(LIB_DEV_BUILD_ID_FIELDS),$(LIB_INPUT_DIRS))

# ── Ring-0 artifacts (I2, partition spec §5): libcx-core + data-profile cx ──
# libcx-core builds ONLY vcx/cx/ — the Ring-0 strict sink — so the shared
# library carries the cx_* C ABI family (cabi.v) and nothing above it: no
# evaluator, no cx_code_* exports, no DB engines, no protocol stack. The
# monolith libcx (built from code/) is UNCHANGED and keeps shipping — the
# strangler rule; the I2 extraction gate proves the two byte-identical over
# the Ring-0 corpus. No CX_ENGINES here: those are code-module `$if` gates
# with no Ring-0 references. re2 rides in via vcx/cx/regex_re2.v #flags
# (schema §7.1 makes RE2 normative — a Ring-0 dependency by spec).
ifeq ($(UNAME_S), Darwin)
  LIB_CORE_NAME := libcx-core.dylib
else
  LIB_CORE_NAME := libcx-core.so
endif
LIB_CORE := $(TARGET)/$(LIB_CORE_NAME)

.PHONY: lib-core lib-core-dev cli-data cli-data-dev build-data build-data-dev
# RULED: CR-6 (#1129) — `-d cx_ring0_only` is the HONEST-MASK flag. cabi.v's
# cx_features composes the capability bitmask per build the way bit 23 (arrow)
# already does; under this flag it clears the bits a Ring-0-only artifact
# cannot honor (28 evaluator, 30 templates, 31 diagram, 34 [?def], 35 [?lib],
# 38 capability security, 41 the joint EV-PULL+columnar bit — core carries
# only the columnar half). Without it libcx-core handed every binding the
# MONOLITH's mask, and abi.md §3 makes that mask load-bearing: a binding
# probing bit 28 dlsym'd cx_code_eval and got NULL. This flag belongs to the
# lib-core recipes ONLY — the monolith's mask is unchanged.
LIB_CORE_DFLAGS := -d cx_ring0_only

# ── The §4 profile artifacts' up-to-date guards (#1449, RULED: 1449-a) ───────
# Every `*-dev` profile recipe below is .PHONY, so before #1449 each one
# RELINKED unconditionally — and `test-profile-gate` built the whole matrix
# from scratch inside the serial tail of `make test`, after the -j block had
# already drained. 1449-a moves those builds INTO the block; the tail then has
# to find them built, and the mechanism for that is the same relink guard the
# shipped `cli`/`lib` targets carry (#902/#1056/#1064, UPTODATE_GUARD above):
# skip iff the artifact exists, its stamped build identity is unchanged, and no
# input is newer than it.
#
# Two rosters, for the reason the #984 stamp SPLIT gives:
#   PROFILE_CLI_BUILD_ID  the three profile BINARIES stamp $(VERSION_DEFINES),
#     so commit / gc / V fork are part of what they ARE and must join the
#     identity — a guard that ignored them would hand back a binary whose
#     `cx --version` lies.
#   PROFILE_LIB_BUILD_ID  libcx-core and the embed libcx stamp
#     $(LIB_VERSION_DEFINES) only, so they carry version + release state and
#     nothing else — the deliberate narrower stamp argued at LIB_BUILD_ID.
#
# Both carry CX_SRC_HASH (#1064): the CONTENT of BUILD_INPUT_DIRS, which is
# what makes the SKIP arm's claim true rather than merely plausible, and which
# already subsumes CX_PRIMER_HASH (#1009) because ../docs/llm is in that set.
# The watched input set is the UNION, BUILD_INPUT_DIRS, not a per-artifact
# roster: over-inclusion costs a relink that was not needed, under-inclusion is
# the silent stale-artifact escape #984 paid for. Since #1071 the union is
# PROVEN for these five too — check-build-input-roster derives each of their
# entry points under its own defines and fails if BUILD_INPUT_DIRS is short, so
# all seven artifacts are gated, not two.
#
# $(call PROFILE_*_BUILD_ID,<profile -d flags>,<kind>) — <kind> is the recipe
# name, so two recipes writing the SAME path can never be mistaken for one
# another (#1056). The `-prod` siblings write no stamp at all; each of them
# REMOVES the dev stamp first, so a prod artifact can never be served under a
# dev build id.
PROFILE_CLI_BUILD_ID = $(V)|$(CX_GC)|$(CX_DFLAGS)|$(1)|$(CX_VERSION)|$(CX_RELEASE)|$(CX_COMMIT)|$(CX_CORE_COMMIT)|$(CX_GC_NAME)|$(CX_VFORK)|$(CX_VSTAMP_SRC)|$(CX_VSTAMP_BIN)|$(CX_SRC_HASH)|$(CX_EMBED_REPOS)|$(CX_EMBED_OWNERS)|$(2)
PROFILE_CLI_BUILD_ID_FIELDS := V|CX_GC|CX_DFLAGS|PROFILE_DFLAGS|CX_VERSION|CX_RELEASE|CX_COMMIT|CX_CORE_COMMIT|CX_GC_NAME|CX_VFORK|CX_VSTAMP_SRC|CX_VSTAMP_BIN|CX_SRC_HASH|CX_EMBED_REPOS|CX_EMBED_OWNERS|kind
PROFILE_LIB_BUILD_ID = $(V)|$(CX_GC)|$(CX_DFLAGS)|$(1)|$(CX_VERSION)|$(CX_RELEASE)|$(CX_SRC_HASH)|$(2)
PROFILE_LIB_BUILD_ID_FIELDS := V|CX_GC|CX_DFLAGS|PROFILE_DFLAGS|CX_VERSION|CX_RELEASE|CX_SRC_HASH|kind

LIB_CORE_BUILD_ID = $(call PROFILE_LIB_BUILD_ID,$(LIB_CORE_DFLAGS) exports=cx_*+vgc_*,lib-core-dev)

lib-core: re2-shim $(TARGET) lib-exports-glob
	@rm -f $(LIB_CORE).buildid $(LIB_CORE).writer
	$(V) $(VQUIET) $(PROD_FLAGS) $(CX_GC) $(CX_DFLAGS) $(LIB_CORE_DFLAGS) $(LIB_VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_CORE) $(CXD_V)/cx/
	@$(PORTABLE) $(LIB_CORE)
	$(STRIP) $(LIB_CORE)

lib-core-dev: re2-shim $(TARGET) lib-exports-glob
	@$(call UPTODATE_GUARD,$(LIB_CORE),$(LIB_CORE_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_DFLAGS) $(LIB_CORE_DFLAGS) $(LIB_VERSION_DEFINES) $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_CORE) $(CXD_V)/cx/,$(PROFILE_LIB_BUILD_ID_FIELDS),$(BUILD_INPUT_DIRS),$(LIB_CORE))
	@$(PORTABLE) $(LIB_CORE)

# data-profile cx (partition spec §4): one binary NAME (cx), profile-decided
# verb set — parse/emit/convert/canonical/hash/eq/diff/validate (+ version),
# NO run/eval verb. Built from cmd_data/ which imports only cx + the shared
# Ring-0 verb layer cli/, so cannot-execute is a property of the artifact.
# Lands under target/profiles/data/ so the basename stays `cx` without
# clobbering the monolith CLI; the I4 profile/installer wiring picks the
# install path.
CLI_DATA := $(TARGET)/profiles/data/cx
CLI_DATA_BUILD_ID = $(call PROFILE_CLI_BUILD_ID,,cli-data-dev)

cli-data: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/data
	@rm -f $(CLI_DATA).buildid $(CLI_DATA).writer
	$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_DFLAGS) $(VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" -o $(CLI_DATA) $(CXD_V)/cmd_data/
	@$(PORTABLE) $(CLI_DATA)
	$(STRIP) $(CLI_DATA)

cli-data-dev: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/data
	@$(call UPTODATE_GUARD,$(CLI_DATA),$(CLI_DATA_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_DFLAGS) $(VERSION_DEFINES) -o $(CLI_DATA) $(CXD_V)/cmd_data/,$(PROFILE_CLI_BUILD_ID_FIELDS),$(BUILD_INPUT_DIRS),$(CLI_DATA))
	@$(PORTABLE) $(CLI_DATA)

build-data: lib-core cli-data
build-data-dev: lib-core-dev cli-data-dev

# -prod strictness gate (#338): run the V *checker* with the same -prod flags
# `lib` compiles with. -prod enables strict map-index checks (`or {}` required
# on sum-type / pointer-carrying map values) that the dev build tolerates, so
# a dev-green tree can still fail the shipped-artifact build. Checker-only
# (`-check`, no codegen, no cc), so it runs in ~2s and never touches target/.
# `-prod` is passed explicitly — NOT $(PROD_FLAGS) — because PROD_FLAGS goes
# empty when third_party/v is absent (the documented fallback keeps *builds*
# working); the checker needs no patched runtime, so the gate must still bite.
check-prod:
	$(V) $(VQUIET) -prod $(CX_GC) $(CX_ENGINES) $(CX_DFLAGS) -check -shared $(LIB_ENTRY)/

# Optional Apache Arrow C-Data interop library (libcx_arrow per
# spec/abi.md §2.11). Separate from libcx; bindings dlopen
# this library independently. Capability bit 23 (0x800000) is
# advertised via libcx_arrow's own cx_arrow_features symbol — libcx
# itself does not set bit 23. Module-level state requires
# -enable-globals.
# $(LIB_VERSION_DEFINES) here too (#984): arrow/ imports cx, so cabi.v's
# `cx_version` export rides in libcx_arrow as well. `cx_arrow_version` is the
# library's OWN independent version and is unaffected — but a second, unstamped
# `cx_version` in a dlopen'd sibling is exactly the kind of symbol a consumer
# resolves by accident, and it must not answer differently from libcx's.
lib-arrow: $(TARGET) lib-exports-glob
	$(V) $(VQUIET) -enable-globals $(CX_GC) $(LIB_VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_ARROW) $(CXD_V)/arrow/
	@$(PORTABLE) $(LIB_ARROW)
	$(STRIP) $(LIB_ARROW)

lib-arrow-dev: $(TARGET) lib-exports-glob
	$(V) $(VQUIET) -cc cc -enable-globals $(CX_GC) $(LIB_VERSION_DEFINES) $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_ARROW) $(CXD_V)/arrow/
	@$(PORTABLE) $(LIB_ARROW)

# ── Optional Apache Arrow FILE I/O: Parquet + Arrow IPC ("Phase C").
# Gated `-d cx_arrow_files`; links libarrow/libparquet (which YOU supply — cx
# ships only the thin C++ connector shim, never Arrow itself) into libcx_arrow.
# The base lib-arrow above stays fully dependency-free; core libcx never links
# Arrow at all. Apache Arrow is discovered via pkg-config.
#
#   macOS:  brew install apache-arrow   (keg-only; pkgconfig dir added below)
#   Linux:  apt install libarrow-dev libparquet-dev   (or dnf/conda/vcpkg)
#
# LEAN PRODUCTION BUILD: the brew bottle is full-featured and drags S3/aws +
# flight/gandiva (llvm/grpc) you don't need. For a minimal footprint build
# Arrow from source with Parquet on and the rest off:
#   cmake -DARROW_PARQUET=ON -DARROW_S3=OFF -DARROW_FLIGHT=OFF \
#         -DARROW_GANDIVA=OFF -DARROW_BUILD_SHARED=ON …
# Our path links only libarrow + libparquet (+ thrift/compression) ≈ tens of MB.
ARROW_SHIM_SRC := $(CXD_V)/arrow/shim/cx_arrow_shim.cc
ARROW_SHIM_LIB := $(TARGET)/libcx_arrow_shim.a
ifeq ($(UNAME_S), Darwin)
  ARROW_PKGCONFIG := /opt/homebrew/opt/apache-arrow/lib/pkgconfig
else
  ARROW_PKGCONFIG :=
endif
ARROW_PC := PKG_CONFIG_PATH="$(ARROW_PKGCONFIG):$$PKG_CONFIG_PATH"
ARROW_CXXFLAGS := $(shell $(ARROW_PC) pkg-config --cflags arrow parquet 2>/dev/null)

arrow-shim: $(ARROW_SHIM_LIB)

$(ARROW_SHIM_LIB): $(ARROW_SHIM_SRC) $(CXD_V)/arrow/shim/cx_arrow_shim.h Makefile | $(TARGET)
	c++ -std=c++20 -O2 -fPIC $(ARROW_CXXFLAGS) -c $(ARROW_SHIM_SRC) -o $(TARGET)/cx_arrow_shim.o
	rm -f $(ARROW_SHIM_LIB)
	$(AR_STATIC) $(ARROW_SHIM_LIB) $(TARGET)/cx_arrow_shim.o
	$(CHECK_AR_ALIGN) $(ARROW_SHIM_LIB)

# cx-private#2022: the shim as a SHARED library, linked to libarrow and libparquet, for a cx built
# with -d cx_arrow_lazy (cx-core-data arrow_files_lazy_d_cx_arrow_lazy.v). That cx links nothing of
# Arrow and loads this on its first Parquet or Arrow IPC file, found beside it in $(TARGET) — so a
# program that never touches such a file never loads Arrow. A consumer whose Arrow is not on
# pkg-config's path passes ARROW_CXXFLAGS and ARROW_LDFLAGS.
ifeq ($(UNAME_S), Darwin)
  ARROW_SHIM_SO := $(TARGET)/libcx_arrow_shim.dylib
else
  ARROW_SHIM_SO := $(TARGET)/libcx_arrow_shim.so
endif
ARROW_LDFLAGS := $(shell $(ARROW_PC) pkg-config --libs arrow parquet 2>/dev/null)

arrow-shim-shared: $(ARROW_SHIM_SO)

$(ARROW_SHIM_SO): $(ARROW_SHIM_SRC) $(CXD_V)/arrow/shim/cx_arrow_shim.h Makefile | $(TARGET)
	c++ -std=c++20 -O2 -fPIC -shared $(ARROW_CXXFLAGS) $(ARROW_SHIM_SRC) $(ARROW_LDFLAGS) -o $(ARROW_SHIM_SO)

lib-arrow-files: arrow-shim $(TARGET) lib-exports-glob
	$(ARROW_PC) $(V) $(VQUIET) -enable-globals $(CX_GC) -d cx_arrow_files $(LIB_VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_ARROW) $(CXD_V)/arrow/
	@$(PORTABLE) $(LIB_ARROW)
	$(STRIP) $(LIB_ARROW)

lib-arrow-files-dev: arrow-shim $(TARGET) lib-exports-glob
	$(ARROW_PC) $(V) $(VQUIET) -cc cc -enable-globals $(CX_GC) -d cx_arrow_files $(LIB_VERSION_DEFINES) $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_ARROW) $(CXD_V)/arrow/
	@$(PORTABLE) $(LIB_ARROW)

# CLI binary — PROD_CFLAGS (-O2 since FLAGS-1; was -Os), NOT V `-prod`. `-prod`
# turns warnings into errors, and the cmd/ semantic-token legend carries
# intentionally-unset constants (e.g. tt_property — a protocol index slot, not
# dead code, so it can't be removed without shifting the legend). The heavy
# logic ships -prod in libcx; the cli is a thin dispatch layer, so -Os is the
# right trade. (To enable -prod cli later: reference the legend slots so V
# doesn't flag them, then add $(PROD_FLAGS) here.)
# `-cc cc` (clang) — NOT V's default tcc: cx's builtin carries `@[thread_local]`
# globals (cx_region) + the vgc per-thread cache, and tcc on macOS cannot compile
# `__thread` TLS ("';' expected (got 'bool')"). The upstream-V forward-port dropped
# the old fork's TLS-patched tcc, so clang is required for any cx build.
# (The build-stamped version block that feeds $(VERSION_DEFINES) moved ABOVE the
# lib targets — libcx carries the stamp too since #984, and LIB_BUILD_ID is an
# immediate `:=` that has to see the values.)
#
# CX_RELEASE joins the identity: the SAME commit builds to a different artifact
# once its tag exists (tag_release.sh builds after tagging), so a build id that
# ignored it would let the relink guard hand back the pre-tag `-dev+` binary.
#
# CX_PRIMER_HASH joins it for the mtime-blindness reason argued at the variable
# (#1009): the primer text is an $embed_file input, so its BYTES are part of
# what this artifact is, and only a content field can catch a rewrite that
# raced an in-flight build.
#
# CX_SRC_HASH joins it for the same class of reason one step further out
# (#1064): CX_PRIMER_HASH closed mtime-blindness for ONE $embed_file input,
# while every .v source under BUILD_INPUT_DIRS carried the identical exposure —
# an edit that lands mid-build is older than the artifact that build writes, so
# the mtime clause can never see it again.
CLI_BUILD_ID = $(V)|$(CX_GC)|$(CX_PROFILE_PLATFORM)|$(CX_ENGINES)|$(CX_DFLAGS)|$(PROD_CFLAGS)|$(CLI_LAYOUT_CFLAGS)|$(CX_VERSION)|$(CX_COMMIT)|$(CX_CORE_COMMIT)|$(CX_RELEASE)|$(CX_GC_NAME)|$(CX_VFORK)|$(CX_VSTAMP_SRC)|$(CX_VSTAMP_BIN)|$(CX_PRIMER_HASH)|$(CLI_SRC_HASH)|$(CX_EMBED_REPOS)|$(CX_EMBED_OWNERS)|cli
# Field roster parallel to CLI_BUILD_ID (#995) — see LIB_BUILD_ID_FIELDS.
CLI_BUILD_ID_FIELDS := V|CX_GC|CX_PROFILE_PLATFORM|CX_ENGINES|CX_DFLAGS|PROD_CFLAGS|CLI_LAYOUT_CFLAGS|CX_VERSION|CX_COMMIT|CX_CORE_COMMIT|CX_RELEASE|CX_GC_NAME|CX_VFORK|CX_VSTAMP_SRC|CX_VSTAMP_BIN|CX_PRIMER_HASH|CX_SRC_HASH|CX_EMBED_REPOS|CX_EMBED_OWNERS|kind
ifneq ($(CLI_STRINGS_OBJ),)
$(CLI_STRINGS_OBJ): $(CLI_STRINGS) | $(TARGET)
	cc -O2 -c $(CLI_STRINGS) -o $(CLI_STRINGS_OBJ)
endif
cli: re2-shim $(TARGET) $(CLI_STRINGS_OBJ)
	@$(call UPTODATE_GUARD,$(CLI),$(CLI_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PROFILE_PLATFORM) $(CX_ENGINES) $(CX_DFLAGS) $(VERSION_DEFINES) -cflags "$(PROD_CFLAGS) $(CLI_LAYOUT_CFLAGS)" -o $(CLI) cmd/ $(DEPS_EXTRA_CMD_DIR) && $(STRIP) $(CLI),$(CLI_BUILD_ID_FIELDS),$(CLI_INPUT_DIRS))
	@$(PORTABLE) $(CLI)

# cx-core-code#145: regenerate cli.order (see CLI_LAYOUT_CFLAGS). The cli once more with func-level sanitizer coverage and
# the training hook (scripts/cli_order/order_cov.c, compiled without coverage), then scripts/cli_order/order.cx runs its
# training under that build and writes the entered functions, first entry first. Run after a change that renames or adds
# many hot functions; a stale entry is ignored by the linker and a missing one keeps its source-order place. Darwin only.
# cx-private#2063: the link kit once more with the same coverage (kit-cov), so the training also runs a built program —
# the floor, `cx build --native` from kit-cov — and the order ends with the functions OUT enters at its start and the
# cli never does (the kit's copy of cli.order lays out OUT's image as well as the cli's). CLI_ORDER_OUT (default the
# tree's cli.order) is where the order is written (cli_order_trainer_test writes a scratch copy).
# https://github.com/cx-home/cx-private/issues/2052: the same training writes the kit's own order (KIT_ORDER_OUT, beside
# CLI_ORDER_OUT: the tree's kit.order by default) — the functions built programs enter first (the floor, then programs
# that import modules and run native code, each built from kit-cov), then the cli's. `make cli-kit` copies it into the kit.
# https://github.com/cx-home/cx-core-code/issues/268: those programs are scripts/cli_order/train's (order.cx's TRAIN):
# cx-examples' benchmarks as the game runs them, the programs the bar's table builds; bench/game feeds the cli's runs.
CLI_ORDER_DIR := $(TARGET)/cli-order
CLI_ORDER_OUT := $(CLI_ORDER)
KIT_ORDER_OUT = $(dir $(abspath $(CLI_ORDER_OUT)))kit.order
CLI_ORDER_COV_CFLAGS = $(PROD_CFLAGS) -fsanitize-coverage=func,trace-pc-guard $(abspath $(CLI_ORDER_DIR))/order_cov.o
.PHONY: cli-order
cli-order: cli
ifeq ($(UNAME_S),Darwin)
	rm -rf $(CLI_ORDER_DIR) && mkdir -p $(CLI_ORDER_DIR)
	cc -O2 -c $(CURDIR)/../scripts/cli_order/order_cov.c -o $(abspath $(CLI_ORDER_DIR))/order_cov.o
	$(MAKE) cli CLI=$(abspath $(CLI_ORDER_DIR))/cx-cov STRIP=true CLI_LAYOUT_CFLAGS= PROD_CFLAGS="$(CLI_ORDER_COV_CFLAGS)"
	$(MAKE) cli-kit CLI_KIT=$(abspath $(CLI_ORDER_DIR))/kit-cov STRIP=true CLI_KIT_LAYOUT_CFLAGS= PROD_CFLAGS="$(CLI_ORDER_COV_CFLAGS)"
	$(abspath $(CLI)) --allow-all $(CURDIR)/../scripts/cli_order/order.cx $(abspath $(CLI_ORDER_DIR))/cx-cov $(abspath $(CLI_ORDER_OUT)) $(abspath $(CLI_ORDER_DIR))/work $(CURDIR)/../bench/game $(abspath $(CLI_ORDER_DIR))/kit-cov $(KIT_ORDER_OUT) $(CURDIR)/../scripts/cli_order/train
else
	@echo "cli-order: Mach-O only (ld64 -order_file); nothing to do on $(UNAME_S)"
endif

# https://github.com/cx-home/cx-examples/issues/249: regenerate cli.strings.c (see CLI_STRINGS). The cli once more, linked
# without the list (cx-plain: on a cli whose read literals already lie together the trace read short), runs its
# training under scripts/cli_order/strings_trace.c (a DYLD_INSERT_LIBRARIES dylib: each literal of __cstring a run
# reads, first read first): `cx --version`, an empty program, then bench/game's programs with the run-time native tier
# off (CLI_STRINGS_RUNS, the order trainer's interpreted runs). The literals of the earlier run come first; one named
# by two runs keeps its first place. Run after a change that adds many start-up literals; a literal the cli no longer
# has costs its bytes, one the list lacks keeps its place in the generated C. CLI_STRINGS_OUT (default the tree's
# cli.strings.c) is where it is written. Darwin arm64 only.
CLI_STRINGS_DIR := $(TARGET)/cli-strings
CLI_STRINGS_OUT := $(CLI_STRINGS)
CLI_STRINGS_RUNS := fannkuch-redux.run.cx:8 mandelbrot.run.cx:400 spectral-norm.run.cx:100 binary-trees.run.cx:10 n-body.run.cx:1000 fasta.run.cx:1000 pi-digits.run.cx:100
CLI_STRINGS_ENV = env -i HOME=$(abspath $(CLI_STRINGS_DIR))/home XDG_CACHE_HOME=$(abspath $(CLI_STRINGS_DIR))/home/cache PATH=/usr/bin:/bin CX_NATIVE=0 DYLD_INSERT_LIBRARIES=$(abspath $(CLI_STRINGS_DIR))/strings_trace.dylib
.PHONY: cli-strings
cli-strings:
ifeq ($(UNAME_S),Darwin)
	mkdir -p $(CLI_STRINGS_DIR)/home/cache
	cc -O1 -dynamiclib -o $(abspath $(CLI_STRINGS_DIR))/strings_trace.dylib $(CURDIR)/../scripts/cli_order/strings_trace.c
	printf 'nil\n' > $(CLI_STRINGS_DIR)/empty.cx
	$(MAKE) cli CLI=$(abspath $(CLI_STRINGS_DIR))/cx-plain CLI_LAYOUT_CFLAGS=
	$(CLI_STRINGS_ENV) CX_STRINGS_OUT=$(abspath $(CLI_STRINGS_DIR))/00.txt $(abspath $(CLI_STRINGS_DIR))/cx-plain --version > /dev/null
	$(CLI_STRINGS_ENV) CX_STRINGS_OUT=$(abspath $(CLI_STRINGS_DIR))/01.txt $(abspath $(CLI_STRINGS_DIR))/cx-plain --allow-all $(abspath $(CLI_STRINGS_DIR))/empty.cx > /dev/null
	cd $(CURDIR)/../bench/game && n=10 && for r in $(CLI_STRINGS_RUNS); do n=$$((n+1)); $(CLI_STRINGS_ENV) CX_STRINGS_OUT=$(abspath $(CLI_STRINGS_DIR))/$$n.txt $(abspath $(CLI_STRINGS_DIR))/cx-plain --allow-all $${r%%:*} $${r##*:} > /dev/null || { echo "cli-strings: $$r failed"; exit 1; }; done
	@test -s $(CLI_STRINGS_DIR)/00.txt || { echo "cli-strings: the trace of cx --version is empty (DYLD_INSERT_LIBRARIES refused?)"; exit 1; }
	{ echo '// vcx/cli.strings.c — https://github.com/cx-home/cx-examples/issues/249: the string literals the cli reads at a'; \
	  echo "// run's start, first read first. Written by 'make cli-strings' (scripts/cli_order/strings_trace.c): do not edit."; \
	  echo "// Each literal at a 16-byte place of the object's __TEXT,__cstring (assembler directives, not a function): the cli link takes"; \
	  echo '// this object ahead of the generated C (CLI_LAYOUT_CFLAGS), and of two copies of a literal ld keeps the more strictly aligned'; \
	  echo "// one (the earlier object's only on a tie), so no static library's 16-aligned copy takes one away (cx-core-code#320)."; \
	  echo '__asm__(".section __TEXT,__cstring,cstring_literals");'; \
	  printf '%s\n' '#define X(s) __asm__(".p2align 4\n\t.asciz " #s);'; \
	  cat $(CLI_STRINGS_DIR)/00.txt $(CLI_STRINGS_DIR)/01.txt $(CLI_STRINGS_DIR)/1[1-9].txt | awk '!seen[$$0]++'; \
	  echo '__asm__(".text");'; } > $(CLI_STRINGS_OUT)
	@echo "cli-strings: $$(grep -c '^X(' $(CLI_STRINGS_OUT)) literals -> $(CLI_STRINGS_OUT)"
else
	@echo "cli-strings: Mach-O only; nothing to do on $(UNAME_S)"
endif

# https://github.com/cx-home/cx-private/issues/2052: regenerate kit.strings.c and kit.data.order (see KIT_STRINGS). The
# tree's cli builds, from its kit and with neither list (CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0; strip a no-op, so
# nm names the globals), the floor and the game's programs the kit's order is trained on (KIT_STRINGS_RUNS: the order
# trainer's built programs), and each built program runs twice: under scripts/cli_order/strings_trace.c (each literal
# of __cstring it reads) and under scripts/cli_order/data_trace.c (each address of __DATA it touches, named by
# data_names.awk against the program's nm). The earlier program's come first; one named by two keeps its first
# place. Run after `make cli-kit` and after a change that adds many start-up literals or globals; a name the kit
# no longer has costs nothing (data) or its bytes (a literal). KIT_STRINGS_OUT (default the tree's kit.strings.c)
# is where the literals are written, kit.data.order beside it. Darwin arm64 only.
KIT_STRINGS_DIR := $(TARGET)/kit-strings
KIT_STRINGS_OUT = $(KIT_STRINGS)
KIT_DATA_ORDER_OUT = $(dir $(abspath $(KIT_STRINGS_OUT)))kit.data.order
KIT_STRINGS_RUNS := n-body.run.cx:1000 pi-digits.run.cx:100 fasta.run.cx:1000 spectral-norm.run.cx:100 binary-trees.run.cx:10 mandelbrot.run.cx:200 fannkuch-redux.run.cx:8
# https://github.com/cx-home/cx-core-code/issues/268: the programs are the order trainer's (scripts/cli_order/train:
# cx-examples' benchmarks, the programs the bar's table builds), and the two that read a fasta on stdin run on one the
# cli writes first (that directory's fasta at 1000): the graded n-body's OUT read 15 of its 22 pages of literals where
# the floor's read 7, trained on bench/game's older copies. reverse-complement (cx-examples main's streaming port) reads
# the same fasta. Twenty programs at most ([12][0-9]: the floor is 10).
KIT_STRINGS_TRAIN := $(CURDIR)/../scripts/cli_order/train
KIT_STRINGS_IN_RUNS := k-nucleotide.run.cx:0 regex-redux.run.cx:0 reverse-complement.run.cx:0
KIT_STRINGS_BUILD_ENV = env -i HOME=$(abspath $(KIT_STRINGS_DIR))/home XDG_CACHE_HOME=$(abspath $(KIT_STRINGS_DIR))/home/cache PATH=$(abspath $(KIT_STRINGS_DIR))/bin:/usr/bin:/bin CX_NATIVE_KIT=$(abspath $(CLI_KIT)) CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0
KIT_STRINGS_RUN_ENV = env -i HOME=$(abspath $(KIT_STRINGS_DIR))/home PATH=
.PHONY: kit-strings
kit-strings:
ifeq ($(UNAME_S),Darwin)
	mkdir -p $(KIT_STRINGS_DIR)/home/cache $(KIT_STRINGS_DIR)/bin
	cd $(KIT_STRINGS_DIR) && for f in [12][0-9].out [12][0-9].txt [12][0-9].dat [12][0-9].nm; do [ ! -f "$$f" ] || unlink "$$f"; done
	cc -O1 -dynamiclib -o $(abspath $(KIT_STRINGS_DIR))/strings_trace.dylib $(CURDIR)/../scripts/cli_order/strings_trace.c
	cc -O1 -dynamiclib -o $(abspath $(KIT_STRINGS_DIR))/data_trace.dylib $(CURDIR)/../scripts/cli_order/data_trace.c
	printf '#!/bin/sh\nexit 0\n' > $(KIT_STRINGS_DIR)/bin/strip && chmod +x $(KIT_STRINGS_DIR)/bin/strip
	printf '[?def f () 0]\n' > $(KIT_STRINGS_DIR)/floor.cx
	cd $(KIT_STRINGS_DIR) && $(KIT_STRINGS_BUILD_ENV) $(abspath $(CLI)) build --native --allow-read --allow-write floor.cx -o 10.out -- > /dev/null
	cd $(KIT_STRINGS_DIR) && $(KIT_STRINGS_RUN_ENV) DYLD_INSERT_LIBRARIES=$(abspath $(KIT_STRINGS_DIR))/strings_trace.dylib CX_STRINGS_OUT=$(abspath $(KIT_STRINGS_DIR))/10.txt ./10.out > /dev/null
	cd $(KIT_STRINGS_DIR) && $(KIT_STRINGS_RUN_ENV) DYLD_INSERT_LIBRARIES=$(abspath $(KIT_STRINGS_DIR))/data_trace.dylib CX_DATA_OUT=$(abspath $(KIT_STRINGS_DIR))/10.dat ./10.out > /dev/null
	cd $(KIT_STRINGS_TRAIN) && $(KIT_STRINGS_BUILD_ENV) $(abspath $(CLI)) --allow-all fasta.run.cx 1000 < /dev/null > $(abspath $(KIT_STRINGS_DIR))/in.fa
	cd $(KIT_STRINGS_TRAIN) && n=10 && for r in $(KIT_STRINGS_RUNS) $(KIT_STRINGS_IN_RUNS); do n=$$((n+1)); o=$(abspath $(KIT_STRINGS_DIR))/$$n; \
	  in=/dev/null; for i in $(KIT_STRINGS_IN_RUNS); do [ "$$r" != "$$i" ] || in=$(abspath $(KIT_STRINGS_DIR))/in.fa; done; \
	  $(KIT_STRINGS_BUILD_ENV) $(abspath $(CLI)) build --native --allow-all $${r%%:*} -o $$o.out -- $${r##*:} < $$in > /dev/null || { echo "kit-strings: cx build --native $$r failed"; exit 1; }; \
	  $(KIT_STRINGS_RUN_ENV) DYLD_INSERT_LIBRARIES=$(abspath $(KIT_STRINGS_DIR))/strings_trace.dylib CX_STRINGS_OUT=$$o.txt $$o.out $${r##*:} < $$in > /dev/null || { echo "kit-strings: $$r failed under strings_trace"; exit 1; }; \
	  $(KIT_STRINGS_RUN_ENV) DYLD_INSERT_LIBRARIES=$(abspath $(KIT_STRINGS_DIR))/data_trace.dylib CX_DATA_OUT=$$o.dat $$o.out $${r##*:} < $$in > /dev/null || { echo "kit-strings: $$r failed under data_trace"; exit 1; }; done
	@test -s $(KIT_STRINGS_DIR)/10.txt && test -s $(KIT_STRINGS_DIR)/10.dat || { echo "kit-strings: the floor's trace is empty (DYLD_INSERT_LIBRARIES refused?)"; exit 1; }
	{ echo '// vcx/kit.strings.c — https://github.com/cx-home/cx-private/issues/2052: the string literals a built program reads'; \
	  echo "// at its start, first read first. Written by 'make kit-strings' (scripts/cli_order/strings_trace.c): do not edit."; \
	  echo '// One function that names them, called by nothing and kept by nothing: the kit carries its object (kit.strings.o), cx build'; \
	  echo "// hands it to the linker ahead of a built program's objects, and the linker lays out there the literals the program keeps"; \
	  echo '// (together in __TEXT,__cstring) and drops the function and every literal only it names.'; \
	  echo '#define X(s) f(s);'; \
	  echo '__attribute__((cold, noinline)) void cx_kit_hot_strings(void (*f)(const char *)) {'; \
	  cat $(KIT_STRINGS_DIR)/[12][0-9].txt | awk '!seen[$$0]++'; \
	  echo '}'; } > $(KIT_STRINGS_OUT)
	for o in $(KIT_STRINGS_DIR)/[12][0-9].out; do nm -n $$o > $${o%.out}.nm && awk -f $(CURDIR)/../scripts/cli_order/data_names.awk $${o%.out}.nm $${o%.out}.dat || exit 1; done | awk '!seen[$$0]++' > $(KIT_DATA_ORDER_OUT)
	@test -s $(KIT_DATA_ORDER_OUT) || { echo "kit-strings: no global named (nm of a built program names none: strip ran?)"; exit 1; }
	@echo "kit-strings: $$(grep -c '^X(' $(KIT_STRINGS_OUT)) literals -> $(KIT_STRINGS_OUT), $$(grep -c . $(KIT_DATA_ORDER_OUT)) globals -> $(KIT_DATA_ORDER_OUT)"
else
	@echo "kit-strings: Mach-O only; nothing to do on $(UNAME_S)"
endif

# CLI link kit — cx-private#1934 s2b (RULED: S2A-1934). The same V build as
# `cli`, run through tools/cc_kit.sh, which builds the binary as `cli` does and
# also records the build as a kit: target/native-kit/libcx-cli.a (cx's C
# compiled with -c) and link.args (the archives, objects and link flags).
# `cx build --native` links the functions a training run generated with this
# kit into OUT, so it needs a C compiler but no V and no cx sources; `cx build`
# copies the kit's cx (stripped) as OUT's image. The kit is built with
# -d cx_no_embedded_sources (cx-private#2008): it embeds no module source, and
# an executable carries its program's import closure in its payload instead.
# Guarded like `cli` (UPTODATE_GUARD): the suite's `cx build` tests need the
# kit, and an unchanged tree does not rebuild it.
# kit.dflags records the kit's -d flags (cx-private#2025): `cx build` refuses a kit
# that lacks a store or database backend the building cx carries, so a columnar
# cx (make columnar-cx) links from its own kit, CLI_KIT=target/native-kit-col.
CLI_KIT := $(TARGET)/native-kit
# -d cx_kit (cx-private#2008 slice 2): the platform's packs register through
# cx_closure_fill, which `cx build` supplies per program, so OUT links only the
# packs its closure needs; on Linux each function gets its own section so the
# link's --gc-sections can drop what nothing reaches (macOS -dead_strip works
# per symbol already)
ifeq ($(UNAME_S),Linux)
CLI_KIT_CFLAGS := -ffunction-sections -fdata-sections
else
CLI_KIT_CFLAGS :=
endif
# cx-private#1934 / cx-core-code#145: the kit carries a training order (cli.order beside libcx-cli.a, copied
# below) and its objects keep the cli's function alignment, so OUT links in that order (build_verb.v build_link_image).
# https://github.com/cx-home/cx-private/issues/2052: the order the kit carries is the kit's own (kit.order, written by
# `make cli-order`: what built programs enter first, then the cli's) when the tree has one, else the cli's.
# The kit is rebuilt when kit.order changes (its guard's inputs below); the cli is not: it links in cli.order.
KIT_ORDER := $(CURDIR)/kit.order
CLI_KIT_ORDER_SRC := $(if $(wildcard $(KIT_ORDER)),$(KIT_ORDER),$(CLI_ORDER))
# https://github.com/cx-home/cx-private/issues/2052: the kit's hot literals and data order. A built program reads few
# of its image's string literals at its start (fasta's: 963 of them, 38 KB of 312 KB — map keys hashed, builtin names
# compared) and touches few of its globals (2,054 of at most 4 KB each, 55 KB of 1.8 MB), and the linker lays each
# out where the kit's objects first name it: on 18 of the 20 pages of literals and 19 pages of __DATA (box-2 arm64,
# core e1a55a33; scripts/cli_order/strings_trace.c, data_trace.c). kit.strings.c and kit.data.order (written by
# `make kit-strings`) name them, first use first; the kit carries the first compiled (kit.strings.o: `cx build`
# hands it to the linker ahead of a built program's objects, and ld64 keeps a literal at its first object's place)
# and the second copied (data.order: `cx build` appends it to the order file it links with). Mach-O only, as
# kit.order; the kit is rebuilt when either changes.
KIT_STRINGS := $(CURDIR)/kit.strings.c
KIT_DATA_ORDER := $(CURDIR)/kit.data.order
CLI_KIT_STRINGS_SRC :=
CLI_KIT_DATA_SRC :=
ifeq ($(UNAME_S),Darwin)
CLI_KIT_STRINGS_SRC := $(wildcard $(KIT_STRINGS))
CLI_KIT_DATA_SRC := $(wildcard $(KIT_DATA_ORDER))
endif
CLI_KIT_LAYOUT_CFLAGS :=
ifeq ($(UNAME_S),Darwin)
ifneq ($(wildcard $(CLI_ORDER)),)
CLI_KIT_LAYOUT_CFLAGS := -falign-functions=64
endif
endif
CLI_KIT_BUILD_ID = $(CLI_BUILD_ID)|kit-closure-order
CLI_KIT_BUILD_ID_FIELDS := $(CLI_BUILD_ID_FIELDS)|kit-closure
.PHONY: cli-kit
cli-kit: re2-shim $(TARGET)
	@$(call UPTODATE_GUARD,$(CLI_KIT)/cx,$(CLI_KIT_BUILD_ID),rm -rf $(CLI_KIT) && mkdir -p $(CLI_KIT) && CX_KIT_DIR=$(abspath $(CLI_KIT)) $(V) $(VQUIET) -cc $(abspath tools/cc_kit.sh) $(CX_GC) $(CX_PROFILE_PLATFORM) $(CX_ENGINES) $(CX_DFLAGS) -d cx_no_embedded_sources -d cx_kit $(VERSION_DEFINES) -cflags "$(PROD_CFLAGS) $(CLI_KIT_CFLAGS) $(CLI_KIT_LAYOUT_CFLAGS)" -o $(CLI_KIT)/cx cmd/ $(DEPS_EXTRA_CMD_DIR) && $(STRIP) $(CLI_KIT)/cx && $(if $(CLI_KIT_LAYOUT_CFLAGS),cp $(CLI_KIT_ORDER_SRC) $(CLI_KIT)/cli.order,true) && $(if $(CLI_KIT_STRINGS_SRC),cc -O2 -c $(CLI_KIT_STRINGS_SRC) -o $(CLI_KIT)/kit.strings.o,true) && $(if $(CLI_KIT_DATA_SRC),cp $(CLI_KIT_DATA_SRC) $(CLI_KIT)/data.order,true),$(CLI_KIT_BUILD_ID_FIELDS),$(CLI_INPUT_DIRS) $(notdir $(wildcard $(KIT_ORDER))) $(notdir $(CLI_KIT_STRINGS_SRC)) $(notdir $(CLI_KIT_DATA_SRC)))
	@printf '%s\n' '$(strip $(CX_ENGINES) $(CX_DFLAGS))' > $(CLI_KIT)/kit.dflags
	@# the kit carries V's tcc (cx-private#2050): a cx deployed beside its kit compiles its hot functions with it
	@$(if $(CX_TCC_KIT),mkdir -p $(CLI_KIT)/tcc/lib && cp -f $(CX_TCC_KIT)/tcc.exe $(CLI_KIT)/tcc/ && cp -f $(CX_TCC_KIT)/lib/libtcc1.a $(CLI_KIT)/tcc/lib/ && cp -Rf $(CX_TCC_KIT)/lib/include $(CLI_KIT)/tcc/lib/ && cp -Rf $(CX_TCC_KIT)/include $(CLI_KIT)/tcc/,true)
	@test -s $(CLI_KIT)/libcx-cli.a && test -s $(CLI_KIT)/link.args && test -s $(CLI_KIT)/cx && echo "cli-kit: $(abspath $(CLI_KIT))"

# CLI binary — unoptimised dev build (faster compile, debuggable, unstripped)
#
# It writes $(CLI_DEV), NOT $(CLI) (#1312). Two recipes producing two different
# artifacts get two paths — the rule `lib` / `lib-dev` has always followed.
#
# It used to write $(CLI), and paid for that by deleting $(CLI).buildid so the
# guard could not vouch for an artifact it had not built (#1056). That was a
# correct fix for a sequential tree and the wrong shape for a parallel one:
# `make test` fans out nine `build-vcx-dev` steps and ~thirty `build-vcx` steps
# into ONE -j storm, and both prerequisites write $(TARGET)/cx. Whichever ran
# second replaced the binary its siblings were mid-exec on, and the missing
# stamp made every later prod `build-vcx` relink inside the storm on top of
# that. The observable shape was a step going red with EMPTY output, a missing
# binary, or an arbitrary doc block — never in the step that caused it. Three
# recorded instances (#1312, #1309 run 2), each costing a full re-run to
# disprove. Separate paths remove the shared mutable artifact, so neither
# recipe can invalidate the other and the stamp now means what it says.
#
# Cost: dev and prod builds no longer evict each other, so a tree that runs
# both carries two binaries. That is the honest price of two artifacts.
#
# ATOMIC (FLAKE-1, 2026-10-12): the link writes a side file and renames it over
# $(CLI_DEV), so the path always names a whole binary — the old one until the
# rename, the new one after. A link straight to $(CLI_DEV) left it absent for
# the length of the link (the linker replaces the file), and a second
# `build-vcx-dev` in the same tree while a suite ran read as `cx-dev: No such
# file or directory` (exit 127) in whichever test exec'd it then: cli_umbrella's
# `cx scaffold data` in a landing gate, 2026-10-12 11:17Z, cx-dev present again
# when looked at. A process already running the old binary keeps its inode.
#
# GUARDED (https://github.com/cx-home/cx-private/issues/2165, at lib-dev above): the same
# UPTODATE_GUARD as `cli`, under the dev build's own identity.
CLI_DEV_BUILD_ID = $(V)|$(CX_GC)|$(CX_PROFILE_PLATFORM)|$(CX_ENGINES)|$(CX_DFLAGS)|$(CX_VERSION)|$(CX_COMMIT)|$(CX_CORE_COMMIT)|$(CX_RELEASE)|$(CX_GC_NAME)|$(CX_VFORK)|$(CX_VSTAMP_SRC)|$(CX_VSTAMP_BIN)|$(CX_PRIMER_HASH)|$(CLI_SRC_HASH)|cli-dev
CLI_DEV_BUILD_ID_FIELDS := V|CX_GC|CX_PROFILE_PLATFORM|CX_ENGINES|CX_DFLAGS|CX_VERSION|CX_COMMIT|CX_CORE_COMMIT|CX_RELEASE|CX_GC_NAME|CX_VFORK|CX_VSTAMP_SRC|CX_VSTAMP_BIN|CX_PRIMER_HASH|CX_SRC_HASH|kind
cli-dev: re2-shim $(TARGET)
	@$(call UPTODATE_GUARD,$(CLI_DEV),$(CLI_DEV_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PROFILE_PLATFORM) $(CX_ENGINES) $(VERSION_DEFINES) $(CX_DFLAGS) -o $(CLI_DEV).tmp-$$$$ cmd/ $(DEPS_EXTRA_CMD_DIR) && $(PORTABLE) $(CLI_DEV).tmp-$$$$ && mv -f $(CLI_DEV).tmp-$$$$ $(CLI_DEV) || { rm -f $(CLI_DEV).tmp-$$$$; false; },$(CLI_DEV_BUILD_ID_FIELDS),$(CLI_INPUT_DIRS))

# ── §4 profile binaries + embed library (I4, #651/#516) ──────────────────────
# One binary NAME (cx), profile-decided surface, each under
# target/profiles/<name>/ (the I2 cli-data precedent). The cli profile =
# cmd/ without the platform gate (Rings 0–1, all local-effect packs + http
# client; daemon verb words refuse by name). The embed profile additionally
# passes CX_PACKS_OFF, so the evaluator carries no local-effect packs — and
# ships with the embed-shape libcx: the spec §5 Rings-0–1 library artifact
# (built over code/, same declared cx_*/cx_code_* ABI families; the DEFAULT
# libcx keeps the full 0–2 surface until I5 stream 4 — ledger R1).
CLI_CLI   := $(TARGET)/profiles/cli/cx
CLI_EMBED := $(TARGET)/profiles/embed/cx
LIB_EMBED := $(TARGET)/profiles/embed/$(LIB_NAME)

# #1449 — the same relink guard the data-profile pair above carries; the
# argument is at LIB_CORE_BUILD_ID.
CLI_CLI_BUILD_ID   = $(call PROFILE_CLI_BUILD_ID,,cli-cli-dev)
CLI_EMBED_BUILD_ID = $(call PROFILE_CLI_BUILD_ID,$(CX_PACKS_OFF),cli-embed-dev)
LIB_EMBED_BUILD_ID = $(call PROFILE_LIB_BUILD_ID,$(CX_PACKS_OFF) exports=cx_*+vgc_*,lib-embed-dev)

.PHONY: cli-cli cli-cli-dev cli-embed cli-embed-dev lib-embed lib-embed-dev \
	build-profiles build-profiles-dev

cli-cli: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/cli
	@rm -f $(CLI_CLI).buildid $(CLI_CLI).writer
	$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_DFLAGS) $(VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" -o $(CLI_CLI) cmd/ $(DEPS_EXTRA_CMD_DIR)
	@$(PORTABLE) $(CLI_CLI)
	$(STRIP) $(CLI_CLI)

cli-cli-dev: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/cli
	@$(call UPTODATE_GUARD,$(CLI_CLI),$(CLI_CLI_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_DFLAGS) $(VERSION_DEFINES) -o $(CLI_CLI) cmd/,$(PROFILE_CLI_BUILD_ID_FIELDS),$(BUILD_INPUT_DIRS),$(CLI_CLI))
	@$(PORTABLE) $(CLI_CLI)

cli-embed: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/embed
	@rm -f $(CLI_EMBED).buildid $(CLI_EMBED).writer
	$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PACKS_OFF) $(CX_DFLAGS) $(VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" -o $(CLI_EMBED) cmd/ $(DEPS_EXTRA_CMD_DIR)
	@$(PORTABLE) $(CLI_EMBED)
	$(STRIP) $(CLI_EMBED)

cli-embed-dev: re2-shim $(TARGET)
	mkdir -p $(TARGET)/profiles/embed
	@$(call UPTODATE_GUARD,$(CLI_EMBED),$(CLI_EMBED_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PACKS_OFF) $(CX_DFLAGS) $(VERSION_DEFINES) -o $(CLI_EMBED) cmd/,$(PROFILE_CLI_BUILD_ID_FIELDS),$(BUILD_INPUT_DIRS),$(CLI_EMBED))
	@$(PORTABLE) $(CLI_EMBED)

lib-embed: re2-shim $(TARGET) lib-exports-glob
	mkdir -p $(TARGET)/profiles/embed
	@rm -f $(LIB_EMBED).buildid $(LIB_EMBED).writer
	$(V) $(VQUIET) $(PROD_FLAGS) $(CX_GC) $(CX_PACKS_OFF) $(CX_DFLAGS) $(LIB_VERSION_DEFINES) -cflags "$(PROD_CFLAGS)" $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_EMBED) code/
	@$(PORTABLE) $(LIB_EMBED)
	$(STRIP) $(LIB_EMBED)

lib-embed-dev: re2-shim $(TARGET) lib-exports-glob
	mkdir -p $(TARGET)/profiles/embed
	@$(call UPTODATE_GUARD,$(LIB_EMBED),$(LIB_EMBED_BUILD_ID),$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PACKS_OFF) $(CX_DFLAGS) $(LIB_VERSION_DEFINES) $(LIB_GLOB_LDFLAGS) -shared -o $(LIB_EMBED) code/,$(PROFILE_LIB_BUILD_ID_FIELDS),$(BUILD_INPUT_DIRS),$(LIB_EMBED))
	@$(PORTABLE) $(LIB_EMBED)

# The full §4 matrix: data (I2) + embed + cli profiles; the platform profile
# is the default `build` (target/cx + target/libcx.*).
build-profiles: build-data cli-embed lib-embed cli-cli
build-profiles-dev: build-data-dev cli-embed-dev lib-embed-dev cli-cli-dev

# ── I4 profile corpus gate (spec §4/§7 exit clause) ──────────────────────────
# Runs tests/runners/profile_gate/profile_gate.v at BOTH profile engine
# compositions: bare = cli (Rings 0–1, all packs — every ring≤1 eval fixture
# must grade identically to the platform battery, proving the ring tags
# against the artifact frontier); CX_PACKS_OFF = embed (pack suites +
# `packs=`-tagged cases out, per-pack + ring-2 refusal probes in). Each run
# also probes the profile BINARY (profile line, daemon verb-word refusals,
# pure eval) — the data profile's corpus clause is the I2 extraction gate.
.PHONY: test-profile-gate
# Built with explicit -o into target/ (NOT `v run`): `v run` leaves the
# compiled executable next to the source, where an interrupted run strands
# it for the text-scanning gates to trip over (R3.11 wave-run finding).
#
# The two GRADINGS run CONCURRENTLY (#1449, RULED: 1449-a). They contend on
# nothing but CPU: each loads the corpus read-only, each writes only under its
# OWN temp root, and each already prints its own `profile_gate[<c>] OK — …`
# census line. Measured before this change, on the post-merge run on
# 44f328b0e: the matrix builds + cli + embed, all serial, were an 18.5-minute
# tail on every run — 40% of a 45-minute run — of which the two gradings are
# the bulk and run one after the other for no reason.
#
# What is NOT changed: the step still runs in the SERIAL TAIL of `make test`,
# after the -j block has drained, because the quiet context is what keeps a
# load-induced binary probe from failing the step (the argument at the root
# Makefile's `test` recipe). Two processes on an otherwise idle box is not the
# -j12 storm that argument is about. Nothing moves in what is graded, what is
# skipped, or the binary-probe semantics.
#
# TMPDIR per composition: the runner reaches scratch space through
# os.temp_dir() — the binary lane's per-case root, and every
# `[$$io:temp-dir "name"]` the IN-PROCESS lane evaluates, which is a FIXED
# name under that root. Sequentially that was safe; concurrently two processes
# sharing one temp root would write the same path. A private root per
# composition removes the class by construction rather than by argument, and
# it changes no path a fixture can observe.
#
# OUTPUT per composition: each grading's stdout+stderr is buffered to its own
# file and replayed in a fixed order (cli, then embed), so the log reads as two
# contiguous blocks exactly as it did when they ran one after the other — the
# census lines keep their shape byte for byte. `tail -f` on
# target/profile_gate_out/<c>.log follows a run live.
#
# BOTH exit codes are honored: the step fails if either composition fails, and
# says which, after both have been replayed — never on the first failure alone,
# which would hide the other composition's verdict.
#
# SHARDS per composition (#1590). Each grading is K PROCESSES over the corpus
# walk (tests/runners/profile_gate/profile_gate.v, "PROCESS SHARDING"), merged
# back into walk order by a parent that prints the one census line — the same
# shape as the extraction gate's CLI lane (VC-32). Measured on box-2's baseline
# union: the unselected step was a 119-minute serial tail, 113 of them the
# connector corpus at ~2 s a case on one core. K defaults to HALF the core count
# because the two compositions grade side by side and each shard drives a
# child process of its own: two graders x K shards x 2 processes fills the box
# exactly once. `PROFILE_GATE_JOBS=N` caps it; `PROFILE_GATE_JOBS=1` is the
# serial walk, for a box sharing its cores with a load-sensitive run (INT-8).
# The verdict does not depend on K: every shard takes every skip decision, the
# parent refuses shards that disagree on the skipped count, and the failure
# list and census are byte-identical to the serial walk's (proven by the
# red-proof rows in _gate_evidence/pipeline_1590/RESULTS.md).
PROFILE_GATE_JOBS ?= $(shell n=$$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 8); h=$$((n / 2)); [ $$h -ge 1 ] && echo $$h || echo 1)
PROFILE_GATE_FILES ?=
test-profile-gate: build-profiles-dev
	$(V) $(VQUIET) -cc cc $(CX_GC) -o target/profile_gate_cli tests/runners/profile_gate/
	$(V) $(VQUIET) -cc cc $(CX_GC) $(CX_PACKS_OFF) -o target/profile_gate_embed tests/runners/profile_gate/
	@out=target/profile_gate_out; rm -rf $$out; mkdir -p $$out; \
	tcli=$$(mktemp -d); temb=$$(mktemp -d); \
	TMPDIR=$$tcli target/profile_gate_cli --bin=target/profiles/cli/cx --files="$(PROFILE_GATE_FILES)" --jobs=$(PROFILE_GATE_JOBS) > $$out/cli.log 2>&1 & pcli=$$!; \
	TMPDIR=$$temb target/profile_gate_embed --bin=target/profiles/embed/cx --files="$(PROFILE_GATE_FILES)" --jobs=$(PROFILE_GATE_JOBS) > $$out/embed.log 2>&1 & pemb=$$!; \
	trap 'kill $$pcli $$pemb 2>/dev/null; rm -rf $$tcli $$temb; exit 130' INT TERM; \
	rcli=0; wait $$pcli || rcli=$$?; \
	remb=0; wait $$pemb || remb=$$?; \
	rm -rf $$tcli $$temb; \
	cat $$out/cli.log; \
	cat $$out/embed.log; \
	if [ $$rcli -ne 0 ] || [ $$remb -ne 0 ]; then \
	  echo "test-profile-gate FAILED — profile_gate[cli] exit $$rcli, profile_gate[embed] exit $$remb (each composition's full output is above, and in $$out/)"; \
	  exit 1; \
	fi
	@# Eager gate (#378 REVIEW-378 R4): every listed module loads with every
	@# lazy lever off (all defs built at load) and with the defaults, per profile.
	bash tests/runners/eager_gate/eager_gate.sh target/profiles/cli/cx target/profiles/embed/cx

# ── Conformance ───────────────────────────────────────────────────────────────

conform: conform-core conform-ext conform-xml conform-md conform-ns conform-table conform-table-transparency conform-identity conform-identity-hash conform-ast-bin conform-operator-heads conform-atoms conform-delimited conform-yaml conform-conversions conform-data-bin-chunked conform-data-bin-compress conform-data-bin-schema conform-data-bin-arrow conform-schema-validate conform-diff conform-lint conform-include conform-streaming-write conform-lockfile conform-fmt

# fmt.cxd (G6, I3): byte-pinned `cx fmt` output + the formatting.md §1
# purity invariant + §7 idempotence, enforced mechanically per case by
# the runner (see tests/runners/fmt/fmt_conform.v).
conform-fmt:
	@echo "── fmt.cxd ───────────────────────────────────────────────────────────"
	$(V) run tests/runners/fmt/fmt_conform.v $(CONFORMANCE_FMT)

conform-lockfile:
	@echo "── lockfile.cxd ──────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_LOCKFILE)

conform-streaming-write:
	@echo "── streaming_write.cxd ───────────────────────────────────────────────"
	$(V) run tests/runners/streaming_write/streaming_write_run.v $(CONFORMANCE_STREAMING_WRITE)

conform-include:
	@echo "── include.cxd ───────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_INCLUDE)

conform-core:
	@echo "── core.txt ──────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_CORE)

conform-ext:
	@echo "── extended.txt ──────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_EXT)

conform-xml:
	@echo "── xml.txt ───────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_XML)

conform-md:
	@echo "── md.txt ────────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_MD)

conform-ns:
	@echo "── namespaces.txt ────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_NS)

# (conform-ns-cxpath RETIRED at the #795 batch, 2026-08-15: its three test
# files were consolidated by #700 and then deliberately deleted with the
# placeholder CxNode axis engine at the #805 retirement sweep (b78a3b4c);
# the live cxpath coverage is the code.cxd eval corpus + the #809 kind-test
# work. The target had been failing silently-unrun since then — found when
# the full `conform` aggregate was wired into test-vcx.)

conform-table:
	@echo "── table.txt ─────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_TABLE)

conform-table-transparency:
	@echo "── table_transparency.cxd (§9 pair family, lanes a/b/c) ──────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_TABLE_TRANSPARENCY)

conform-identity:
	@echo "── identity.txt ──────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_IDENTITY)

conform-identity-hash:
	@echo "── identity_hash.cxd ─────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_IDENTITY_HASH)

conform-ast-bin:
	@echo "── ast_bin.cxd ───────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_AST_BIN)

conform-operator-heads:
	@echo "── operator_heads.cxd ────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_OPERATOR_HEADS)

# v0.8.0: atom scalar kind suite.
conform-atoms:
	@echo "── atoms.txt ─────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_ATOMS)

conform-delimited:
	@echo "── delimited.txt ─────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_DELIMITED)

conform-yaml:
	@echo "── yaml.cxd ──────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_YAML)

conform-conversions:
	@echo "── conversions.cxd ───────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_CONVERSIONS)

conform-data-bin-chunked:
	@echo "── data_bin_chunked.txt ──────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_DATA_BIN_CHUNKED)

# Runs under the shipped default `-gc e`/vgc. cmp-005-fd-streaming-write-bounded-memory
# asserts the fd-streaming write path keeps RSS O(1) in the number of row-groups:
# the #71 adaptive pacer bounds the loop's transients on its own trigger (no
# call-site gc_collect crutch — retired), and the runner's explicit gc_collect()
# before each RSS snapshot returns the collector's reuse pool to the OS (#52),
# so the snapshots measure retention, not the pacer's committed working set.
# The other cases here are encoding-correctness (GC-agnostic).
conform-data-bin-compress:
	@echo "── data_bin_compression.txt ──────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_DATA_BIN_COMPRESS)

conform-data-bin-schema:
	@echo "── data_bin_schema_driven.txt ────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_DATA_BIN_SCHEMA)

conform-data-bin-arrow:
	@echo "── data_bin_arrow.txt (+ §9 pair-family lane d) ──────────────────────"
	$(V) -enable-globals run tests/runners/conformance/data_bin_arrow_run.v $(CONFORMANCE_DATA_BIN_ARROW) $(CONFORMANCE_TABLE_TRANSPARENCY)

conform-schema-validate:
	@echo "── schema_validate.txt ───────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v $(CONFORMANCE_SCHEMA_VALIDATE)

conform-diff:
	@echo "── diff.txt ──────────────────────────────────────────────────────────"
	$(V) run tests/runners/diff_lint/diff_lint_conform.v diff $(CONFORMANCE_DIFF)

conform-lint:
	@echo "── lint.txt ──────────────────────────────────────────────────────────"
	$(V) run tests/runners/diff_lint/diff_lint_conform.v lint $(CONFORMANCE_LINT)

conform-all:
	@echo "── all suites ────────────────────────────────────────────────────────"
	$(V) run tests/runners/conformance/conformance_run.v

# ── Clean ─────────────────────────────────────────────────────────────────────

clean:
	rm -rf $(TARGET)
