#!/usr/bin/env bash
# hand-maintained. (The 2026-08-20 header named a generator, cx-tooling-author,
# that was never checked in; edits here are the source of truth.)
# (template updated 2026-08-20 to the plugin-root layout — tooling/neovim is a
#  native vim.lsp.config plugin root: lua/cx/init.lua + plugin/cx.lua +
#  ftplugin/ + indent/ + syntax/ + queries/. No nvim-lspconfig. The single-file
#  cx.lua copy flow is retired.)
#
# Installs CX support for Neovim >= 0.11:
#   1. builds the tree-sitter parser once, now, through the plugin's own build
#      path (tooling/tree-sitter-cx `make install-nvim` -> lua/cx/parser.lua:
#      ad-hoc signed, load-proofed in a separate headless nvim, renamed over
#      cx.so on a fresh inode — #883). After this the plugin keeps the parser
#      current by itself: a grammar change is rebuilt on the next start, so
#      this script never needs re-running for one.
#   2. removes the copies of ftplugin/cx.vim, indent/cx.vim and queries/cx/*
#      an older installer put in <stdpath('data')>/site — the plugin root
#      serves them, and a site/ copy shadows the plugin's newer one.
#   3. the editor plugin:
#      - lazy.nvim/LazyVim: writes ~/.config/nvim/lua/plugins/cx.lua with a
#        `dir =` spec pointing at this checkout (backup-on-differ), or
#      - plain Neovim: links the plugin root into
#        ~/.local/share/nvim/site/pack/cx/start/cx-nvim (a link, not a copy,
#        so the plugin finds the grammar beside it and stays current)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PLUGIN_ROOT="$REPO/tooling/neovim"
FORCE="${1:-}"

# The cx the language server runs (cx-tooling#5). Since the repo split this
# checkout has no vcx/: in a cx-private deps/ copy the binary is the one
# cx-private builds beside it, deps/cx-core-code/vcx/target/cx; otherwise a
# released cx on PATH. $CX_BIN, when set and executable, wins. Neither ->
# refuse, rather than write a path that is not there (the plugin would then
# silently run whatever cx is on PATH).
LOOKED=()
CX_BIN_PATH=""
if [ -n "${CX_BIN:-}" ]; then
  LOOKED+=("\$CX_BIN=$CX_BIN")
  [ -x "$CX_BIN" ] && CX_BIN_PATH="$CX_BIN"
fi
if [ -z "$CX_BIN_PATH" ]; then
  case "$REPO" in
    */deps/cx-tooling)
      DEPS_CX="$(cd "$REPO/.." && pwd)/cx-core-code/vcx/target/cx"
      LOOKED+=("$DEPS_CX")
      [ -x "$DEPS_CX" ] && CX_BIN_PATH="$DEPS_CX" ;;
  esac
fi
if [ -z "$CX_BIN_PATH" ]; then
  LOOKED+=("cx on PATH")
  CX_BIN_PATH="$(command -v cx 2>/dev/null || true)"
fi
if [ -z "$CX_BIN_PATH" ]; then
  echo "nvim: no cx binary — looked for: $(printf '%s; ' "${LOOKED[@]}" | sed 's/; $//')." >&2
  echo "nvim: build cx (in cx-private: deps/cx-core-code/vcx/target/cx) or install a release, or set CX_BIN, then re-run." >&2
  exit 2
fi
echo "nvim: language server binary: $CX_BIN_PATH"

# The spec is written into the user's nvim config, which is often a git repo
# shared between machines (found 2026-09-21: box-1's absolute path landed in
# box-2's config). When a path lives under $HOME, emit it relative to it
# through vim.fn.expand so the same spec resolves on every box.
lua_path() {
  case "$1" in
    "$HOME"/*) echo "vim.fn.expand('~${1#$HOME}')" ;;
    *)         echo "'$1'" ;;
  esac
}
LUA_PLUGIN_ROOT="$(lua_path "$PLUGIN_ROOT")"
LUA_CX_BIN="$(lua_path "$CX_BIN_PATH")"

command -v nvim >/dev/null 2>&1 || { echo "nvim: not on PATH — install Neovim >= 0.11 first"; exit 1; }
NVIM_MINOR="$(nvim --version | head -1 | sed -E 's/^NVIM v[0-9]+\.([0-9]+).*/\1/')"
[ "$NVIM_MINOR" -ge 11 ] || { echo "nvim: Neovim >= 0.11 required (native vim.lsp.config)"; exit 1; }

# 1. the tree-sitter parser, built once now by the plugin's own build path
make -C "$REPO/tooling/tree-sitter-cx" install-nvim

# 2. stale site/ copies from the older installer — removed only where the
#    plugin root provides the same file
SITE="$(nvim --headless --clean -c 'lua io.write(vim.fn.stdpath("data"))' +qa! 2>/dev/null)/site"
for rel in ftplugin/cx.vim indent/cx.vim queries/cx/highlights.scm queries/cx/injections.scm; do
  if [ -f "$SITE/$rel" ] && [ -f "$PLUGIN_ROOT/$rel" ]; then
    rm -f "$SITE/$rel"
    echo "nvim: removed stale $SITE/$rel (the plugin root provides it)"
  fi
done
for d in queries/cx queries ftplugin indent; do
  rmdir "$SITE/$d" 2>/dev/null && echo "nvim: removed empty $SITE/$d" || true
done

# 3. the plugin
LAZY_SPEC_DIR="$HOME/.config/nvim/lua/plugins"
if [ -d "$HOME/.config/nvim/lua/plugins" ] || [ -f "$HOME/.config/nvim/lazy-lock.json" ]; then
  mkdir -p "$LAZY_SPEC_DIR"
  SPEC="$LAZY_SPEC_DIR/cx.lua"
  TMP="$(mktemp)"
  cat > "$TMP" <<SPEC_EOF
-- written by tooling/install/install-nvim.sh
return {
  {
    dir = $LUA_PLUGIN_ROOT,
    init = function()
      vim.env.CX_BIN = vim.env.CX_BIN or $LUA_CX_BIN
    end,
  },
}
SPEC_EOF
  if [ -f "$SPEC" ] && ! cmp -s "$SPEC" "$TMP"; then
    if [ "$FORCE" != "--force" ]; then
      bak="$SPEC.bak.$(date +%Y%m%d-%H%M%S)"
      cp "$SPEC" "$bak"
      echo "nvim: existing plugins/cx.lua differs — backed up to $bak"
    fi
  fi
  mv "$TMP" "$SPEC"
  echo "nvim: lazy.nvim spec installed at $SPEC (dir = $PLUGIN_ROOT)"
else
  # A link, not a copy: the plugin resolves its real root through it and
  # finds the grammar beside it, so the parser stays current.
  PACK_DST="$SITE/pack/cx/start/cx-nvim"
  rm -rf "$PACK_DST"
  mkdir -p "$(dirname "$PACK_DST")"
  ln -s "$PLUGIN_ROOT" "$PACK_DST"
  echo "nvim: plugin linked at $PACK_DST -> $PLUGIN_ROOT (set CX_BIN=$CX_BIN_PATH or put cx on PATH)"
fi

# 4. smoke: the plugin must load headless
nvim --headless "+lua require('cx').setup()" "+qa!" 2>/dev/null \
  && echo "nvim: headless setup smoke OK" \
  || { echo "nvim: headless setup smoke FAILED"; exit 1; }
echo "nvim: done. Restart Neovim."
