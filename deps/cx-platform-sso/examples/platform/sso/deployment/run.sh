#!/bin/sh
# The enterprise-SSO deployment, actually serving.
#
# The other three scenarios in this directory replay the ACCEPTING half of a
# login offline. This one boots the deployment on a socket and drives it, so
# the sentence this directory's README used to carry — "Nothing here binds a
# port" — is no longer true of it.
#
# No identity provider is running here, and that is the point of the run: a
# relying party holding its provider's metadata from configuration needs one
# only to finish a login, never to serve. So everything that does NOT need
# the provider is exercised — the login redirect (authorize-url is pure), the
# SAML metadata document, the SCIM route set with and without its bearer, the
# two open-redirect refusals and the replay refusal — and the two legs that
# genuinely dial are graded by `make test-sso-interop-lane`, which boots this
# same file against scripts/sso_interop/idp.cx in a second process.
#
# Only STATUS CODES and stable prefixes are printed. The session id, the
# CSRF token, the `state` and the PKCE verifier are all CSPRNG, so a
# transcript pinning them would pin randomness.
set -u
CX="${CX:-cx}"
PORT="${CX_SSO_DEPLOY_PORT:-8795}"
LOG="$(mktemp "${TMPDIR:-/tmp}/sso-deployment.XXXXXX")"
BASE="http://127.0.0.1:$PORT"
TOKEN=provisioning-s3cret

# Grants are exact. A bare --allow-net denies the loopback literal (net.md
# §4.5), the bind included, and every request would then fail while the
# server looked demonstrably up.
CX_SSO_RP_BASE="$BASE" "$CX" \
  --allow-net="127.0.0.1:$PORT" --allow-clock --allow-random --allow-env \
  deployment.cx --port "$PORT" > "$LOG" 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; rm -f "$LOG"' EXIT

# Readiness (#1477). This used to be a loop of 100 × 0.2 s with NO FAILURE ARM:
# when the deployment had not bound inside 20 s the loop simply ended and every
# curl below answered `status=000`, so a wait that gave up in silence was
# reported as a broken example (post-merge run on bc9bfd24c, 15-minute load
# average 69). The shared waiter fails loudly instead, naming the url, the
# bound, the load average and the server's own log, and its bound is 120 s —
# the old one was a guess at an idle box.
WAIT="$(CDPATH= cd -- "$(dirname -- "$0")/../../../.." && pwd)/tools/scenario_wait_ready.sh"
sh "$WAIT" "$BASE/health" "$SRV" "${CX_SCENARIO_READY_SECONDS:-120}" "$LOG" || exit 1

say() { printf '%s\n' "${1-}"; }
status() { curl -s -o /dev/null -w '%{http_code}' -m 5 "$@"; }

say '$ curl /health'
say "status=$(status "$BASE/health")"

say
say '$ curl /saml/metadata                        # what the identity provider imports'
say "status=$(status "$BASE/saml/metadata")"
say "starts=$(curl -s -m 5 "$BASE/saml/metadata" | head -c 21)"

say
say '$ curl /auth/login?return-to=/invoices        # begin + park + 302 out'
say "status=$(status "$BASE/auth/login?return-to=%2Finvoices")"

say
say '$ curl /auth/login?return-to=https://evil.example    # the open redirect'
say "status=$(status "$BASE/auth/login?return-to=https%3A%2F%2Fevil.example")"

say
say '$ curl /auth/login?return-to=//evil.example   # ... and the protocol-relative one'
say "status=$(status "$BASE/auth/login?return-to=%2F%2Fevil.example")"

say
say '$ curl /auth/callback?state=NEVER-ISSUED      # a state this deployment never minted'
say "status=$(status "$BASE/auth/callback?code=abc&state=NEVER-ISSUED")"

say
say '$ curl /saml/acs -d SAMLResponse=..&RelayState=https://evil.example'
say "status=$(status -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
  --data 'SAMLResponse=PHNhbWw%2B&RelayState=https%3A%2F%2Fevil.example' "$BASE/saml/acs")"

say
say '$ curl /scim/Users                            # no bearer'
say "status=$(status "$BASE/scim/Users")"

say
say '$ curl /scim/Users -H "Authorization: Bearer wrong"'
say "status=$(status -H 'Authorization: Bearer wrong' "$BASE/scim/Users")"

say
say '$ curl /scim/Users -H "Authorization: Bearer <the configured token>"'
say "status=$(status -H "Authorization: Bearer $TOKEN" "$BASE/scim/Users")"

say
say '$ curl -X POST /scim/Users  -H "Authorization: Bearer <token>"  (provisioning)'
say "status=$(status -X POST -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/scim+json' \
  --data '{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"alice","userName":"alice","active":true}' \
  "$BASE/scim/Users")"

say
say '$ curl /scim/Users/alice -H "Authorization: Bearer <token>"'
say "status=$(status -H "Authorization: Bearer $TOKEN" "$BASE/scim/Users/alice")"

say
say '$ curl /auth/frontchannel-logout?sid=S1&iss=...   # an (iss, sid) bound to nothing'
say "status=$(status "$BASE/auth/frontchannel-logout?sid=S1&iss=http%3A%2F%2F127.0.0.1%3A8793")"

say
say '$ curl /auth/logout                           # always clears, even with no session'
say "status=$(status "$BASE/auth/logout")"

kill "$SRV" 2>/dev/null
wait "$SRV" 2>/dev/null
say
say 'exit=0'
