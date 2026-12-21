#!/usr/bin/env bash
# tools/sso_interop_real.sh PROVIDER — the SSO interop rows against a REAL
# identity provider (#1403).
#
# The per-commit lane (`make test-sso-interop-lane`) drives the in-tree
# identity provider, which is a real server but not a real PRODUCT. This
# script is the other half of the split: the rows that need no human at a
# browser, run against an actual tenant, so a row in the compatibility
# matrix can stop reading NOT YET VERIFIED.
#
# WHAT IT CANNOT DO, AND WHY THAT IS STATED RATHER THAN FAKED. The
# authorization-code leg needs an interactive login — a human, or a
# headless browser driving a test tenant's sign-in page. Neither belongs
# in an unattended script, so the full run drives the four NON-interactive
# rows: discovery, the JWKS fetch, the client-credentials grant, and the
# token-endpoint error body for a bad secret. The matrix says which rows
# a verdict rests on; it must never imply more than that.
#
# DISCOVERY-ONLY MODE. When only CX_SSO_<P>_ISSUER is set (no client id
# or secret — no client is registered against the tenant yet), this runs
# `rp_drive.cx --profile discovery`: just discover + jwks. It prints a
# PARTIAL verdict and exits 0 only when those two rows pass; it never
# claims client-credentials or wrong-secret were run.
#
# Usage:
#   tools/sso_interop_real.sh keycloak
#   tools/sso_interop_real.sh entra
#
# Environment, with PROVIDER upper-cased (keycloak -> KEYCLOAK):
#   CX_SSO_<PROVIDER>_ISSUER         the issuer URL (discovery is derived)
#   CX_SSO_<PROVIDER>_CLIENT_ID      a client registered for client_credentials
#   CX_SSO_<PROVIDER>_CLIENT_SECRET  that client's secret
#
#   ISSUER alone (no CLIENT_ID/CLIENT_SECRET) runs discovery-only mode.
set -uo pipefail
cd "$(dirname "$0")/.."

PROVIDER="${1:-}"
if [ -z "$PROVIDER" ]; then
  echo "usage: tools/sso_interop_real.sh PROVIDER   (entra | okta | ping | adfs | keycloak | …)" >&2
  exit 2
fi

UP="$(printf '%s' "$PROVIDER" | tr '[:lower:]-' '[:upper:]_')"
eval "ISSUER=\${CX_SSO_${UP}_ISSUER:-}"
eval "CLIENT_ID=\${CX_SSO_${UP}_CLIENT_ID:-}"
eval "CLIENT_SECRET=\${CX_SSO_${UP}_CLIENT_SECRET:-}"

if [ -z "$ISSUER" ]; then
  echo "sso-interop-real($PROVIDER): no tenant configured — unset: CX_SSO_${UP}_ISSUER" >&2
  echo "  set it and re-run:" >&2
  echo "    CX_SSO_${UP}_ISSUER=https://… tools/sso_interop_real.sh $PROVIDER" >&2
  echo "  (add CX_SSO_${UP}_CLIENT_ID / CX_SSO_${UP}_CLIENT_SECRET too, for the full run)" >&2
  echo "  This is a REFUSAL, not a pass: the matrix row for $PROVIDER stays unverified." >&2
  exit 2
fi

DISCOVERY_ONLY=0
if [ -z "$CLIENT_ID" ] || [ -z "$CLIENT_SECRET" ]; then
  DISCOVERY_ONLY=1
fi

CX_BIN="${CX_BIN:-$(pwd)/vcx/target/cx}"
[ -x "$CX_BIN" ] || { echo "sso-interop-real: no cx binary at $CX_BIN (make build-vcx first)" >&2; exit 2; }

HOST="$(printf '%s' "$ISSUER" | sed -e 's|^https\{0,1\}://||' -e 's|/.*$||')"

if [ "$DISCOVERY_ONLY" -eq 1 ]; then
  echo "sso-interop-real($PROVIDER): $ISSUER  (discovery-only — no client registered)"
  out=$(CX_SSO_IDP_BASE="$ISSUER" \
        "$CX_BIN" --allow-net="$HOST" --allow-clock --allow-random --allow-env \
        scripts/sso_interop/rp_drive.cx --profile discovery 2>&1) || true
  echo "$out"
  if echo "$out" | grep -q '^all steps passed$'; then
    echo "sso-interop-real($PROVIDER): PARTIAL — discover + jwks verified; client-credentials and wrong-secret NOT run (no client registered)"
    echo "  Record this in the matrix child ops-sso-compat of"
    echo "  docs-src/canonical/sections/17-operations.cxd, with today's date."
    exit 0
  fi
  echo "sso-interop-real($PROVIDER): FAILED — the $PROVIDER row stays unverified" >&2
  exit 1
fi

echo "sso-interop-real($PROVIDER): $ISSUER  (client $CLIENT_ID)"

out=$(CX_SSO_IDP_BASE="$ISSUER" \
      CX_SSO_REAL_CLIENT_ID="$CLIENT_ID" \
      CX_SSO_REAL_CLIENT_SECRET="$CLIENT_SECRET" \
      "$CX_BIN" --allow-net="$HOST" --allow-clock --allow-random --allow-env \
      scripts/sso_interop/rp_drive.cx --profile real 2>&1) || true
echo "$out"

if echo "$out" | grep -q '^all steps passed$'; then
  echo "sso-interop-real($PROVIDER): OK — discover + jwks + client-credentials + wrong-secret"
  echo "  Record this in the matrix child ops-sso-compat of"
  echo "  docs-src/canonical/sections/17-operations.cxd, with today's date."
  exit 0
fi
echo "sso-interop-real($PROVIDER): FAILED — the $PROVIDER row stays unverified" >&2
exit 1
