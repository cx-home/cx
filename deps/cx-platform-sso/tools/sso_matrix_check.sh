#!/usr/bin/env bash
# tools/sso_matrix_check.sh — the identity-provider compatibility matrix
# is present AND resolved (#1403).
#
# The matrix in docs-src/canonical/sections/17-operations.cxd
# (child `ops-sso-compat`) is the artifact that answers "will it just
# work against our identity provider". It is only worth having if an
# unresolved row BLOCKS, because a table of unknowns that ships is the
# same as no table at all.
#
# So this fails when any of these is true:
#   * the matrix child is gone, or a named product has no row in it —
#     a silent deletion is how a compatibility claim stops being made
#     without anyone deciding to stop making it;
#   * a named product's verdict cell still reads NOT YET VERIFIED — no
#     tenant has been driven, so no verdict has been earned;
#   * a named product's verdict cell reads PARTIAL or contains PENDING —
#     some rows were driven but not all the ones the matrix promises,
#     and a release must not ship on a verdict that is still owed rows.
#
# Keycloak and the in-tree reference provider are deliberately NOT in
# the blocking set: Keycloak is the first real product to be driven but
# is not a customer's identity provider, and the in-tree one is verified
# by `make test-sso-interop-lane` on every commit.
set -uo pipefail
# The matrix lives in the FRONT DOOR's Operations guide, not in this
# repository (the module left the front door; this script did not follow
# the table), so it is read under FRONT_DOOR — the argument, or the
# current directory, which is the front door when tools/release-verify.sh
# runs it as `bash deps/cx-platform-sso/tools/sso_matrix_check.sh`.
FRONT="${1:-$PWD}"
MATRIX="$FRONT/docs-src/canonical/sections/17-operations.cxd"
CHILD_ID=ops-sso-compat
# The products a release verdict is owed for. Each entry is
# "<label>|<the exact cell text that names it>".
REQUIRED="Entra ID|Entra ID
Okta|Okta
Ping|PingFederate / PingOne
ADFS|ADFS"

fail=0

[ -f "$MATRIX" ] || {
  echo "sso-matrix-check: $MATRIX does not exist — run from the front door, or pass it" >&2
  exit 1
}
grep -q "id=$CHILD_ID" "$MATRIX" || {
  echo "sso-matrix-check: $MATRIX has no [child id=$CHILD_ID …] — the compatibility matrix is gone" >&2
  echo "  It is the exit criterion for the enterprise-SSO readiness campaign (#1403 / #1354)." >&2
  exit 1
}

absent=""
unverified=""
partial=""
while IFS='|' read -r label cell; do
  [ -n "$label" ] || continue
  row="$(grep -F "[td '$cell']" "$MATRIX" || true)"
  if [ -z "$row" ]; then
    absent="$absent $label"
    fail=1
    continue
  fi
  # The verdict is the 6th [td '...'] cell in the row (identity provider,
  # OIDC, client auth, SAML, SCIM, verdict, verified how, verified at).
  # Reading the row-wide text instead would false-positive on a PARTIAL
  # row, whose OIDC/client-auth cells legitimately say PENDING too.
  verdict="$(printf '%s' "$row" | grep -oE "\[td '[^']*'\]" | sed -n '6p' | sed -e "s/^\[td '//" -e "s/'\]\$//")"
  if printf '%s' "$verdict" | grep -q 'NOT YET VERIFIED'; then
    unverified="$unverified $label"
    fail=1
  elif printf '%s' "$verdict" | grep -qE 'PARTIAL|PENDING'; then
    partial="$partial $label"
    fail=1
  fi
done <<EOF
$REQUIRED
EOF

if [ -n "$absent" ]; then
  echo "sso-matrix-check: the matrix has NO ROW for:$absent" >&2
  echo "  add one to the [child id=$CHILD_ID …] table in $MATRIX." >&2
fi
if [ -n "$unverified" ]; then
  echo "sso-matrix-check: still NOT YET VERIFIED:$unverified" >&2
  echo "  run tools/sso_interop_real.sh <provider> against a tenant and record the verdict" >&2
  echo "  (provider, rows, and the date) in the matrix row. A release must not claim" >&2
  echo "  compatibility that nothing has driven." >&2
fi
if [ -n "$partial" ]; then
  echo "sso-matrix-check: still PARTIAL:$partial" >&2
  echo "  some rows were driven but the matrix still owes rows (client-credentials," >&2
  echo "  wrong-secret, or the auth-code leg) against a registered client. A release" >&2
  echo "  must not ship on a verdict that is still owed rows." >&2
fi
if [ "$fail" -ne 0 ]; then
  exit 1
fi

echo "sso-matrix-check OK — every named identity provider carries a verdict"
exit 0
