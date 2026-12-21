#!/usr/bin/env bash
# Identity-provider interop CI lane (#1403 — Lane S item S2).
#
# Boots the in-tree identity provider (scripts/sso_interop/idp.cx) on its
# own port and drives a real relying party against it
# (scripts/sso_interop/rp_drive.cx), then tears the provider down.
#
# WHY TWO PROCESSES AND NOT A FIXTURE. `oidc.md:227` rules the networked
# verbs out of the corpus on purpose: pinning them would mean serving an
# IdP stub INSIDE a fixture, which under `-gc e` is a blocking accept in a
# second thread — the STW hazard tracked on #973. A two-process lane does
# not have that shape, and `test-oriel` is the precedent this file
# follows line for line.
#
# The lane runs on its own port (default 8793; SSO_LANE_PORT threads it
# through) so it never collides with the store (8790) or ORIEL (8791).
# It REFUSES with exit 2 if that port is already answering — never a skip,
# because a skipped lane and a passing lane are indistinguishable in a
# gate log and this one exists to make something visible.
#
# #1394 adds a FOURTH process on 8795 (SSO_LANE_DEPLOY_PORT): THE DEPLOYMENT,
# examples/platform/sso/deployment/deployment.cx, which mounts every
# cx-platform/sso handler verb on its own [?http-service]. scripts/sso_interop/
# deploy_drive.cx drives it as an ordinary HTTP client that knows nothing
# about CX, so a green row is a statement about the SERVER a customer would
# run rather than about a verb called in-process: the 302 out, the identity
# provider's authorization response, the callback redeeming the code over a
# real socket, the cookie, the session it resolves to, the REPLAYED callback
# refused, the logout, the SAML ACS reached with a real form POST, and the
# SCIM route set with and without its bearer.
#
# #1396 adds a THIRD process on 8794 (SSO_LANE_PROXY_PORT):
# scripts/sso_interop/proxy.cx, a real forward proxy. The proxy rows put
# the whole flow through it by configuration alone — `transport.proxy` —
# so an egress proxy is graded rather than asserted. Both ports are
# refused the same way when something already answers on them.
#
# Grants are exact and failure without them is misleading (the guide's own
# warning): a bare --allow-net denies the loopback literal and every row
# then fails as `offline` while the server is demonstrably up.
set -euo pipefail
cd "$(dirname "$0")/.."

CX_BIN="${CX_BIN:-$(pwd)/vcx/target/cx}"
IDP=scripts/sso_interop/idp.cx
RP=scripts/sso_interop/rp_drive.cx
PORT="${SSO_LANE_PORT:-8793}"
PROXY_PORT="${SSO_LANE_PROXY_PORT:-8794}"
PROXY=scripts/sso_interop/proxy.cx
DEPLOY=examples/platform/sso/deployment/deployment.cx
DEPLOY_DRIVE=scripts/sso_interop/deploy_drive.cx
DEPLOY_PORT="${SSO_LANE_DEPLOY_PORT:-8795}"
LOG="$(mktemp "${TMPDIR:-/tmp}/sso-interop-lane.XXXXXX")"
PLOG="$(mktemp "${TMPDIR:-/tmp}/sso-interop-proxy.XXXXXX")"
DLOG="$(mktemp "${TMPDIR:-/tmp}/sso-interop-deployment.XXXXXX")"

[ -x "$CX_BIN" ] || { echo "sso-interop: no cx binary at $CX_BIN (make build-vcx first)" >&2; exit 2; }
if curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/health"; then
  echo "sso-interop: port $PORT is already serving — stop it first (this lane owns 8793)" >&2
  exit 2
fi
if nc -z 127.0.0.1 "$PROXY_PORT" 2>/dev/null; then
  echo "sso-interop: port $PROXY_PORT is already bound — stop it first (this lane owns 8794)" >&2
  exit 2
fi
if nc -z 127.0.0.1 "$DEPLOY_PORT" 2>/dev/null; then
  echo "sso-interop: port $DEPLOY_PORT is already bound — stop it first (this lane owns 8795)" >&2
  exit 2
fi

# The identity provider reads the two SAML fixture documents by a path
# relative to the repo root, which is where the cd above put us.
CX_SSO_RP_REDIRECT="http://127.0.0.1:$DEPLOY_PORT/auth/callback" \
  "$CX_BIN" --allow-net --allow-clock --allow-read --allow-random --allow-env \
  "$IDP" --port "$PORT" > "$LOG" 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null || true' EXIT

