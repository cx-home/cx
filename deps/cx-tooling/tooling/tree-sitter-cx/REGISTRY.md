# Registry submissions — ready-to-send payloads (#874)

Prepared at the 0.16 release cut. Both submissions are external-repo PRs that
depend on the PUBLIC mirror (`cx-home/cx`) being current; submit after
the release publishes. Neither changes anything in this repo.

## 1. nvim-treesitter (parser registry)

PR against `nvim-treesitter/nvim-treesitter` (`main`; the `master` branch is
frozen), opened with `gh pr create -B main -T new_language` (the template's
fields: the language link, the `.cx` extension, a code sample of at most 50
lines and its parsed tree). Two files change:

`lua/nvim-treesitter/parsers.lua` (alphabetical position):

```lua
  cx = {
    install_info = {
      revision = '<the publishing release tag's commit>',
      url = 'https://github.com/cx-home/cx',
      location = 'tooling/tree-sitter-cx',
    },
    tier = 2,
  },
```

and `runtime/queries/cx/{highlights,injections}.scm`, copied from
`tooling/tree-sitter-cx/queries/cx/`. Their CI compiles the grammar from the
URL + location; the committed `src/parser.c` must be current (`make -C
tooling/tree-sitter-cx` regenerates).

### What upstream admits (read 2026-11-15 from their CONTRIBUTING.md)

A new parser must: correspond to a filetype Neovim (nightly) detects; be
feature complete, tested by users and maintained; be on GitHub; be covered
by CI using the tree-sitter `workflows`; ship reference queries covered by a
`ts_query_ls` workflow; and, with a `src/parser.c`, support the latest ABI.
Where cx stands:

| rule | cx today |
|---|---|
| Neovim detects the filetype | no — `cx` is set by this repo's `tooling/neovim/ftdetect` only; Neovim's `runtime/lua/vim/filetype.lua` has no `cx` entry. A Vim/Neovim filetype change comes first |
| CI with the tree-sitter workflows + `ts_query_ls` | the grammar's own `tree-sitter test` runs in this repo's gate; the upstream workflows are not wired |
| latest ABI | `src/parser.c` is ABI 14; the tree-sitter CLI this repo pins (0.26.13) can generate ABI 15 |

## 2. mason registry (language-server + CLI package)

PR against `mason-org/mason-registry`, new file `packages/cx/package.yaml`.
Mason resolves the release assets by their stable names from
`scripts/release.sh` (platform tarball carries the `cx` binary that
serves `cx lsp`):

```yaml
name: cx
description: CX — the data and code language. One binary carries the CLI, the language server (cx lsp), and libcx.
homepage: https://cxhome.org
licenses:
  - Apache-2.0
languages:
  - CX
categories:
  - LSP
  - Compiler
source:
  id: pkg:github/cx-home/cx@vX.Y.Z  # pin to the publishing release tag (version-literal-ok)
  asset:
    - target: darwin_arm64
      file: cx-darwin-arm64.tar.gz
    - target: linux_arm64_gnu
      file: cx-linux-arm64.tar.gz
    - target: linux_x64_gnu
      file: cx-linux-x86_64.tar.gz
bin:
  cx: cx
```

### What upstream admits (read 2026-11-15 from their CONTRIBUTING.md)

A new package needs ONE of: at least 100 GitHub stars; at least 5,000 VS
Code marketplace downloads; approval at `nvim-lspconfig` (whose own rule is
at least 100 stars or like evidence of an active user base); or a
recommendation by a reputable consortium, foundation or company. PR #16663
(submitted for 0.17.0) was closed unmerged on 2026-08-27 on this rule;
`cx-home/cx` had 5 stars on 2026-11-15.

The Linux rows name the flat tarballs `scripts/release_linux.cx` writes
(`dist/public/cx-linux-<arch>.tar.gz`: arm64 native, x86-64 with `--amd64`),
built in ubuntu:22.04 against glibc, hence mason's `_gnu` targets. They are
submitted only when the release publishes both tarballs beside the Darwin one.

## Sequencing

1. Release publishes (Phase 2) → assets exist at
   `releases/latest/download/…`.
2. Submit both PRs (owner or a session with the owner's go — outward
   publication).
3. When merged: LazyVim users get `ensure_installed = { 'cx' }` for the
   grammar and `:MasonInstall cx` for the server; the in-repo
   `{ dir = '…/cx/tooling/neovim' }` path keeps working for
   from-source users.

---

## Submission status — READ BY THE RELEASE GATE

`scripts/check_editor_distribution.cx` (a `tools/release-verify.sh` row) reads
this table on every release. Each submission must either name the release it was
last submitted for, or carry an explicit deferral with a reason. A blank row
FAILS the release — that is the point: these two PRs went unnoticed for four
days after their payloads were prepared (#874), because nothing anywhere
recorded that they were owed.

`submitted-for` takes a version (`0.17.0`). `deferred` takes a reason in prose.
Exactly one of the two per row; a row with both, or neither, fails.

| submission | submitted-for | deferred |
|---|---|---|
| nvim-treesitter | — | RULED: CO-20 (owner, 2026-08-27) — the in-repo `{ dir = '…/cx/tooling/neovim' }` path is the SUPPORTED install route; the registry entry is reach, not function, and rides the standing weekly retry ONLY (scripts/retry_nvim_treesitter_pr.sh, owner-approved crontab — upstream has collaborators-only interaction limits standing since 2026-07). Branch stays READY on eptx/nvim-treesitter `add-cx-parser` (their own check-parsers/check-queries/ts_query_ls all green; body at tooling/tree-sitter-cx/nvim_pr_body.md). No Matrix outreach, no account chase. When the retry lands the PR, flip this row to submitted-for. |
| mason | — | Not admitted yet (2026-11-15): mason-org/mason-registry#16663, submitted for 0.17.0, was closed unmerged on 2026-08-27 because a new package needs 100 GitHub stars, 5,000 VS Code downloads, nvim-lspconfig approval or a consortium recommendation (§2), and `cx-home/cx` has 5 stars. The payload above stays ready; resubmit for the release in which one of those holds, then flip this row to submitted-for. |

When a submission lands, replace its `deferred` cell with `—` and put the
version in `submitted-for`. Do not delete a row: the gate counts rows, so a
deleted obligation reads as no obligation.
