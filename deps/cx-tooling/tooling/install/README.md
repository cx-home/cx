# tooling/install — one-command editor setup
<!-- hand-maintained; the generator the 2026-08-20 header named was never checked in -->

One command per editor, or one for everything:

```sh
tooling/install/install.sh            # preflight + LSP check + Neovim + VS Code
tooling/install/install-nvim.sh       # Neovim >= 0.11 only
tooling/install/install-vscode.sh     # VS Code only
tooling/install/uninstall.sh          # remove what install.sh placed
```

What `install-nvim.sh` does:
0. picks the `cx` the language server runs: `$CX_BIN` if set, else (in a
   cx-private `deps/` copy) `deps/cx-core-code/vcx/target/cx`, else `cx` on
   PATH — and refuses (exit 2, naming what it looked for) when there is none;
1. builds the tree-sitter parser once, now, through the plugin's own build
   path (`make -C tooling/tree-sitter-cx install-nvim`) — ad-hoc **signed**,
   **load-proofed** in a separate headless nvim, installed on a **fresh
   inode** (#883). After that the plugin keeps the parser current by itself;
   a grammar change never needs this script re-run;
2. removes the `site/` copies of `ftplugin/cx.vim`, `indent/cx.vim` and
   `queries/cx/*` an older installer left (the plugin root serves them, and a
   `site/` copy shadows the newer one), printing each removal;
3. writes a lazy.nvim spec at `~/.config/nvim/lua/plugins/cx.lua` with a
   `dir =` entry pointing at this checkout's plugin root
   (`tooling/neovim` — native `vim.lsp.config`, no nvim-lspconfig), backing up
   any hand-edited spec first; plain-Neovim installs link the plugin root into
   `site/pack/cx/start/` instead (a link, so the plugin still finds its grammar);
4. smoke-tests the plugin headless before declaring success.

What `install-vscode.sh` does: picks (or builds) the newest
`tooling/vscode/cx-language-*.vsix` and installs it with `code
--install-extension`.

The LSP is the `cx` binary itself (`cx lsp`, JSON-RPC over stdio) — point
`CX_BIN` (Neovim) or `cx.serverPath` (VS Code) at a checkout build, or put
`cx` on `PATH`. `preflight.sh` reports missing prerequisites before anything
is written; every script is idempotent and backs up hand-edited files.