for _ in $(seq 1 100); do
  curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/health" && break
  kill -0 "$SRV" 2>/dev/null || { echo "sso-interop: the identity provider died at boot:" >&2; cat "$LOG" >&2; exit 1; }
  sleep 0.2
done
curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/health" || {
  echo "sso-interop: /health never answered on $PORT:" >&2; cat "$LOG" >&2; exit 1; }

# The forward proxy. Its grant names its OWN listening port and the
# identity provider, and nothing else: a proxy that could reach anywhere
# would make the row it exists for vacuous. Both literals are needed
# because a bare --allow-net reaches no loopback address at all
# (net.md §4.5), the bind included.
"$CX_BIN" --allow-net="127.0.0.1:$PROXY_PORT" --allow-net="127.0.0.1:$PORT" --allow-env \
  "$PROXY" --port "$PROXY_PORT" > "$PLOG" 2>&1 &
PXY=$!
trap 'kill "$SRV" "$PXY" 2>/dev/null || true' EXIT

for _ in $(seq 1 100); do
  nc -z 127.0.0.1 "$PROXY_PORT" 2>/dev/null && break
  kill -0 "$PXY" 2>/dev/null || { echo "sso-interop: the forward proxy died at boot:" >&2; cat "$PLOG" >&2; exit 1; }
  sleep 0.2
done
nc -z 127.0.0.1 "$PROXY_PORT" 2>/dev/null || {
  echo "sso-interop: the forward proxy never bound $PROXY_PORT:" >&2; cat "$PLOG" >&2; exit 1; }

# THE DEPLOYMENT (#1394). Its grant names its own bind and the identity
# provider it completes against, and nothing else — a deployment that could
# reach anywhere would make the rows below vacuous. CX_SSO_RP_REDIRECT tells
# the identity provider which redirect to register for `deploy-client`, so
# the port moves from one place.
CX_SSO_IDP_BASE="http://127.0.0.1:$PORT" \
CX_SSO_RP_BASE="http://127.0.0.1:$DEPLOY_PORT" \
  "$CX_BIN" --allow-net="127.0.0.1:$DEPLOY_PORT" --allow-net="127.0.0.1:$PORT" \
  --allow-clock --allow-random --allow-env \
  "$DEPLOY" --port "$DEPLOY_PORT" > "$DLOG" 2>&1 &
DEP=$!
trap 'kill "$SRV" "$PXY" "$DEP" 2>/dev/null || true' EXIT

for _ in $(seq 1 100); do
  curl -s -m 1 -o /dev/null "http://127.0.0.1:$DEPLOY_PORT/health" && break
  kill -0 "$DEP" 2>/dev/null || { echo "sso-interop: the deployment died at boot:" >&2; cat "$DLOG" >&2; exit 1; }
  sleep 0.2
done
curl -s -m 2 -o /dev/null "http://127.0.0.1:$DEPLOY_PORT/health" || {
  echo "sso-interop: the deployment's /health never answered on $DEPLOY_PORT:" >&2; cat "$DLOG" >&2; exit 1; }

# The relying party's grant names BOTH hosts — the identity provider and
# the proxy — because #1396 rules that a proxied request needs both. The
# `proxy-not-granted` row names a THIRD host that is in neither.
out=$(CX_SSO_IDP_BASE="http://127.0.0.1:$PORT" \
  CX_SSO_PROXY="http://127.0.0.1:$PROXY_PORT" \
  "$CX_BIN" --allow-net="127.0.0.1:$PORT" --allow-net="127.0.0.1:$PROXY_PORT" \
  --allow-clock --allow-random --allow-env \
  "$RP" 2>&1) || true
echo "$out"

# THE DEPLOYMENT ROWS (#1394). A separate driver, because it drives the
# SERVER and not the library: an ordinary HTTP client, no CX knowledge, no
# in-process call. Its grant names only the deployment — it never talks to
# the identity provider directly except to fetch the signed SAML document
# the ACS row posts, which is why the provider is in the grant too.
dout=$(CX_SSO_IDP_BASE="http://127.0.0.1:$PORT" \
  CX_SSO_RP_BASE="http://127.0.0.1:$DEPLOY_PORT" \
  "$CX_BIN" --allow-net="127.0.0.1:$DEPLOY_PORT" --allow-net="127.0.0.1:$PORT" \
  --allow-clock --allow-random --allow-env \
  "$DEPLOY_DRIVE" 2>&1) || true
