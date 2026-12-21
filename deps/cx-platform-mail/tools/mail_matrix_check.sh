#!/usr/bin/env bash
# tools/mail_matrix_check.sh [FRONT_DOOR] — the mail-provider compatibility
# matrix is present AND resolved (cx-platform-mail#1; RULED: 1085-a, 1085-e).
#
# The matrix lives in the FRONT DOOR's Operations guide
# (docs-src/canonical/sections/17-operations.cxd, child ops-mail-compat),
# not in this repository, so it is read under FRONT_DOOR — the argument, or
# the current directory, which is the front door when tools/release-verify.sh
# runs it as `bash deps/cx-platform-mail/tools/mail_matrix_check.sh`.
#
# It fails when any of these is true:
#   * the matrix child is gone, or a named provider has no row in it;
#   * a named provider's verdict cell still reads NOT YET VERIFIED — no
#     account has been driven with tools/mail_interop_real.sh;
#   * a verdict cell reads PARTIAL or contains PENDING — some rows were
#     driven, not all six the verdict rests on.
#
# The in-tree server is deliberately NOT in the blocking set: hosting a
# mailbox left the v0.18 scope (owner letter (b), 2026-09-13), and the
# provider rows are the release's compatibility claim.
set -uo pipefail
FRONT="${1:-$PWD}"
MATRIX="$FRONT/docs-src/canonical/sections/17-operations.cxd"
CHILD_ID=ops-mail-compat
# "<label>|<the exact cell text that names it>"
REQUIRED="Gmail|Gmail
Microsoft 365|Microsoft 365
Fastmail|Fastmail"

[ -f "$MATRIX" ] || {
  echo "mail-matrix-check: $MATRIX does not exist — run from the front door, or pass it" >&2
  exit 1
}
grep -q "id=$CHILD_ID" "$MATRIX" || {
  echo "mail-matrix-check: $MATRIX has no [child id=$CHILD_ID …] — the compatibility matrix is gone" >&2
  exit 1
}

fail=0; absent=""; unverified=""; partial=""
while IFS='|' read -r label cell; do
  [ -n "$label" ] || continue
  row="$(grep -F "[td '$cell']" "$MATRIX" || true)"
  if [ -z "$row" ]; then absent="$absent $label"; fail=1; continue; fi
  # The verdict is the 4th [td '...'] cell (provider, auth, rows, verdict,
  # verified how, verified at).
  verdict="$(printf '%s' "$row" | grep -oE "\[td '[^']*'\]" | sed -n '4p' | sed -e "s/^\[td '//" -e "s/'\]\$//")"
  if printf '%s' "$verdict" | grep -q 'NOT YET VERIFIED'; then
    unverified="$unverified $label"; fail=1
  elif printf '%s' "$verdict" | grep -qE 'PARTIAL|PENDING'; then
    partial="$partial $label"; fail=1
  fi
done <<EOF2
$REQUIRED
EOF2

[ -z "$absent" ] || echo "mail-matrix-check: the matrix has NO ROW for:$absent" >&2
if [ -n "$unverified" ]; then
  echo "mail-matrix-check: still NOT YET VERIFIED:$unverified" >&2
  echo "  run deps/cx-platform-mail/tools/mail_interop_real.sh <provider> against an account and record" >&2
  echo "  the verdict (rows, and the date) in the ops-mail-compat row. A release must not claim" >&2
  echo "  compatibility that nothing has driven." >&2
fi
[ -z "$partial" ] || echo "mail-matrix-check: still PARTIAL:$partial — the matrix owes rows" >&2
[ "$fail" -eq 0 ] || exit 1
echo "mail-matrix-check OK — every named mail provider carries a verdict"
