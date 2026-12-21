#!/usr/bin/env bash
# Weekly retry of the nvim-treesitter parser-registration PR (#958).
#
# nvim-treesitter has GitHub interaction limits set to collaborators-only
# (standing since 2026-07; limits are time-boxed, max 6 months). The branch
# is READY on eptx/nvim-treesitter `add-cx-parser`; this script attempts the
# PR and exits quietly until the limit lapses. Idempotent: if the PR already
# exists (any state), it does nothing. Installed in the owner's crontab
# (weekly) 2026-08-27 with owner approval; remove the crontab line once the
# PR exists. Success needs no notifier — the PR's own GitHub notifications
# reach the author.
set -u
LOG="$HOME/.cx-nvim-pr-retry.log"
BODY="$(cd "$(dirname "$0")/.." && pwd)/tooling/tree-sitter-cx/nvim_pr_body.md"
ts() { date "+%Y-%m-%d %H:%M:%S"; }
existing=$(gh api "repos/nvim-treesitter/nvim-treesitter/pulls?head=eptx:add-cx-parser&state=all" --jq 'length' 2>/dev/null || echo err)
if [ "$existing" = "err" ]; then echo "$(ts) gh api failed (auth/network) — will retry next week" >> "$LOG"; exit 0; fi
if [ "$existing" != "0" ]; then echo "$(ts) PR exists — nothing to do (remove this crontab line)" >> "$LOG"; exit 0; fi
if url=$(gh api repos/nvim-treesitter/nvim-treesitter/pulls \
      -f title="feat: add cx parser" -f head="eptx:add-cx-parser" -f base="main" \
      -f body="$(cat "$BODY")" --jq '.html_url' 2>>"$LOG"); then
  echo "$(ts) PR CREATED: $url — remove this crontab line and flip REGISTRY.md to submitted-for 0.17.0" >> "$LOG"
else
  echo "$(ts) still refused (interaction limit presumably standing) — will retry next week" >> "$LOG"
fi
exit 0
