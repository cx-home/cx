#!/bin/sh
# reference/connectors/crm-rest/scenario/run.sh — the crm-rest connector,
# RUN BY THE REAL XAP HOST end to end against its in-tree CRM over a real
# socket (reference/connectors/README.md §2.1, §5.1, §5.2; connector.md §13.2;
# RULED: 1430-f, 1466-a, KIT-4, KIT4-1, KIT4-2, KIT4-3, SEC-1).
#
# THE GRADING UNIT. `tools/verify-examples.sh` runs this from its own
# directory with $CX bound to the binary it measured, and passes when the
# merged stdout+stderr equals expected.txt byte for byte. Each command's exit
# code is echoed into the output, so a refusal is an asserted answer.
#
# WHAT RUNS — and every line of the transcript is what the HOST observes
# (KIT4-1): the acks of its ingress, its readout, the audit records on its
# journal, and the mock's own counter.
#   1. `cx tools export` over the feature document — the agent surface: one
#      tool descriptor per verb, each carrying the verb's [summary];
#   2. mock/crm.cx, booted on 127.0.0.1:8801 — the port deploy/sandbox.cx
#      binds — and polled until it answers;
#   3. `cx secrets put` seals the four fictional test VALUES — from stdin,
#      never from argv — into the sandbox deployment's `sealed` provider
#      (./var/crm-sandbox.sealed, AES-256-GCM under the fixture master key
#      CX_SANDBOX_MASTER_KEY) and the two production handles into the
#      production one (under CX_PRODUCTION_MASTER_KEY); `cx secrets list`
#      shows the handles and nothing else (SEC-1);
#   4. the distribution pipeline: publish.cx seals, signs and publishes
#      crm-rest@1.0.0 into this run's file:// registry (CX_REGISTRY), and
#      install.cx installs crm-rest.xap.cx under each BINDING — the sandbox,
#      the production, and a copy of production raising a bound — as the
#      document a host boots;
#   5. the DEPLOYMENT HOST, `[$xap:host]` (host.cx), ONE PER TENANT (KIT4-2):
#      tenant-south's host takes 21 list-orders acts through POST /intent —
#      each a walk of three pages, every page a call its 60-a-minute window
#      counts — and the 21st is refused; then tenant-north's host takes every
#      verb — the four list verbs, the create (a 429 and its Retry-After,
#      then 201), the 503-twice probe, a list-orders — and answers its readout
#      at GET /surface/crm-rest. A LIST ACT WALKS EVERY PAGE (WALK-1): the
#      package's `apply` performs an observe verb as the kit's walk under the
#      one stop rule, `[seen]` and `max-pages=`, and the one act as one call,
#      so the journal records three pages for list-contacts (:absent), two
#      for list-events, three for list-orders and list-audit (:empty). Each
#      host boots the binding itself: it binds the audit sink on the
#      deployment's own file:// journal, opens the keystore in the SERVED
#      profile and opens the connector for its tenant, so every credential
#      resolves by HANDLE through the seam — an authz check for
#      cx-platform/connector, a [secret-resolved] record, the value CONSUMED
#      by the http adapter (cxdm.md §12.3; no --allow-secret-reveal anywhere);
#   6. audit.cx reads the host's journal after both hosts have exited: per
#      tenant the record counts and the resolutions, and one [outbound] line
#      per act — tenant-north's every one, and every refused one;
#   6a. library.cx — THE LIBRARY FACE (WALK-1, I-11): a program calls the
#      same `apply` with a `$host` of its own and prints what each list act
#      ANSWERS — its pages and every item on them — the list the host walked;
#   6b. a host over sandbox-bounded.cx (`[bounds max-pages=2]` on crm-api):
#      `max-pages=` caps the host's walk as it caps the library's, so the
#      contacts act answers CXER6302 — never a clipped list (I-6) — and the
#      journal records the two pages it walked;
#   6c. two hosts over sandbox-vendor.cx, whose VENDOR window is six calls
#      (BUDGET-1): tenant-north's host spends six and refuses its third
#      contacts walk, then tenant-south's host, in the same minute against
#      the same mock, spends six of its OWN — the window is the host
#      process's under one host per tenant;
#   7. the PRODUCTION host (nothing dials: its hosts are reserved names) boots
#      for tenant-north, and REFUSES AT BOOT for tenant-south, which the
#      production binding binds no credential (CXER6309), and for the raised
#      copy (CXER6300) — every refusal listed, the socket never bound (KIT4-3);
#   8. the mock's own mint counter — one token per tenant per process that
#      dials it (each host and the library face), re-used within it.
#
# Discovery, the token cadence, validate and the wire probe are library
# facts, not host observations: crm-rest.test.cxd grades them (008, 005,
# 011, 012). The deployment-bound walk (page-bound=2) is connector-138.
#
# THE GRANTS ARE EXACT: --allow-net=127.0.0.1:8801 for the mock and the
# listener's own port for each host — a bare --allow-net does not reach
# loopback (net.md §4.5). No document carries a value (I-5), and the
# transcript prints none — only receipts, handles, acks, statuses, counts,
# byte totals of the mock's fixed bodies, and codes (§5.2).
set -u
CX="${CX:-cx}"
# The two fixture master keys: 32 bytes each, as 64 hex digits, handed to every
# process below through the variables the deployments' key-from= rows name.
# They are this scenario's test keys and guard nothing but its own fixtures.
export CX_SANDBOX_MASTER_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
export CX_PRODUCTION_MASTER_KEY=1f1e1d1c1b1a191817161514131211100f0e0d0c0b0a09080706050403020100
PORT=8801
BASE="http://127.0.0.1:$PORT"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/crm-rest-scenario.XXXXXX")"
LOG="$STATE/mock.log"
export CX_REGISTRY="file://$STATE/registry"
# the publisher this run accepts (cx-platform-xap#33, DESIGN-33 §2): publish.cx
# writes its DID here; install.cx passes it as OPTS.publishers, and every bare
# `pkg:name@ver` load reads it (distribution spec §3, §6.2).
export CX_PKG_PUBLISHERS="$STATE/publishers.cxd"
HPID=

