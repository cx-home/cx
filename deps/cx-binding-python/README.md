<p align="center"><img src="docs/cx-logo.png" width="96" alt="cx"></p>

# cx-binding-python

> GitHub's language bar cannot count cx yet: Linguist, which computes it, has no entry for
> `.cx`, `.cxd` or `.cxs`. Measured by cx-tracker's `tools/lang_stats.cx`, cx is **8.5%** of
> this repository's counted source (2026-10-21; vendored and generated files excluded). Every
> repository's numbers: [cx-tracker's Languages table](https://github.com/cx-home/cx-tracker#languages).

the python binding of cx over the C ABI (RULED: RS-3, RS-7)

Ships `cxlib` to PyPI. This repository holds no `.cx`/`.cxd` files of its own
(`module=none` in [`deps.cxd`](deps.cxd)) — it pins `cx-core-code` for the C ABI
vectors and the V core it builds `libcx` from.

## Building it

```
make deps        # fetch the pinned repositories at their shas into deps/
make check       # the gate: deps-check (lint/corpus/build: see REPORT-REPO.md)
```

`make` needs a released `cx` on `PATH` (or `CX_BIN=`). Building `libcx` and
running this binding's own test suite against it is not yet wired here — see
`REPORT-REPO.md`'s flag.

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

## Where the rest of it is

| What | Where |
|---|---|
| the front door: the four `cx` builds, the release, the installer, the site | `cx` |
| the union across every repository, on pin advance | `cx` (it is on nobody's path) |
| cross-cutting decisions | `cx-decisions` |
| the path→repository allocation and the module registry | `cx-registry` |
| issues about this repository | here |
| release epics | `cx` |

## Contributing

[`CONTRIBUTING.md`](CONTRIBUTING.md).
