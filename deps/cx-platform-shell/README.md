<p align="center"><img src="docs/cx-logo.png" width="96" alt="cx"></p>

# cx-platform-shell

> GitHub's language bar cannot count cx yet: Linguist, which computes it, has no entry for
> `.cx`, `.cxd` or `.cxs`. Measured by cx-tracker's `tools/lang_stats.cx`, cx is **100.0%** of
> this repository's counted source (2026-10-21; vendored and generated files excluded). Every
> repository's numbers: [cx-tracker's Languages table](https://github.com/cx-home/cx-tracker#languages).

The document workbench: one `cx workbench` subcommand that opens a CX
document, lets you browse it (the tree of elements, attributes and values, and
search over it), comment on any node, and modify it safely. Comments are CX
documents of their own, keyed by the content address of the node they are
about and kept beside the document, never inside it. Every edit is previewed as
a diff, re-parsed and validated against the document's declared schema before
it is written, and yields a new content-addressed version while the old one is
kept. Every verb prints a CX document, so the same model serves a terminal, a
script, an agent and — later, through cx-platform-ux — a web renderer, and the
surface can grow without breaking the clients that read it.

**Status: the shell is approved and implemented, 2026-10-25.** This repository
is the shell (owner's ruling 2026-10-24; it was cx-platform-workbench until
then): the host that composes features, open and paid, into one `cx shell`
subcommand, a web surface and an agent surface. The product definition is
[`design/vision.md`](design/vision.md); the shell's spec is
[`spec/03-approved/platform/shell.md`](spec/03-approved/platform/shell.md), its
module [`x/shell.cx`](x/shell.cx), its corpus
[`conformance/shell.cxd`](conformance/shell.cxd), and the cx executable
registers `cx shell` from its pin. The first two features are specified in
[`spec/02-working/editor.md`](spec/02-working/editor.md) and
[`spec/02-working/notebook.md`](spec/02-working/notebook.md); the estimate is
[`design/effort.md`](design/effort.md). The paragraph above and
[`spec/workbench.md`](spec/workbench.md) describe the first feature's MVP as
it was designed under the old name; `editor.md` supersedes it. No feature is
implemented yet. Moved here from cx-private#750 by the owner on 2026-10-06.

Provides `cx-platform/shell` and, as features, `cx-platform/editor` and
`cx-platform/notebook` (once implemented).

## Building it

```
make deps        # fetch every pinned repository at its sha into deps/
make check       # the gate: the pins, lint, the corpus
```

`make` needs a released `cx` on `PATH` (or `CX_BIN=`).

## The pins

This repository pins the releases it builds on in [`deps.cxd`](deps.cxd), one
row per pinned repository, each at a commit. `make deps` (here:
`tooling/deps_sync.cx`) fetches each one at its sha into `deps/`, which is
ignored and never tracked.

**Consumers pull, producers never push** (RULED: RS-7). A pin moves in a pull
request *here*. **No merge here waits on any other repository, and nothing
waits on `cx`.** A stale pin — a sha the remote no longer has, or a `deps/`
checkout that is not at its sha — **fails**. It is never a warning.

## Where the rest of it is

| What | Where |
|---|---|
| the front door: the four `cx` builds, the release, the installer, the site | `cx` |
| the union across every repository, on pin advance | `cx` (it is on nobody's path) |
| cross-cutting decisions | `cx-decisions` |
| the path→repository allocation and the module registry | `cx-registry` |
| the web renderer this workbench will use | `cx-platform-ux` |
| issues about this repository | here |
| release epics | `cx` |

## Contributing

[`CONTRIBUTING.md`](CONTRIBUTING.md).
