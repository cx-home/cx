# cx-platform-db — the component gate.
#
# Copied from cx's tooling/repo-template/Makefile (RULED: RS-7, RS-12), filled
# for cx-platform-db: no .cx source of its own beside the tooling, one corpus
# file a released cx grades (conformance/platform/db.cxd) and two only the
# real-server step grades (see REAL), and the build carries the two engine
# flags below (see BUILD note).
#
#   make help        what each target does
#   make deps        fetch every pinned repository at its sha into deps/
#   make deps-check  every deps/<repo> is at its pinned sha — no network
#   make lint        cx lint every .cx and .cxd in the tree
#   make corpus      grade this repository's corpus          [see CORPUS below]
#   make build       the V build, reading deps/ through -path [V repositories]
#   make real         the real-server step: the whole corpus on sqlite, postgres
#                    and mysql, the servers in containers   [see REAL below]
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
# db.cxd's 34 cases need the ENGINES compiled into CX_BIN itself
# (-d cx_db_sqlite -d cx_db_redis, cx's own CX_ENGINES, Makefile:2501) or the
# corpus answers `no callable "sql-open"` — a red that looks like a defect and
# is a missing build flag on the *grader*, not on this repository.
#
# THE REAL-SERVER STEP (RULED: DBLANE-1, DBSRV-1). db.cxd grades sqlite; db_postgres.cxd and
# db_mysql.cxd grade the same cases on a real postgres and a real mysql, and
# db_redis.cxd the redis state code on a real redis (cx-platform-db#7), which
# only this step can give them: tooling/db_real.cx starts the servers in
# containers (the runtime is devbox's colima and docker client; `devbox run
# containers` starts the VM), grades all three files with CX_BIN and removes
# the containers. CX_BIN must carry the postgres and mysql engines (built
# with -d cx_db_pg -d cx_db_mysql — cx's `make test-db-real-lanes` builds one);
# the step refuses with exit 2 when it does not, never a skip. The two server
# files are this step's alone: `make corpus` grades the files a released cx
# can grade by itself.
#
# THE FIXTURE (#6, DBSRV-1). `remove` used to run `docker rm -f` without
# `-v`: the forced removal left the image's anonymous data volume behind
# every time (`--rm` only reclaims it on the container's OWN exit), and 137
# of them filled colima's 20 GiB disk before a fresh server could even
# initialise. `make real` now runs `fixture-db-real-vol`
# (tooling/db_real_selftest.cx) first: it proves `docker volume ls -q` is
# unchanged by one real start+remove, and that a readiness failure whose
# container has already vanished is reported with the exit the daemon still
# has, never a bare "No such container".
#
# BUILD. The four driver files and db_state_code.v are here, but the DISPATCH
# REGISTRATION that makes them reachable (ring2_builtin_register(sql_stdlib_
# builtin, 'sql') et al.) is in vcx/platform/ring2_register.v, allocated to
# cx-platform-xap until RS-18's per-family register split
# (impl/cx-F-register-split, owner D20a) merges. Until then `make build` here
# builds a fragment: this repository's own five .v files plus whatever its
# pins put on -path, with no umbrella, no ring2_register.v and no cx-core-code
# entry point. It is expected to fail; the failure is recorded, not silenced.

CX_BIN    ?= $(shell command -v cx 2>/dev/null)
DEPS_SYNC ?= tooling/deps_sync.cx

