<p align="center"><img src="docs/cx-logo.png" width="96" alt="cx"></p>

# cx-platform-mail

> GitHub's language bar cannot count cx yet: Linguist, which computes it, has no entry for
> `.cx`, `.cxd` or `.cxs`. Measured by cx-tracker's `tools/lang_stats.cx`, cx is **40.5%** of
> this repository's counted source (2026-10-21; vendored and generated files excluded). Every
> repository's numbers: [cx-tracker's Languages table](https://github.com/cx-home/cx-tracker#languages).

SMTP and IMAP, server and client cores, and the SASL mechanism registry and
framing codec the two protocols share.

Provides `cx-platform/smtp`, `cx-platform/imap`.

`cx-stdlib/sasl`, the mechanism registry both protocols use, is Ring 1 and
lives in cx-core-code — source, spec, corpus and V dispatch — since
cx-core-code#103 (D76c: the ring decides where a module's code lives).

This repository travels **whole**: `smtp` and `imap` each have a DECLARED
Ring-1 half in `modules.cxd`'s `half=` column (the pure codec and server
core, which decide MEANING and open nothing) alongside their wire half. Both
halves are here, in one V module — `vcx/mail/stdlib_{smtp,imap}{,_server}.v`
beside `vcx/mail/stdlib_{smtp,imap}_wire.v` — and this module's own `init()`
registers the pure dispatchers through `code`'s builtin-dispatch registry
(`register_stdlib_builtin`), so the core names no product (RULED: D71a,
RS-19, RS-18).

## Reference

platform group.

| Module | Reference |
|---|---|
| `imap` | https://cxhome.org/lib-imap.html |
| `sasl` | https://cxhome.org/lib-sasl.html |
| `smtp` | https://cxhome.org/lib-smtp.html |

The front door — builds, release, install, the site: https://cxhome.org

## Building it

```
make deps        # fetch every pinned repository at its sha into deps/
make check       # the gate: the pins, lint, the corpus, the build
```

`make` needs a released `cx` on `PATH` (or `CX_BIN=`). A V repository also
needs the V fork at the commit `deps.cxd`'s `v-fork` column names.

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
| the `net_*` helpers the wire halves reach the socket through | `cx-core-code` (its own V standard library) |
| cross-cutting decisions | `cx-decisions` |
| the three `[module name=…]` rows | `cx-registry` |
| the interop lane (a per-commit two-process lane, our SMTP/IMAP server + our client, and release-verify rows against real providers) | here — #1417, not built yet |
| issues about this repository | here |
| release epics | `cx` |

## Contributing

[`CONTRIBUTING.md`](CONTRIBUTING.md).