echo "$dout"

kill "$SRV" "$PXY" "$DEP" 2>/dev/null || true
wait "$SRV" 2>/dev/null || true
wait "$PXY" 2>/dev/null || true
wait "$DEP" 2>/dev/null || true
# NON-VACUITY: discover-via-proxy and login-via-proxy would pass with the
# proxy bypassed, because the identity provider is inside the relying
# party's grant either way. The proxy's own log is what distinguishes a
# proxied request from a direct one, so the lane requires it to carry at
# least one forwarded request before it calls the rows green.
# `grep -c` exits 1 on no match and still prints 0, so the count is taken
# with `|| true` — `|| echo 0` would make the variable "0\n0" and the
# arithmetic test below would error instead of failing the lane.
# deploy-template-limits (sso.md §3.7 + §9.5, RULED: 1394-b). THE BOUNDS ARE
# NORMATIVE: a template that mounts a route without its [?rate-limit] is not
# the graded deployment, and that is a property of the FILE rather than of a
# response, so the lane reads the file. Each row below is (mount, max, per) —
# the mount must be there, and it must be bounded at the stated numbers.
tmpl_missing=""
check_limit() { # $1 name  $2 max  $3 per
  grep -q "\[?rate-limit max=$2 per=$3 name='$1'" "$DEPLOY" \
    || tmpl_missing="$tmpl_missing $1($2/$3)"
}
check_limit sso-login                     30  1m
check_limit sso-saml-login                30  1m
check_limit sso-callback                  60  1m
check_limit sso-acs                       60  1m
check_limit sso-token                     60  1m
check_limit sso-device-begin              10  1m
# §3.7's device-poll row is keyed by the DEVICE CODE, and [?rate-limit] has
# no key parameter — a keyless max=1 per=5s at the mount is one poll per
# deployment rather than one per code. The mount carries the coarse ceiling
# and the keyed rule is the route's own CXER6011, which §3.7's note says is
# where it is enforced; the template is checked for the ceiling.
check_limit sso-device-poll               60  1m
check_limit sso-logout                    60  1m
check_limit sso-slo-redirect              60  1m
check_limit sso-slo-post                  60  1m
check_limit sso-front-channel-logout      60  1m
check_limit sso-back-channel-logout       60  1m
check_limit sso-scim                     120  1m
check_limit sso-operator-list             30  1m
check_limit sso-operator-revoke           30  1m
check_limit sso-operator-refresh-metadata 30  1m
check_limit sso-operator-rotate           30  1m
check_limit sso-metadata                 600  1m
check_limit sso-health                   600  1m
check_limit sso-ready                    600  1m
if [ -n "$tmpl_missing" ]; then
  echo "ROW deploy-template-limits FAIL the deployment template is missing or misbounds:$tmpl_missing"
  echo "sso-interop: FAILED — $DEPLOY does not carry the sso.md section 3.7 bounds:$tmpl_missing" >&2
  exit 1
fi
echo "ROW deploy-template-limits OK"

fwd=$(grep -c 'sso-proxy: forwarded' "$PLOG" 2>/dev/null || true)
[ -n "$fwd" ] || fwd=0
if [ "$fwd" -lt 1 ]; then
  echo "sso-interop: FAILED — the forward proxy forwarded NOTHING, so the proxy rows graded a direct dial:" >&2
  tail -40 "$PLOG" >&2
  exit 1
fi
if echo "$out" | grep -q '^all steps passed$' && echo "$dout" | grep -q '^all steps passed$'; then
  echo "sso-interop: OK — the relying party is green against $IDP on $PORT ($fwd request(s) through the forward proxy on $PROXY_PORT), and the deployment on $DEPLOY_PORT is green for every row"
  exit 0
fi
echo "sso-interop: FAILED — the deployment's log:" >&2
tail -40 "$DLOG" >&2
echo "sso-interop: the identity provider's log:" >&2
tail -40 "$LOG" >&2
echo "sso-interop: the forward proxy's log:" >&2
tail -40 "$PLOG" >&2
exit 1
