#!/bin/sh
# reference/connectors/bulk-export/scenario/run.sh — the bulk-export connector,
# driven end to end against crm-rest's in-tree CRM over a real socket
# (composition.md §3.3; connector.md §12.3; reference/connectors/README.md
# §5.1, §5.2; RULED: COMP-1, WF-18, CK-6).
#
# THE GRADING UNIT. `tools/verify-examples.sh` runs this from its own
# directory with $CX bound to the binary it measured, and passes when the
# merged stdout+stderr equals expected.txt byte for byte. Each command's exit
# code is echoed into the output, so a refusal is an asserted answer.
#
# WHAT RUNS:
#   1. `cx tools export` over the feature document — the agent surface: one
#      tool descriptor per verb, each carrying the verb's [summary];
#   2. crm-rest's mock/crm.cx, booted on 127.0.0.1:8802 — the port
#      deploy/sandbox.cx binds, one crm-rest's own scenario never uses — and
#      polled until it answers;
#   3. `cx secrets put` seals the one fictional bearer into the sandbox
#      deployment's `sealed` provider, from stdin, never from argv (SEC-1);
#   4. `cx flow validate` over export.flow.cx — the ordering as a DOCUMENT:
#      its three acts resolve through env.cx to the package's verbs (host.cx),
#      and the words it uses are the closed vocabulary's, `until` among them;
#   5. `cx flow run` over export.flow.cx — the SAME three verbs ordered by the
#      flow document, over the socket: submit (the pivot), the `until` polling
#      the job to ready under its own bound, its durable `every=` wait between
#      iterations, and the download of three rows over three pages; the
#      command line is re-run until the record is terminal (the local runner's
#      liveness, flow.md §4.15) and the record is printed once;
#   6. the mock's own export counters — how many jobs, polls and file
#      requests actually reached it.
#
# The acts are the connector's verbs and they dial: each runs under this
# process's grant, narrowed by its own [effects], never by the runner's
# `[effects [read] [write] [clock]]` (cx-home/cx-platform-flow#12 (a),
# RULED: BEX-1). The deadline's expiry and a download used out of order are
# graded by the acceptance fixtures (bulk-export.test.cxd, 004 and 008),
# hermetically, over the mock's recorded answers.
#
# THE GRANT IS EXACT: --allow-net=127.0.0.1:8802, and --allow-read=.. is the
# package directory (host.cx reads the feature and deployment documents).
# No document carries a credential value (I-5), and the transcript prints
# none — only ids, states, counts, statuses and codes (§5.2).
set -u
CX="${CX:-cx}"
# The fixture master key: 32 bytes as 64 hex digits, handed to every process
# below through the variable the deployment's key-from= row names. It is this
# scenario's test key and guards nothing but its own fixture.
export CX_SANDBOX_MASTER_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
PORT=8802
BASE="http://127.0.0.1:$PORT"
STATE="$(mktemp -d "${TMPDIR:-/tmp}/bulk-export-scenario.XXXXXX")"
LOG="$STATE/mock.log"

say() { printf '%s\n' "${1-}"; }

say '$ cx tools export ../bulk-export.feature.cxd     # the agent surface'
TOOLS="$("$CX" tools export ../bulk-export.feature.cxd 2>&1)"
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
trap 'kill "$SRV" 2>/dev/null; rm -rf "$STATE" ./var' EXIT

# Readiness, with a failure arm (#1477): 120 s at 0.2 s a turn, stopping the
# moment the mock answers or dies. The `scenario-wait-ready:` prefix is the
# daemon-start-under-load signature verify-examples re-runs once, serially.
i=0
until curl -s -m 1 -o /dev/null "$BASE/__ping__"; do
	if ! kill -0 "$SRV" 2>/dev/null; then
		say "scenario-wait-ready: crm-rest/mock/crm.cx died before it answered $BASE/__ping__"
		cat "$LOG"
		exit 1
	fi
	i=$((i + 1))
	if [ "$i" -ge "${CX_SCENARIO_READY_TURNS:-600}" ]; then
		say "scenario-wait-ready: $BASE/__ping__ never answered"
		cat "$LOG"
		exit 1
	fi
	sleep 0.2
done

say
say '$ cx secrets put HANDLE --deployment ../deploy/sandbox.cx   # the bearer sealed, from stdin'
rm -rf ./var && mkdir ./var
printf '%s' north-bearer | "$CX" secrets put handle:crm/export-sandbox/north-bearer \
	--deployment ../deploy/sandbox.cx --allow-read --allow-write --allow-env --allow-random 2>&1
say "exit=$?"

say
say '$ cx flow validate export.flow.cx --env env.cx   # the ordering, as a document'
"$CX" flow validate export.flow.cx --env env.cx --allow-read=.. 2>&1
say "exit=$?"


say
say '$ cx flow run export.flow.cx --env env.cx --journal file://var/flow/   # the same verbs, ordered by the flow'
# The LOCAL runner's liveness is "whatever runs next over this journal"
# (flow.md §4.15, RULED: 1313-b): an invocation performs what is due and
# exits, the `until`'s `every=1s` wait is a durable `sched` timer in the
# journal, and the next invocation of the SAME command line re-arms it, fires
# it once it is due, and resumes the run (the run id is derived from the
# args). So the scenario re-runs the command line until the record is
# terminal — bounded, like every wait here — and prints the record once.
# The acts are the connector's verbs, and they dial: each runs under THIS
# process's grant, narrowed by its own [effects] (cx-platform-flow#12 (a),
# RULED: BEX-1), never under the runner's [effects [read] [write] [clock]].
FLOW_GRANTS="--allow-read=.. --allow-write=. --allow-env --allow-clock --allow-net=127.0.0.1:$PORT"
run_flow() {
	# shellcheck disable=SC2086 # the grants are separate words by design
	"$CX" flow run export.flow.cx --env env.cx --journal file://var/flow/ \
		--actor=principal:example $FLOW_GRANTS --kind=contacts 2>&1
}
OUT="$(run_flow)"
ID="$(printf '%s\n' "$OUT" | sed -n "s/^\[flow-run id='*\([^ ']*\).*/\1/p" | head -n 1)"
REC=''
n=0
while [ "$n" -lt 40 ]; do
	# shellcheck disable=SC2086
	REC="$("$CX" flow status --journal file://var/flow/ "$ID" $FLOW_GRANTS 2>&1)"
	printf '%s' "$REC" | grep -q '^\[flow-run [^[]*status=:running' || break
	sleep 1
	OUT="$(run_flow)"
	n=$((n + 1))
done
# The one instant the record carries — the until's `fired-at=`, when its
# last iteration's timer fired — is the wall clock's, and the transcript
# prints none (README §5.2); every other fact in the record is stable.
REC="$(printf '%s\n' "$REC" | sed 's/ fired-at=[^] ]*//g')"
printf '%s\n' "$REC" | "$CX" fmt 2>/dev/null || printf '%s\n' "$REC"
printf '%s' "$REC" | grep -q '^\[flow-run [^[]*status=:done'
say "exit=$?"

say
say '$ curl /__exports__                              # what reached the CRM'
say "$(curl -s -m 5 "$BASE/__exports__")"

kill "$SRV" 2>/dev/null
wait "$SRV" 2>/dev/null
say
say 'exit=0'
