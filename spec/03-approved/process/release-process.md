# CX Release & Publish Process

**Status:** Current.

This document specifies how a CX release is cut and published. It is a
**process/governance** specification. The release **gate** is normative in
[`core/code.md §11.6/§11.7`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/core/code.md); the **versioning**
axes are normative in [`process/governance.md §9`](governance.md);
this document is the authoritative end-to-end *procedure* that ties them together.

---

## 1 — One command

A release is cut with a single command from a clean `release/X.Y.0` (#666:
the version bump becomes the branch's final commit and the tag lands on that
bump commit, so the branch tip, the tag, the VERSION file, and the artifact
all name **one commit**; the flow merges to `main` itself, which then
contains the tag as the merge's second parent — `vX.Y.Z` patch releases cut
from the same `release/X.Y.0` branch):

```sh
make release-flow TAG=vX.Y.Z MODE=dry   # preview every step, zero writes
make release-flow TAG=vX.Y.Z            # cut + publish
```

`make release-flow` runs `flows/release.flow.cx`, the flow document that
replaced `scripts/release.sh` (RULED: RFLOW-1 L103). The procedure is
**sound** (gate-first, fail-fast) and **resilient**: pre-flight checks every
prerequisite before any irreversible step; `MODE=dry` previews the whole flow;
`PUBLISH=no` stops after the GitHub release; and the local phases before the
push are undone in reverse when a later one refuses. It **composes** the
existing building blocks rather than duplicating them.

## 2 — Phases