# This repository's own sources and corpus. The $sql-*/$redis-* surface is
# builtins, so the only programs are the tooling: the pin transport and the real-server step.
CX_SOURCES := $(wildcard *.cx) $(wildcard stdlib/*.cx) $(wildcard scripts/*.cx) $(wildcard tooling/*.cx)
CX_DOCS    := $(wildcard conformance/**/*.cxd) $(wildcard conformance/*.cxd)
# The server files: graded by `make real` only, against the servers it starts.
SERVER_CORPUS := conformance/platform/db_postgres.cxd conformance/platform/db_mysql.cxd conformance/platform/db_redis.cxd
CORPUS     := $(filter-out $(SERVER_CORPUS),$(CX_DOCS))
REAL       := tooling/db_real.cx
FIXTURE    := tooling/db_real_selftest.cx

# The two engine flags this module's drivers are conditionally built under
# (cx's own CX_ENGINES, Makefile:2501).
DB_ENGINES := -d cx_db_sqlite -d cx_db_redis

.PHONY: help
help:
	@echo 'cx-platform-db — targets:'
	@echo '  make deps        fetch every pin into deps/'
	@echo '  make deps-check  every deps/<repo> is at its pinned sha (no network)'
	@echo '  make lint        cx lint every .cx / .cxd'
	@echo '  make corpus      grade $(CORPUS) with cx corpus (RS-16)'
	@echo '  make build       the V build [V repositories only]'
	@echo '  make fixture-db-real-vol  #6 fixture: no volume survives a start+remove,'
	@echo '                            the vanished-container message names the exit'
	@echo '  make real        the fixture, then the whole corpus on sqlite, postgres and'
	@echo '                   mysql (real servers, containers)'
	@echo '  make check       all of the above'
	@echo '  CX_BIN=<path>    the cx to run (default: the one on PATH)'

.PHONY: cx-present
cx-present:
	@test -n '$(CX_BIN)' || { echo 'cx-platform-db: no cx on PATH and no CX_BIN= given — install a cx release first' >&2; exit 2; }
	@test -x '$(CX_BIN)' || { echo 'cx-platform-db: CX_BIN=$(CX_BIN) is not executable' >&2; exit 2; }
	@echo "cx-platform-db: using $(CX_BIN) ($$('$(CX_BIN)' --version | head -1))"

# ── the pins ────────────────────────────────────────────────────────────────

.PHONY: deps
deps: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC)

.PHONY: deps-check
deps-check: cx-present
	@'$(CX_BIN)' --allow-all $(DEPS_SYNC) --check

# The V search path this repository's pins produce: `@vlib|@vmodules` plus one
# deps/<repo> per V repository pinned. Derived from deps.cxd rather than
# written twice, so a pin that lands is on the build's path the same minute.
V_PATH = $(shell '$(CX_BIN)' --allow-all $(DEPS_SYNC) --vpath)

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

# ── the build [V repositories only — delete in a package repository] ────────
#
# deps-check first and always: a build against a drifted checkout is a build of
# something nobody pinned.

.PHONY: build
build: deps-check
	@v -path '$(V_PATH)' $(DB_ENGINES) build vcx/

# ── the real-server step ────────────────────────────────────────────────────
#
# The servers come up and go away inside this step; the VM they run in is
# devbox's (`devbox run containers`), and this step starts it itself when it is
# not running.
#
# FIXTURE FIRST (#6, DBSRV-1): `fixture-db-real-vol` proves, against the same
# real VM, that one start+remove of a server container leaves `docker volume
# ls -q` unchanged (`remove` used to run `docker rm -f` without `-v`, which
# left the image's anonymous data volume behind every time — 137 of them
# filled colima's 20 GiB disk) and that a readiness failure whose container
# has already vanished names the exit, never a bare "No such container". It
# runs before the real driver on every `make real`/`make check` — it needs no
# CX_BIN with the postgres/mysql engines, only a plain cx and the VM.
#
# THE CONTEXT (#13). The fixture also proves a run leaves the box's docker context and the VM as
# it found them (check 4: `colima start` activates its own context unless told not to). It runs
# with DOCKER_CONFIG naming a scratch copy of ~/.docker (config.json and contexts/, made here and
# removed after), so a red never switches the box's own context; DOCKER_HOST (devbox) still names the
# VM's socket, so every docker call reaches the VM as before.

.PHONY: fixture-db-real-vol
fixture-db-real-vol: cx-present
	@d=$$(mktemp -d) && mkdir -p $$d/docker && \
	  { test ! -f $$HOME/.docker/config.json || cp $$HOME/.docker/config.json $$d/docker/; } && \
	  { test ! -d $$HOME/.docker/contexts || cp -R $$HOME/.docker/contexts $$d/docker/; } && \
	  DOCKER_CONFIG=$$d/docker '$(CX_BIN)' --allow-all $(FIXTURE); rc=$$?; rm -rf $$d; exit $$rc

.PHONY: real
real: cx-present fixture-db-real-vol
	@'$(CX_BIN)' --allow-all tooling/sqlite_busy_check.cx
	@CX_BIN='$(CX_BIN)' '$(CX_BIN)' --allow-all $(REAL)

.PHONY: check
check: deps-check lint corpus real

# ── the real-server binary ──────────────────────────────────────────────────
#
# `make real` grades with CX_BIN, and a cx that carries the postgres and mysql
# engines is a FRONT DOOR's build, not this repository's (`make build` builds a
# fragment — see BUILD). The gate builds one through the front door this
# repository pins (deps.cxd's cx-private row) — the question a pin bump in the
# front door would ask of this commit: its db pin moved to the commit under
# test (one line of deps/cx-private/deps.cxd, the text edit bump-pins.yml makes),
# an origin its own deps-sync derives its pins' URLs from (this repository's,
# last segment cx-private — `make deps` fetches it with none), its V and re2
# submodules fetched and V built, its pins synced, and its own
# `make db-lane-cx`, all in the front door's devbox. The binary it answers is
# REAL_CX; the gate then runs `make real CX_BIN=$(REAL_CX)`.
FRONT_DOOR := deps/cx-private
REAL_CX    := $(CURDIR)/$(FRONT_DOOR)/deps/cx-core-code/vcx/target/cx-db-lane

.PHONY: real-cx
real-cx: deps-check
	@sha=$$(git rev-parse HEAD) && \
	  sed -i.bak -E "s#(\[dep repo=cx-platform-db sha=)[0-9a-f]{40}#\1$$sha#" $(FRONT_DOOR)/deps.cxd && \
	  rm -f $(FRONT_DOOR)/deps.cxd.bak && \
	  grep -q "repo=cx-platform-db sha=$$sha" $(FRONT_DOOR)/deps.cxd || { \
	    echo "cx-platform-db: $(FRONT_DOOR)/deps.cxd has no cx-platform-db row to move to $$sha" >&2; exit 2; }
	@git -C $(FRONT_DOOR) remote get-url origin >/dev/null 2>&1 || \
	  git -C $(FRONT_DOOR) remote add origin "$$(git remote get-url origin | sed -E 's#[^/]+$$#cx-private#')"
	@git -C $(FRONT_DOOR) submodule update --init --depth 1 third_party/v third_party/re2
	@cd $(FRONT_DOOR) && devbox run -- make -C third_party/v
	@cd $(FRONT_DOOR) && devbox run -- make deps-sync CX_BIN='$(CX_BIN)'
	@cd $(FRONT_DOOR) && devbox run -- make db-lane-cx
	@test -x '$(REAL_CX)' && echo "cx-platform-db: the real-server binary is $(REAL_CX) ($$('$(REAL_CX)' --version | grep engines))"

# ── check C of cx-private#2126: the cost shapes ─────────────────────────────
# cx-tooling's tooling/cost_shapes.cx reads this repository's cx code for the cost shapes a text
# scan can find (R1-R6, R8: a [$tail] walk, a splice build, an accumulator copied a call, a
# character a call, a durable verb in a loop, a value rendered and parsed again) and refuses an
# instance perf/cost-shapes-allow.cxd does not list. The list may only shrink: a fix lowers or
# removes its row in the same merge. The tool is deps/cx-tooling's when pinned, else the sibling
# checkout's (cx-private's deps/), else COST_SHAPES=<path>; no tool refuses (exit 2), never skips.
# make cost-shapes BASE=<rev> reads only the .cx files changed since <rev> (what a merge brings);
# without BASE it reads every file of the repository.
COST_SHAPES ?= $(firstword $(wildcard deps/cx-tooling/tooling/cost_shapes.cx ../cx-tooling/tooling/cost_shapes.cx))

.PHONY: cost-shapes
cost-shapes: cx-present
	@test -n '$(COST_SHAPES)' || { echo 'cost-shapes: no tooling/cost_shapes.cx (deps/cx-tooling or ../cx-tooling) — give COST_SHAPES=<path>' >&2; exit 2; }
	@if [ -n '$(BASE)' ]; then \
	  files=$$(git diff --name-only --diff-filter=d '$(BASE)'...HEAD -- '*.cx'); \
	  if [ -z "$$files" ]; then echo 'cost-shapes: no .cx file changed since $(BASE)'; exit 0; fi; \
	  '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd --scope $$files; \
	else '$(CX_BIN)' --allow-read '$(COST_SHAPES)' --allow perf/cost-shapes-allow.cxd .; fi

# ── check B of cx-private#2126: the budget rows ─────────────────────────────
# cx-tooling's tooling/budget_check.cx runs each row of perf/budget.cxd in a child cx as
# [$perf:count BODY] (the verb on a fixed input, warmed, counted) and fails a row whose steps,
# bytes, flushes or refusals read above the row by more than their band (steps, flushes, refusals
# 5 %; bytes 1 %: OVER), or below it by more (LOWER: the row is lowered in the same merge).
# make budget BUDGET_WRITE=1 lowers a LOWER row and records a row with no counts; it never raises
# one. The tool comes from deps/cx-tooling or the sibling checkout, else BUDGET_CHECK=<path>.
BUDGET_CHECK ?= $(firstword $(wildcard deps/cx-tooling/tooling/budget_check.cx ../cx-tooling/tooling/budget_check.cx))

.PHONY: budget
budget: cx-present
	@test -n '$(BUDGET_CHECK)' || { echo 'budget: no tooling/budget_check.cx (deps/cx-tooling or ../cx-tooling) — give BUDGET_CHECK=<path>' >&2; exit 2; }
	@'$(CX_BIN)' --allow-read --allow-subprocess --allow-env $(if $(BUDGET_WRITE),--allow-write) '$(BUDGET_CHECK)' --rows perf/budget.cxd $(if $(BUDGET_WRITE),--write)
