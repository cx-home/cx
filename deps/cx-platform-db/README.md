<p align="center"><img src="docs/cx-logo.png" width="96" alt="cx"></p>

# cx-platform-db

> GitHub's language bar cannot count cx yet: Linguist, which computes it, has no entry for
> `.cx`, `.cxd` or `.cxs`. Measured by cx-tracker's `tools/lang_stats.cx`, cx is **56.1%** of
> this repository's counted source (2026-10-21; vendored and generated files excluded). Every
> repository's numbers: [cx-tracker's Languages table](https://github.com/cx-home/cx-tracker#languages).

External database access: the `$sql-*` and `$redis-*` builtin families, the
URL-scheme engine dispatch, and the four drivers behind their `-d cx_db_*`
build flags — sqlite in the default build, redis, postgres and mysql as packs.

Provides `$sql-open` / `$sql-exec` / `$sql-query` / `$sql-close` and
`$redis-open` / `$redis-cmd` / `$redis-close`. It provides **no module
namespace**: the surface is builtins, specified in
`spec/03-approved/core/db_access.md`. `registry/modules.cxd` names it through
three rows — `db` (kind=suite), `sql` and `redis` (kind=backend), all
`ns=none` — and there is no `sqlite`, `pg` or `mysql` row at all: those three
drivers are named only by their file suffix and their `-d cx_db_*` flag.
There is not one `.cx` file in this repository.

This is external database ACCESS, not the CX store. A cx store does not live on
`sqlite://`, `postgres://` or `mysql://` (cx-platform-store#144, the operator's
decisions of 2026-12-05): those URLs are this module's alone.

## Reference

platform group.

| Module | Reference |
|---|---|
| `db` | https://cxhome.org/lib-db.html |
| `redis` | https://cxhome.org/lib-redis.html |
| `sql` | https://cxhome.org/lib-sql.html |

The front door — builds, release, install, the site: https://cxhome.org

## Building it

```
make deps        # fetch every pinned repository at its sha into deps/
make check       # the gate: the pins, lint, the corpus, the build
```

`make` needs a released `cx` on `PATH` (or `CX_BIN=`) and the V fork at the
commit `deps.cxd`'s `v-fork` column names. **`CX_BIN` must point at a `cx`
built with `-d cx_db_sqlite -d cx_db_redis`**, or the corpus answers
`no callable "sql-open"` — a red that looks like a defect and is a missing
build flag (`cx`'s own Makefile, `CX_ENGINES`, records the same incident).

`make build` refuses today: `vcx/platform/ring2_register.v`, the only site
that registers the two builtin families in the capability mirror, is
allocated to `cx-platform-xap`. RS-18 (owner D20a) rules that registration
splits per family — `sql_register.v` comes here — but that split lands with
`impl/cx-F-register-split`, not merged as of this repository's cut. Until
then this repository is four driver bodies and a state-code table with
nothing that makes `[$sql-open]` resolve.

## The pins

This repository pins the releases it builds on in [`deps.cxd`](deps.cxd), one
row per pinned repository, each at a commit. `cx deps sync` (here:
`tooling/deps_sync.cx`) fetches each one at its sha into `deps/`, which is
ignored and never tracked.

**Consumers pull, producers never push** (RULED: RS-7). A pin moves in a pull
request *here*, opened by `.github/workflows/bump-pins.yml` when a repository
below releases. If the bump is red, the pull request stays open and the pins on
the default branch do not move; the repository that moved fixes what it broke
(RULED: RS-8). **No merge here waits on any other repository, and nothing waits
on `cx`.**

A stale pin — a sha the remote no longer has, or a `deps/` checkout that is not
at its sha — **fails**. It is never a warning.

`v-fork` is load-bearing here and not a formality: #1504 is an open bug
against the fork's own `DB.exec` (sqlite), which `sql_sqlite_d_cx_db_sqlite.v`
sits directly on top of.

## Where the rest of it is

| What | Where |
|---|---|
| the front door: the four `cx` builds, the release, the installer, the site | `cx` |
| the union across every repository, on pin advance | `cx` (it is on nobody's path) |
| `ring2_register.v` / the per-family register split (RS-18, D20a) | `cx-platform-xap`, until `impl/cx-F-register-split` merges |
| `platform_misc_umbrella_test.v`, db's 55 V assertions | `cx-platform-xap` |
| the `-d cx_db_*` flags on the command line (`vcx/cmd/main.v`) | `cx-core-code` |
| cross-cutting decisions | `cx-decisions` |
| the path→repository allocation and the module registry | `cx-registry` |
| issues about db access (#1494, #1504) | here |
| release epics | `cx` |

## Contributing

[`CONTRIBUTING.md`](CONTRIBUTING.md).
