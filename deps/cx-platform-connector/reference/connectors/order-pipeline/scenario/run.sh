#!/bin/sh
# reference/connectors/order-pipeline/scenario/run.sh — the integration
# example, RUN BY THE REAL XAP HOST end to end: two in-tree mock systems, one
# journal with an embedded fabric composed over it, seven steps and a
# compensating second run, every step an act through the host's ingress
# (reference/connectors/README.md §2.3, §5.1, §5.2; connector.md §3.18, §13.2;
# RULED: OPXAP-1, KIT-4, KIT4-1, KIT4-2, 1430-f, 1430-e, CK-6, PIVOT-2).
#
# THE GRADING UNIT. `tools/verify-examples.sh` runs this from its own
# directory with $CX bound to the binary it measured, and passes when the
# merged stdout+stderr equals expected.txt byte for byte. Each command's exit
# code is echoed into the output, so a refusal is an asserted answer.
#
# WHAT RUNS — and every line after the validation is what the HOST observes
# (KIT4-1): the acks of its ingress, its readout, and the acts, messages and
# records on its journal.
#   1. `cx tools export` over the order-events feature — the agent surface:
#      one tool per verb, each carrying its [summary], `consume` the one
#      read-only verb;
#   2. crm-rest's mock/crm.cx, booted on 127.0.0.1:8803 — the port
#      deploy/sandbox.cx binds and neither crm-rest's (8801) nor bulk-export's
#      (8802) scenario uses — and polled until it answers;
#   3. orders-db's own seed (mock/orders-seed.cx) writes the order book into
#      ./var/orders.db: no service, no port;
#   4. `cx secrets put` seals the CRM's client secret and bearer and the order
#      book's sqlite URL into the sandbox deployment's two `sealed` providers,
#      from stdin, never from argv (SEC-1);
#   5. the distribution pipeline: publish.cx seals, signs and publishes the
#      three packages — crm-rest, orders-db and order-pipeline (the package
#      carrying order-events, RULED: FDISP-1) — into this run's
#      file:// registry (CX_REGISTRY);
#   6. `cx flow validate` over order-pipeline.flow.cx — the ordering as a
#      DOCUMENT, its acts imported through `pkg:` from those three packages
#      (env.cx), so each resolver row carries its verb's `effect=` as the
#      feature declares it (RULED: PIVOT-2): the two reads before the pivot are
#      `effect=observe` and owe no compensator, and the document is valid;
#   7. install.cx installs order-pipeline.xap.cx under the sandbox binding as
#      the document a host boots;
#   8. the DEPLOYMENT HOST, `[$xap:host]` (host.cx), for tenant-north: it boots
#      the binding — one `file://` journal, the embedded fabric over it, the
#      audit sink on it, the keystore SERVED, every [connector] row opened —
#      and takes the flow's steps in the document's order through POST
#      /intent. Run 1, a large order: the two reads, the finance decision (the
#      operator plays the admitted principal), the order event, its read-back,
#      the contact committed (the CRM's first-attempt 429 and its Retry-After
#      absorbed by the kit), the committed event. Run 2, a small order whose
#      commit FAILS: the two reads, the event and its read-back, the CRM
#      refuses the contact 422 — the pivot never commits — and the one act
#      before it is reversed by its verb's compensator, `retract`: a tombstone
#      on the same subject carrying `[compensates stream= seq= hash=]`. Then
#      the order-events readout at GET /surface/order-events;
#   9. audit.cx reads the host's journal after it has exited: the acts it
#      committed, the bus stream, and the ONE audit stream every connector
#      record of all three kinds and every credential resolution landed on;
#  10. deploy/production.cx read, not opened — its order-events gateway binds
#      a served fabric and deploy/nats-bridge.config.cx the NATS bridge,
#      DECLARED and never booted (design document flag 7 is the owner's);
#  11. the mock's own count of the tokens it minted.
#
# The flow document's RUN — the runner performing each act, the offer and its
# ladder, the bounded re-attempt, the reverse-order compensation passing the
# reads by — is graded by the acceptance fixtures (order-pipeline.test.cxd),
# hermetically; this transcript is the same verbs performed by the host over
# the live mock, a real sqlite file and the deployment's own fabric.
#
# THE GRANTS ARE EXACT: --allow-net=127.0.0.1:8803 for the mock and the
# listener's own port for the host — a bare --allow-net does not reach
# loopback (net.md §4.5). No document carries a credential value (I-5), and
# the transcript prints none.
set -u
CX="${CX:-cx}"
# The fixture master key: 32 bytes as 64 hex digits, handed to every process
# below through the variable the deployment's key-from= row names. It is this
# scenario's test key and guards nothing but its own fixture.
export CX_SANDBOX_MASTER_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
PORT=8803
HPORT=8823
BASE="http://127.0.0.1:$PORT"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/order-pipeline-scenario.XXXXXX")"
LOG="$STATE/mock.log"
export CX_REGISTRY="file://$STATE/registry"
# the publisher this run accepts (cx-platform-xap#33, DESIGN-33 §2): publish.cx
# writes its DID here; install.cx passes it as OPTS.publishers, and every bare
# `pkg:name@ver` load reads it (distribution spec §3, §6.2).
export CX_PKG_PUBLISHERS="$STATE/publishers.cxd"
HPID=

