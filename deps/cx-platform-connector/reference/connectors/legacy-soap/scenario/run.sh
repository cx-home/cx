#!/bin/sh
# reference/connectors/legacy-soap/scenario/run.sh — the legacy-soap connector
# end to end against the in-tree order service on loopback
# (reference/connectors/README.md §2.5, §5.1, §5.5; connector.md §3.12;
# RULED: 1430-f, 1430-c, SEC-1).
#
# THE GRADING UNIT. `make scenarios` here and the front door's
# `verify-examples` run this from its own directory with $CX bound to the
# binary they measured, and it passes when the merged stdout+stderr equals
# expected.txt byte for byte. Each command's exit code is echoed into the
# output, so a refusal is an asserted answer.
#
# WHAT RUNS — every step its own `cx` process over ONE file:// store
# (./var/store) the audit sink is bound on:
#   1. mock/soap.cx, booted on 127.0.0.1:8841 — the port the sandbox binding
#      names; it verifies every request's UsernameToken digest itself;
#   2. walk.cx — list-orders: the body cursor walked, two pages of two, each
#      request carrying a digest token built from the SEALED credential;
#   3. place.cx — place-order: a soap:Client Fault behind a 500, classified by
#      the fault and NOT retried;
#   4. curl /__placed__ — the service's own count: the act reached it ONCE;
#   5. describe.cx — the WSDL at ?wsdl, read by the codec;
#   6. ingest.cx — the WSDL to a package skeleton, no network;
#   7. audit.cx — one record per call: the endpoint and the action as the
#      subject, the [soap] detail, and no envelope, token or password.
#
# THE GRANTS. `--allow-net=127.0.0.1:8841` is the one socket; `--allow-write`
# is the store and the sealed key; `--allow-random` and `--allow-subprocess`
# seal the credential under a mode-0600 fixture key. No document carries a
# value (I-5), and the transcript prints none — no nonce, no digest, no
# MessageID, no instant (README §5.2).
set -u
CX="${CX:-cx}"
PORT=8841
BASE="http://127.0.0.1:$PORT"
LOG="$(mktemp "${TMPDIR:-/tmp}/legacy-soap-mock.XXXXXX")"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/legacy-soap-state.XXXXXX")"
GRANTS="--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net=127.0.0.1:$PORT"

say() { printf '%s\n' "${1-}"; }
step() { # step LABEL PROGRAM — one process, its answer and its exit
	say
	say "$1"
	OUT="$("$CX" $GRANTS "$2" 2>&1)"
	rc=$?
	printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
	say "exit=$rc"
}

rm -rf ./var && mkdir ./var
CX_SOAP_PORT=$PORT CX_SOAP_STATE="$STATE" "$CX" --allow-read --allow-write --allow-env --allow-net="127.0.0.1:$PORT" \
	../mock/soap.cx > "$LOG" 2>&1 < /dev/null &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; rm -rf ./var "$LOG" "$STATE"' EXIT

# Readiness, with a failure arm (#1477): stopping the moment the mock answers
# or dies. The `scenario-wait-ready:` prefix is the daemon-start-under-load
# signature verify-examples re-runs once, serially.
i=0
until curl -s -m 1 -o /dev/null "$BASE/__ping__"; do
	if ! kill -0 "$SRV" 2>/dev/null; then
		say "scenario-wait-ready: mock/soap.cx died before it answered $BASE/__ping__"; cat "$LOG"; exit 1
	fi
	i=$((i + 1))
	if [ "$i" -ge "${CX_SCENARIO_READY_TURNS:-600}" ]; then
		say "scenario-wait-ready: mock/soap.cx never answered $BASE/__ping__"; cat "$LOG"; exit 1
	fi
	sleep 0.2
done
say '$ cx ../mock/soap.cx                            # the fictional order service, on loopback'
say 'service listening'

step '$ cx walk.cx                                    # list-orders: the body cursor, two pages' walk.cx
step '$ cx place.cx                                   # place-order: a Fault behind a 500' place.cx
say
say '$ curl /__placed__                               # how often the act reached the service'
say "placed=$(curl -s -m 5 "$BASE/__placed__")"
step '$ cx describe.cx                                # discovery is the WSDL' describe.cx
step '$ cx ingest.cx                                  # the WSDL to a package skeleton' ingest.cx
step '$ cx audit.cx                                   # what the calls recorded, read back' audit.cx

say
say 'exit=0'