say() { printf '%s\n' "${1-}"; }

say '$ cx tools export ../crm-rest.feature.cxd        # the agent surface'
TOOLS="$("$CX" tools export ../crm-rest.feature.cxd 2>&1)"
rc=$?
printf '%s\n' "$TOOLS" | grep -o '"readOnlyHint":[a-z]*\|"description":"[^"]*"\|"name":"[^"]*"' |
	awk -F'":' '
		/^"readOnlyHint/ { ro = $2 }
		/^"description/  { d = substr($0, 16, length($0) - 16) }
		/^"name/         { n = substr($0, 9, length($0) - 9); printf "tool %s read-only=%s\n  %s\n", n, ro, d }'
say "exit=$rc"

CX_CRM_PORT=$PORT CX_CRM_STATE="$STATE" "$CX" \
	--allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	../mock/crm.cx > "$LOG" 2>&1 < /dev/null &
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
wait_ready "$SRV" "$BASE/__ping__" "$LOG" mock/crm.cx
case $? in
1) say "scenario-wait-ready: mock/crm.cx died before it answered $BASE/__ping__"; cat "$LOG"; exit 1 ;;
2) exit 1 ;;
esac

say
say '$ cx secrets put HANDLE --deployment ...        # the values sealed, each from stdin'
rm -rf ./var && mkdir ./var
seal() { # seal DEPLOYMENT HANDLE VALUE
	printf '%s' "$3" | "$CX" secrets put "$2" --deployment "$1" \
		--allow-read --allow-write --allow-env --allow-random 2>&1
	say "exit=$?"
}
seal ../deploy/sandbox.cx handle:crm/sandbox/north-client north-secret
seal ../deploy/sandbox.cx handle:crm/sandbox/south-client south-secret
seal ../deploy/sandbox.cx handle:crm/sandbox/north-bearer north-bearer
seal ../deploy/sandbox.cx handle:crm/sandbox/south-bearer south-bearer
seal ../deploy/production.cx handle:crm/production/north-client production-north-secret
seal ../deploy/production.cx handle:crm/production/north-bearer production-north-bearer

say
say '$ cx secrets list crm --deployment ../deploy/sandbox.cx   # handles, never a value'
"$CX" secrets list crm --deployment ../deploy/sandbox.cx --allow-read 2>&1
say "exit=$?"

say
say '$ cx publish.cx REGISTRY                         # crm-rest@1.0.0 sealed, signed, published'
mkdir -p "$STATE/registry"
OUT="$("$CX" --allow-read --allow-write --allow-random --allow-env publish.cx "$STATE/registry" 2>&1)"
rc=$?
say "$OUT"
say "exit=$rc"

say
say '$ cx install.cx BINDING REGISTRY OUT             # crm-rest.xap.cx installed under each binding'
install() { # install BINDING NAME
	OUT="$("$CX" --allow-read --allow-write --allow-env install.cx "$1" "$STATE/registry" "$STATE/$2.xap.cxd" 2>&1)"
	rc=$?
	say "$OUT"
	say "exit=$rc"
}
install ../deploy/sandbox.cx sandbox
install ../deploy/production.cx production
install production-raised.cx raised
install sandbox-bounded.cx bounded
install sandbox-vendor.cx vendor