say() { printf '%s\n' "${1-}"; }

say '$ cx tools export ../order-events.feature.cxd   # the agent surface'
TOOLS="$("$CX" tools export ../order-events.feature.cxd 2>&1)"
rc=$?
printf '%s\n' "$TOOLS" | grep -o '"readOnlyHint":[a-z]*\|"description":"[^"]*"\|"name":"[^"]*"' |
	awk -F'":' '
		/^"readOnlyHint/ { ro = $2 }
		/^"description/  { d = substr($0, 16, length($0) - 16) }
		/^"name/         { n = substr($0, 9, length($0) - 9); printf "tool %s read-only=%s\n  %s\n", n, ro, d }'
say "exit=$rc"

CX_CRM_PORT=$PORT CX_CRM_STATE="$STATE" "$CX" \
	--allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	../../crm-rest/mock/crm.cx > "$LOG" 2>&1 < /dev/null &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; [ -n "$HPID" ] && kill "$HPID" 2>/dev/null; rm -rf "$STATE" ./var' EXIT

# Readiness, with a failure arm (#1477): 120 s at 0.2 s a turn, stopping the
# moment the daemon answers or dies. The `scenario-wait-ready:` prefix is the
# daemon-start-under-load signature verify-examples re-runs once, serially.
wait_ready() { # wait_ready PID URL LOGFILE WHAT — 0 answered, 1 died, 2 never
	i=0
	until curl -s -m 1 -o /dev/null "$2"; do
		if ! kill -0 "$1" 2>/dev/null; then
			return 1
		fi
		i=$((i + 1))
		if [ "$i" -ge "${CX_SCENARIO_READY_TURNS:-600}" ]; then
			say "scenario-wait-ready: $4 never answered $2"
			cat "$3"
			return 2
		fi
		sleep 0.2
	done
	return 0
}
wait_ready "$SRV" "$BASE/__ping__" "$LOG" crm-rest/mock/crm.cx
case $? in
1) say "scenario-wait-ready: crm-rest/mock/crm.cx died before it answered $BASE/__ping__"; cat "$LOG"; exit 1 ;;
2) exit 1 ;;
esac

say
say '$ cx ../../orders-db/mock/orders-seed.cx        # the order book, a sqlite file'
rm -rf ./var && mkdir ./var
OUT="$("$CX" --allow-read --allow-write ../../orders-db/mock/orders-seed.cx 2>&1)"
rc=$?
printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx secrets put HANDLE --deployment ../deploy/sandbox.cx   # each value sealed, from stdin'
seal() { # seal HANDLE VALUE
	printf '%s' "$2" | "$CX" secrets put "$1" --deployment ../deploy/sandbox.cx \
		--allow-read --allow-write --allow-env --allow-random 2>&1
	say "exit=$?"
}
seal handle:crm/pipeline/north-client north-secret
seal handle:crm/pipeline/north-bearer north-bearer
seal handle:orders/pipeline/store 'sqlite://./var/orders.db'

say
say '$ cx publish.cx REGISTRY                         # the three packages sealed, signed, published'
mkdir -p "$STATE/registry"
OUT="$("$CX" --allow-read --allow-write --allow-random --allow-env publish.cx "$STATE/registry" 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx flow validate ../order-pipeline.flow.cx --env env.cx   # the ordering, as a document'
OUT="$("$CX" flow validate ../order-pipeline.flow.cx --env env.cx --allow-read --allow-env 2>&1)"
rc=$?
# The document's and each resolved def's content address are dropped: a
# transcript pins no hash (README §5.2).
printf '%s\n' "$OUT" | sed "s/ flow=[^ ]*//; s/ resolved=[^] ]*//g"
say "exit=$rc"

