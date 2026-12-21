<p align="center"><img src="docs/cx-logo.png" width="96" alt="cx"></p>

# cx-platform-agent

> GitHub's language bar cannot count cx yet: Linguist, which computes it, has no entry for
> `.cx`, `.cxd` or `.cxs`. Measured by cx-tracker's `tools/lang_stats.cx`, cx is **100.0%** of
> this repository's counted source (2026-10-21; vendored and generated files excluded). Every
> repository's numbers: [cx-tracker's Languages table](https://github.com/cx-home/cx-tracker#languages).

What remains of the `x/` tier after `ux` and `term` graduated: the tool and
agent-protocol surface — tool definitions and export, MCP client and server,
A2A and its XAP binding, LLM calling, the Runnable convention, and
adjudication.

Provides `cx-platform/tools`, `cx-platform/mcp`, `cx-platform/mcp-server`,
`cx-platform/a2a`, `cx-platform/a2a-xap`, `cx-platform/llm`, `cx-platform/run`,
`cx-platform/adjudicate` — the `cx-x/<name>` spellings were retired by the x/
graduation (RULED: RS-4, RS-1 — owner D45a) and refuse naming the new one.

## Reference

platform group.

| Module | Reference |
|---|---|
| `a2a` | https://cxhome.org/lib-a2a.html |
| `a2a-xap` | https://cxhome.org/lib-a2a-xap.html |
| `adjudicate` | https://cxhome.org/lib-adjudicate.html |
| `llm` | https://cxhome.org/lib-llm.html |
| `mcp` | https://cxhome.org/lib-mcp.html |
| `mcp-server` | https://cxhome.org/lib-mcp-server.html |
| `run` | https://cxhome.org/lib-run.html |
| `tools` | https://cxhome.org/lib-tools.html |

The front door — builds, release, install, the site: https://cxhome.org

## Building it

```
make deps        # fetch every pinned repository at its sha into deps/
make check       # the gate: the pins, lint, the corpus, the real-socket step
```

`make` needs a released `cx` on `PATH` (or `CX_BIN=`). This is a package
repository (pure CX, `ships=package`): there is no V build and no V-fork pin.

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
