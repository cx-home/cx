#!/usr/bin/env bash
# ORIEL reference-XAP CI lane (#869 — the six instruments become ORIEL's own
# lane at the reference home, spec/03-approved/xap/demos/oriel/).
#
# Boots the store, runs the five ASSERTING instruments
# against it (drive, keys, voice, nokernel — plus diff, which needs no server),
# and tears the store down. bench stays measured-not-asserted (run it by hand
# on a quiet machine; a loaded CI box would assert noise).
#
# The lane runs on its own port (default 8791; CX_UX_PORT/CX_UX_BASE thread
# it through the estate) so a dev's live store on 8790 keeps browsing while
# CI runs. It still refuses if ITS port is held.
# Grants are exact and failure without them is misleading (the guide's own
# warning): a bare --allow-net denies the loopback literal and every step then
# fails as `offline` while the server is demonstrably up.
set -euo pipefail
# The ESTATE is the checkout that carries spec/03-approved/xap/demos/oriel/.
# That is this script's own repository root by default; since the ux
# extraction (RULED: RS-12) the script lives in cx-platform-ux while the ORIEL
# estate it drives is still the front door's, so `cx` runs it from its pinned
# checkout with ORIEL_ESTATE naming its own root (make test-oriel).
cd "${ORIEL_ESTATE:-$(dirname "$0")/..}"

CX_BIN="${CX_BIN:-$(pwd)/vcx/target/cx}"
ORIEL=spec/03-approved/xap/demos/oriel
PORT="${ORIEL_LANE_PORT:-8791}"
LOG="$(mktemp "${TMPDIR:-/tmp}/oriel-lane.XXXXXX")"
trap 'rm -f "$LOG"' EXIT

[ -x "$CX_BIN" ] || { echo "oriel-real: no cx binary at $CX_BIN (make build-vcx first)" >&2; exit 2; }
if curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/"; then
  echo "oriel-real: port $PORT is already serving — stop the running store first (the estate speaks 8790 by construction)" >&2
  exit 2
fi

# W26 (the studio): the editor keys are deny-by-default — without them there
# is no editor door at all — so the lane mints a pair for the run; drive.cx
# reads the same variables to walk the studio steps (39-45).
export CX_UX_EDIT_KEY="${CX_UX_EDIT_KEY:-oriel-lane-editor-$$}"
export CX_UX_EDIT_KEY2="${CX_UX_EDIT_KEY2:-oriel-lane-reduced-$$}"
export CX_UX_CLIENT_KEY="${CX_UX_CLIENT_KEY:-oriel-lane-client-$$}"
# XD-2c: the merchant's authority is its own key, because design authority is
# not price authority — steps 64-66 need a session that holds catalog:edit and
# NOT ux:edit, which no other key can provide.
export CX_UX_MERCHANT_KEY="${CX_UX_MERCHANT_KEY:-oriel-lane-merchant-$$}"

CX_UX_PORT="$PORT" "$CX_BIN" --allow-read --allow-net --allow-clock --allow-random --allow-env \
  "$ORIEL/serve.cx" > "$LOG" 2>&1 &
SRV=$!
trap 'kill "$SRV" 2>/dev/null || true; rm -f "$LOG"' EXIT

# Wait for the boot agree-line (the compose-time gate) then the port.
for _ in $(seq 1 100); do
  grep -q "catalogue" "$LOG" 2>/dev/null && break
  kill -0 "$SRV" 2>/dev/null || { echo "oriel-real: server died at boot:" >&2; cat "$LOG" >&2; exit 1; }
  sleep 0.2
done
grep -q "surface and service agree" "$LOG" || { echo "oriel-real: no agree line — the gate refused:" >&2; cat "$LOG" >&2; exit 1; }
for _ in $(seq 1 50); do
  curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break
  sleep 0.2
done

fail=0
run() {
  local name="$1"; shift
  local out
  out=$("$@" 2>&1) || true
  if echo "$out" | grep -qE "all steps passed|drift='0'"; then
    echo "oriel-real: $name OK"
  else
    echo "oriel-real: $name FAILED:" >&2
    echo "$out" | tail -20 >&2
    fail=1
  fi
}

NET="--allow-net=127.0.0.1:$PORT"
export CX_UX_BASE="http://127.0.0.1:$PORT"
run drive    "$CX_BIN" --allow-read $NET --allow-write --allow-clock --allow-random --allow-env "$ORIEL/drive.cx"
run keys     "$CX_BIN" --allow-read --allow-subprocess $NET --allow-write --allow-clock --allow-random --allow-env "$ORIEL/keys.cx"
run voice    "$CX_BIN" --allow-read $NET --allow-write --allow-clock --allow-random --allow-env "$ORIEL/voice.cx"
run nokernel "$CX_BIN" --allow-read $NET --allow-write --allow-clock --allow-random --allow-env "$ORIEL/nokernel.cx"
run diff     "$CX_BIN" --allow-read --allow-write "$ORIEL/diff.cx"

kill "$SRV" 2>/dev/null || true
if [ "$fail" -eq 0 ]; then
  echo "oriel-real: OK — drive + keys + voice + nokernel + diff green against $ORIEL"
fi
exit "$fail"