say
say '$ cx install.cx ../deploy/sandbox.cx REGISTRY OUT   # order-pipeline.xap.cx installed under the binding'
OUT="$("$CX" --allow-read --allow-write --allow-env install.cx ../deploy/sandbox.cx "$STATE/registry" "$STATE/sandbox.xap.cxd" 2>&1)"
rc=$?
say "$OUT"
say "exit=$rc"

act() { # act ACT — one act through the host's ingress; the ack, on one line
	curl -s -m 60 -X POST -H 'Content-Type: application/cx' --data-binary "$1" "http://127.0.0.1:$HPORT/intent"
	printf '\n'
}
OP="actor='agent:pipeline-operator'"
SINCE="'2026-09-13T00:00:00Z'"

say
say '$ cx host.cx sandbox tenant-north               # the seven steps and the wind-back, through POST /intent'
"$CX" --allow-read --allow-write --allow-env --allow-clock \
	--allow-net="127.0.0.1:$PORT" --allow-net="127.0.0.1:$HPORT" \
	host.cx "$STATE/sandbox.xap.cxd" "$STATE/store" "$HPORT" tenant-north > "$STATE/host.log" 2>&1 < /dev/null &
HPID=$!
wait_ready "$HPID" "http://127.0.0.1:$HPORT/features" "$STATE/host.log" host.cx
case $? in
0) say "GET /features  $(curl -s -m 5 "http://127.0.0.1:$HPORT/features")" ;;
1) wait "$HPID"; rc=$?; grep -v '^cx-xap host:' "$STATE/host.log"; say "exit=$rc"; exit 1 ;;
*) exit 1 ;;
esac
say '# run 1 — order o-1, 12000.00: the two reads, the decision, the event and its read-back, the pivot, the committed event'
act "[event $OP [do 'crm-rest/list-contacts' [updated-since $SINCE]]]"
act "[event $OP [do 'orders-db/list-orders' [since $SINCE]]]"
act "[event $OP [do 'order-events/approve' [order 'o-1'] [amount '12000.00'] [decision 'yes']]]"
act "[event $OP [do 'order-events/publish' [order 'o-1'] [tenant 'tenant-north'] [event 'placed']]]"
act "[event $OP [do 'order-events/consume' [order 'o-1'] [event 'placed']]]"
act "[event $OP [do 'crm-rest/create-contact' [email 'dana@example.test'] [name 'o-1']]]"
act "[event $OP [do 'order-events/publish' [order 'o-1'] [tenant 'tenant-north'] [event 'committed']]]"
say '# run 2 — order o-2, 250.00: the approval skipped (its when=), the pivot refused, the event retracted'
act "[event $OP [do 'crm-rest/list-contacts' [updated-since $SINCE]]]"
act "[event $OP [do 'orders-db/list-orders' [since $SINCE]]]"
act "[event $OP [do 'order-events/publish' [order 'o-2'] [tenant 'tenant-north'] [event 'placed']]]"
act "[event $OP [do 'order-events/consume' [order 'o-2'] [event 'placed']]]"
act "[event $OP [do 'crm-rest/create-contact' [email 'not-an-address'] [name 'o-2']]]"
act "[event $OP [do 'order-events/retract' [order 'o-2'] [tenant 'tenant-north'] [event 'placed']]]"
say "GET /surface/order-events  $(curl -s -m 5 "http://127.0.0.1:$HPORT/surface/order-events")"
kill "$HPID" 2>/dev/null
wait "$HPID" 2>/dev/null
HPID=

say
say '$ cx audit.cx ../deploy/sandbox.cx tenant-north   # the host journal, read after the host exited'
OUT="$("$CX" --allow-read --allow-write audit.cx ../deploy/sandbox.cx tenant-north 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx declared.cx                                 # the production binding, read and never opened'
OUT="$("$CX" --allow-read=.. declared.cx 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ curl /__mints__                                # the one machine token the CRM minted'
say "$(curl -s -m 5 "$BASE/__mints__")"

kill "$SRV" 2>/dev/null
wait "$SRV" 2>/dev/null
say
say 'exit=0'