# host DOC TENANT HPORT — boot one deployment host for one tenant, in the
# background, and wait until its listener answers GET /features. A host
# that refuses its boot exits with the [boot … refused=] line host.cx
# prints; that line IS the answer, and no socket was bound.
host() {
	"$CX" --allow-read --allow-write --allow-env --allow-clock \
		--allow-net="127.0.0.1:$PORT" --allow-net="127.0.0.1:$3" \
		host.cx "$STATE/$1.xap.cxd" "$STATE/store-$1-$2" "$3" "$2" > "$STATE/host-$1-$2.log" 2>&1 < /dev/null &
	HPID=$!
	wait_ready "$HPID" "http://127.0.0.1:$3/features" "$STATE/host-$1-$2.log" host.cx
	case $? in
	0) say "GET /features  $(curl -s -m 5 "http://127.0.0.1:$3/features")"; return 0 ;;
	1) wait "$HPID"; rc=$?; grep -v '^cx-xap host:' "$STATE/host-$1-$2.log"; say "exit=$rc"; HPID=; return 1 ;;
	*) return 2 ;;
	esac
}
stop() { kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null; HPID=; }
act() { # act HPORT ACT — one act through the host's ingress; the ack, on one line
	curl -s -m 60 -X POST -H 'Content-Type: application/cx' --data-binary "$2" "http://127.0.0.1:$1/intent"
	printf '\n'
}
OP="actor='agent:crm-operator'"

say
say '$ cx host.cx sandbox tenant-south               # one host per tenant; 21 list walks through POST /intent'
host sandbox tenant-south 8811 || exit 1
n=0
while [ "$n" -lt 21 ]; do
	act 8811 "[event $OP [do 'crm-rest/list-orders']]"
	n=$((n + 1))
done | sort | uniq -c | awk '{ c = $1; $1 = ""; printf "%3d ×%s\n", c, $0 }'
stop

say
say '$ cx host.cx sandbox tenant-north               # every verb through POST /intent, then the readout'
host sandbox tenant-north 8812 || exit 1
act 8812 "[event $OP [do 'crm-rest/list-contacts']]"
act 8812 "[event $OP [do 'crm-rest/list-events']]"
act 8812 "[event $OP [do 'crm-rest/list-orders']]"
act 8812 "[event $OP [do 'crm-rest/list-audit']]"
act 8812 "[event $OP [do 'crm-rest/create-contact' [email 'dana@example.test'] [name 'Dana']]]"
act 8812 "[event $OP [do 'crm-rest/probe-flaky']]"
act 8812 "[event $OP [do 'crm-rest/list-orders']]"
say "GET /surface/crm-rest  $(curl -s -m 5 http://127.0.0.1:8812/surface/crm-rest)"
stop

say
say '$ cx audit.cx ../deploy/sandbox.cx TENANT...    # the host journal, read after the hosts exited'
OUT="$("$CX" --allow-read --allow-write audit.cx ../deploy/sandbox.cx tenant-south tenant-north 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx library.cx ../deploy/sandbox.cx tenant-north # the library face: what apply answers a program'
OUT="$("$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	library.cx ../deploy/sandbox.cx tenant-north 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx host.cx sandbox-bounded tenant-north       # [bounds max-pages=2] caps the host walk too'
host bounded tenant-north 8816 || exit 1
act 8816 "[event $OP [do 'crm-rest/list-contacts']]"
act 8816 "[event $OP [do 'crm-rest/list-events']]"
stop
OUT="$("$CX" --allow-read --allow-write audit.cx sandbox-bounded.cx tenant-north 2>&1)"
rc=$?
printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
say "exit=$rc"

say
say '$ cx host.cx sandbox-vendor TENANT              # a vendor window of six: each host spends its own'
host vendor tenant-north 8817 || exit 1
act 8817 "[event $OP [do 'crm-rest/list-contacts']]"
act 8817 "[event $OP [do 'crm-rest/list-contacts']]"
act 8817 "[event $OP [do 'crm-rest/list-contacts']]"
stop
host vendor tenant-south 8818 || exit 1
act 8818 "[event $OP [do 'crm-rest/list-contacts']]"
act 8818 "[event $OP [do 'crm-rest/list-contacts']]"
act 8818 "[event $OP [do 'crm-rest/list-contacts']]"
stop

say
say '$ cx host.cx production TENANT                  # the production binding: boots, or refuses at boot'
host production tenant-north 8813 && stop
host production tenant-south 8814 && stop
host raised tenant-north 8815 && stop

say
say '$ curl /__mints__                                # the mock counts every token it minted'
say "$(curl -s -m 5 "$BASE/__mints__")"

kill "$SRV" 2>/dev/null
wait "$SRV" 2>/dev/null
say
say 'exit=0'