| # | Phase | What it does | Building block |
|---|---|---|---|
| 0 | Pre-flight | on the line branch, clean tree, `RELEASE_NOTES_<tag>.md` present, tag free, **the pins in sync** (`make deps-check` — RS-7's "a release cut ships whatever is pinned", and a cut that ships a stale pin ships a binary nobody can rebuild), `devbox`/`gh` ready — else abort (no `cx-v` clone to check for since D81a: see §3) | `release.flow.cx` |
| 0a | Edit maps | zero `pending` rows across the store, and every `sequenced=` row names an issue still open in the release or a decision the store carries (RULED: 1329-a) — `make ledger-edit-map-check AT_CUT=1` refuses every `pending` row and lists every `sequenced=` one with its reason (RULED: EDMAP-1); the `sequenced=` half is verified by the integrator at the cut, not by the step (a step has no tracker) | `ledger-edit-map-check` + the integrator |
| 1 | Gate | `make test` (the full version-agnostic `TEST_TARGETS`) + `make verify-doc-links` — **MUST** be green or the release aborts (no bump, no tag, no publish) | `tag_release.cx` under `devbox` |
| 1b | Perf ratchet | `make perf-ratchet` — `bench-json` then `bench-compare STRICT=1` against the committed `bench/baseline.json`; any benchmark more than 10 % slower than the previous cut (or a `_mbps` throughput more than 10 % lower) **aborts the cut** like a red gate; on green the fresh `bench/current.json` becomes `bench/baseline.json` in the bump commit, so each cut re-pins the floor to its own measurement on the maintainer machine (#1249, RULED: 1249-Q1a) | `tag_release.cx` → `make perf-ratchet` |
| 2 | Bump | `VERSION` + all manifests stamped, `check-version-consistency` verified, **bump committed before the build** so the artifact's stamped commit is the tag commit; the built binary's self-reported version+commit are then asserted clean (`-dirty` marks any tree that doesn't reproduce its stamp — #666) | `bump_version.sh` / `tag_release.cx` |
| 3 | Build + package | `-prod` `cx`/`libcx`/`cx.h` for the maintainer platform → `cx-<tag>-<target>.tar.gz` + `cx-conformance-<tag>.zip` + `SHA256SUMS.txt`, and the four §4 profile tarballs, **each built from the pins**: `make deps-sync` fetches every `[dep]` row into `deps/`, and a module whose repository has left is embedded from that checkout, so the four builds are the pinned set and nothing else | `release.flow.cx` |
| 4 | Tag + merge + push | annotated tag **on the release branch's bump commit**, then the flow merges the branch to `main` (`--no-ff`) and pushes `main` + the branch + the tag together (#666) | `tag_release.cx` / `release.flow.cx` |
| 5 | GitHub release | `gh release create <tag>` with `RELEASE_NOTES_<tag>.md` and **every** artifact — the version-named tarballs, the conformance bundle, and the flat stable-named set the quickstart's `releases/latest/download/cx-<plat>.tar.gz` resolves to, with ONE `SHA256SUMS.txt` over both sets (the installer verifies against it) | `release.flow.cx` |
| 5b | Packages | the Python binding to PyPI and the CLI to the Homebrew tap, as ONE publish step (cx-private#1947): one `cxlib` platform wheel per release tarball (`py3-none-<platform>`, the tarball's own `libcx` inside, built by the pinned `cx-binding-python`'s `tooling/wheel.cx`, every tarball checked against `SHA256SUMS.txt` first) and the `cxlib` sdist (`tooling/sdist.cx`: the package source, no `libcx`) uploaded to PyPI (§2.1: the TestPyPI rehearsal, the exact commands and the clean-venv check), and `Formula/cx.rb` of `cx-home/homebrew-cx` rendered from the release's url + sha256 per platform and pushed (its `version` is the tag's own spelling without the `v`, what `cx --version` prints, so the formula's test holds; the PEP 440 spelling is PyPI's only — cx-private#2044). The tarballs are fetched from the public `cx-home/cx` release, which Homebrew downloads without credentials; a pre-release tag's release there is flagged pre-release, so `releases/latest` stays the last release. The credentials (`PYPI_TOKEN`, `HOMEBREW_TAP_TOKEN`) are read from the environment and never stored in any repository. Idempotent on re-run: a wheel PyPI holds with the same sha256 is skipped (other bytes under the same file name are refused — PyPI never takes a file twice), an identical formula is not committed. After the pivot, so a red leaves the flow `:incomplete`; `make publish-packages TAG=<tag> MODE=real` finishes it. `MODE=dry` builds and renders only | `make publish-packages` → `publish_packages.cx` |
| 6 | The org page | sync the organisation profile README (the `cx-v` mirror retired at the cut, RULED: D81a) | `make release-all` → `publish_org.cx` |

**The tap read-back (5b, cx-private#2044).** After the push, on an arm64 Mac:

```sh
brew tap cx-home/cx
brew install cx-home/cx/cx
cx --version              # first line: cx v<VERSION>, the release
brew test cx-home/cx/cx   # the formula's own test: the same match
```

The `cx` that brew installs links only `/usr/lib` and `/System` (`otool -L
$(brew --prefix)/bin/cx`; the publish step refuses any other path before it
pushes, cx-private#2043). On a shared build box, run `brew uninstall
cx-home/cx/cx && brew untap cx-home/cx && brew developer off` afterwards, so
no seat's `cx` on `PATH` changes (`brew test` turns developer mode on).

### 2.1 — Row 5b's PyPI half, step by step (cx-private#2043)

`cxlib` on PyPI is the release's own bytes: one platform wheel per release
tarball (`cxlib-<v>-py3-none-<platform>.whl`, that tarball's `libcx` inside, so
`pip install cxlib` needs nothing else on a platform the release ships) and one
sdist (`cxlib-<v>.tar.gz`, the package source without `libcx`, for a platform
with no wheel; `cxlib` then reads a `libcx` through `LIBCX_PATH`). `<v>` is the
tag's PEP 440 spelling: `vX.Y.Z` → `X.Y.Z`, `vX.Y.Z-pre.N` → `X.Y.ZrcN`.
`cxlib.version()` answers the release's version string, read from the `libcx`
inside the wheel. Both are built from the pinned `cx-binding-python` (its
`tooling/wheel.cx` and `tooling/sdist.cx`), byte-stable on a re-build.

The tokens are the owner's and live only in the environment of the shell that
runs the step — never in a file, a repository, a log or an argv (the publisher
sends a token only in the upload request's `Authorization` header):
`PYPI_TOKEN` (a pypi.org API token scoped to the `cxlib` project; for the very
first upload, before the project exists, an account-scoped token),
`TESTPYPI_TOKEN` (a test.pypi.org token), `HOMEBREW_TAP_TOKEN` (row 5b's tap half).

1. **Dry run** (no token; after row 5, the assets come from the GitHub release):
   `make publish-packages TAG=<tag>` builds the wheels and the sdist into
   `vcx/target/publish/` and prints one `pypi: would upload <file> sha256 <hex>`
   per file (or `already published (same sha256) — skipped`), and one
   `pypi: form metadata (PKG-INFO of cxlib-<v>.tar.gz): …` line naming the fields
   every upload carries — the sdist's own metadata (summary, requires_python, the
   description, …), from which PyPI builds the release page and the index's
   Requires-Python. A release binary that links a path outside `/usr/lib` and
   `/System` is refused here.
2. **TestPyPI rehearsal**: `make publish-packages TAG=<tag> INDEX=testpypi MODE=real`
   with `TESTPYPI_TOKEN` set — the same files to test.pypi.org, `testpypi: uploaded <file>`
   per file; the formula and mason are skipped (`brew: skipped`, `mason: skipped`),
   so this needs `TESTPYPI_TOKEN` alone. Then, in a clean venv:
   `python3 -m venv /tmp/cxlib-t && /tmp/cxlib-t/bin/pip install --index-url https://test.pypi.org/simple/ --pre cxlib==<v> && /tmp/cxlib-t/bin/python -c 'import cxlib; print(cxlib.version())'`
   prints the release's version string.
3. **The publish**: `make publish-packages TAG=<tag> MODE=real` with `PYPI_TOKEN`
   and `HOMEBREW_TAP_TOKEN` set (the release flow's `ci/release-packages` runs
   exactly this) — `pypi: uploaded <file>` per file, then the tap.
4. **The bar read** (cx-private#2043): on each release platform, a clean venv,
   `pip install cxlib` (add `--pre` for a `-pre.N` tag, which PyPI lists as a
   pre-release) and `python -c 'import cxlib; print(cxlib.version())'` prints
   the release's version string.

A re-run of 2 or 3 is safe: a file the index holds with the same sha256 is
skipped; one it holds with other bytes is refused (PyPI never takes a file name
twice — cut a new version). The step's self-test is `make publish-packages-selftest`
(cases A–U, no network; S is the sdist, T the TestPyPI run, U the form metadata).

The gate (phase 1) is the **single source of release confidence**: because
`release.flow.cx` refuses to proceed on a red gate, a published tag is gate-green by
construction (the `code.md §11.6` evidence contract).

## 3 — One repository, one release (RULED: RS-11)

There used to be an allowlist mirror: `cx-home/cx-private` was the source and
the public `cx-home/cx` was generated from it by `scripts/publish.sh`, a
default-deny copy of curated paths, with its own GitHub releases carrying the
flat stable-named assets. RS-11 retires it — *"Public or private is a setting
per repository. The allowlist mirror (`scripts/publish.sh`, `.publishignore*`,
the guard) retires with the split; `cx-private` becomes `cx` when it is no
longer private."*

So there is **one** repository and **one** release. Phase 5 attaches both asset
sets to it: the version-named tarballs and the conformance bundle from `dist/`,
and the flat stable-named set and the four profile tarballs from `dist/public/`
— a directory whose name says what those assets *are*, flat and stable, not
where they go. The site files the mirror used to install (`CNAME`, the
quickstart `install` script) live in `docs/`, the site root itself.

`cx-home/cx-v` retires at the cut (RULED: D81a). The V fork is
`cx-home/v`, branch `cx-patches-0.18`, pinned by every V repository's
`deps.cxd` `v-fork=` — one fork, one pin, no second copy to drift; its
distribution is [`v-dependency-management.md`](v-dependency-management.md)'s
subject. `cx-home/cx-v` is archived at the cut with a README pointing at
`cx-home/v` and takes no further pushes or tags.

## 3.1 — What a cut ships is what is pinned

RS-7: *"A release cut ships whatever is pinned."* `deps.cxd` names every
repository `cx` builds on at a sha; `make deps-sync` fetches each into `deps/`,
and a module whose repository has left this tree is embedded from that checkout
([`repository-dependency-pins.md`](repository-dependency-pins.md) §6); the four
§4 profile builds then read exactly that set. A stale pin or a drifted
`deps/` checkout **aborts the cut in phase 0** — it never warns, and it is
never resolved to "whatever is newest". What a release was built from is the
`deps.cxd` of its tag commit, and the conformance bundle carries that file.

## 4 — CI status and the automatic path

> **Releases are cut locally** (§1). CI-based release is currently **unavailable**:
> GitHub Actions cannot allocate runners for the `cx-home` org — every workflow
> fails at startup (no runner; an org billing/runner-allocation constraint, not a
> workflow defect). All workflows under `.github/workflows/` are therefore
> `workflow_dispatch`-only so they do not fail on every push.

The CI release path is **ready** for when runners return: `.github/workflows/release.yml`
builds the patched V fork + RE2 on hosted runners, derives per-tag notes, and
publishes — it only lacks its `push: tags: ['v*.*.*']` trigger (removed while
runners are unavailable). To re-enable fully automatic, tag-push releases **without
paying for hosted minutes**, register a **self-hosted runner** (any machine you
control; no GitHub-minutes cost), switch the workflows' `runs-on:` to
`self-hosted`, and re-add the removed `push`/`tags`/`schedule` triggers. Verify
with `gh workflow run release.yml -f tag=vX.Y.Z` before re-arming the trigger.

Until then, `make release-flow` is the complete release path — local, gate-first,
zero-cost.

## 5 — Versioning (cross-reference)

The repo-root `VERSION` file is the single source of truth (see
[`governance.md §9`](governance.md)); code derives it via
the `cx_version` build define, manifests + README badges are stamped by
`scripts/bump_version.cx`, and drift is a red build via `check-version-consistency`
(wired into `TEST_TARGETS`). Per-release detail lives in `CHANGELOG.md` +
`RELEASE_NOTES_v*.md`; the latter is the authoritative release surface and is
also the body of the GitHub release (phase 5).

## 6 — Companion documents

- [`core/code.md §11.3–§11.7`](https://github.com/cx-home/cx-core-code/blob/main/spec/03-approved/core/code.md) — the normative release gates + evidence/sign-off.
- [`process/governance.md §9`](governance.md) — the versioning axes.
- [`process/v-dependency-management.md`](v-dependency-management.md) — the patched-V fork the build depends on.
- `flows/release.flow.cx` — the executable procedure (§1/§2), its header the usage.
