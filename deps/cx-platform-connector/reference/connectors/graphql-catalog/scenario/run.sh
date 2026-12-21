#!/bin/sh
# reference/connectors/graphql-catalog/scenario/run.sh — the graphql-catalog
# connector end to end against the in-tree catalog on loopback
# (reference/connectors/README.md §2.6, §5.1, §5.5; connector.md §3.11;
# RULED: 1430-f, 1430-c).
#
# THE GRADING UNIT. `make scenarios` here and the front door's
# `verify-examples` run this from its own directory with $CX bound to the
# binary they measured, and it passes when the merged stdout+stderr equals
# expected.txt byte for byte. Each command's exit code is echoed into the
# output, so a refusal is an asserted answer.
#
# WHAT RUNS — every step its own `cx` process over ONE file:// store
# (./var/store) the audit sink is bound on, so audit.cx reads back what the
# earlier processes recorded:
#   1. mock/catalog.cx, booted on 127.0.0.1:8831 — the port the sandbox
#      binding names;
#   2. walk.cx — list-products: the connection walked, two pages of two, the
#      second stopped :absent where hasNextPage is false;
#   3. colours.cx — list-colours: a 200 whose BODY is the failure, classified
#      by its extensions.code, not retryable, the 200 kept beside it;
#   4. add.cx — add-product: one mutation, the name a variable;
#   5. describe.cx — introspection as discovery, read by the codec, bounded;
#   6. ingest.cx — the shipped SDL to a package skeleton, no network;
#   7. audit.cx — one record per call: the endpoint and the operation as the
#      subject, and the [graphql] detail with no query text and no variables.
#
# THE GRANTS. `--allow-net=127.0.0.1:8831` is the one socket; `--allow-write`
# is the store and the sealed key; `--allow-random` and `--allow-subprocess`
# seal the API key under a mode-0600 fixture key. No document carries a
# value (I-5), and the transcript prints none — only counts, ids the DATA
# fixes, codes and names, never an instant a clock wrote (README §5.2).
set -u
CX="${CX:-cx}"
PORT=8831
BASE="http://127.0.0.1:$PORT"
LOG="$(mktemp "${TMPDIR:-/tmp}/graphql-catalog-mock.XXXXXX")"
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
CX_CATALOG_PORT=$PORT "$CX" --allow-env --allow-net="127.0.0.1:$PORT" \
	../mock/catalog.cx > "$LOG" 2>&1 < /dev/null &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; rm -rf ./var "$LOG"' EXIT

# Readiness, with a failure arm (#1477): stopping the moment the mock answers
# or dies. The `scenario-wait-ready:` prefix is the daemon-start-under-load
# signature verify-examples re-runs once, serially.
i=0
until curl -s -m 1 -o /dev/null "$BASE/__ping__"; do
	if ! kill -0 "$SRV" 2>/dev/null; then
		say "scenario-wait-ready: mock/catalog.cx died before it answered $BASE/__ping__"; cat "$LOG"; exit 1
	fi
	i=$((i + 1))
	if [ "$i" -ge "${CX_SCENARIO_READY_TURNS:-600}" ]; then
		say "scenario-wait-ready: mock/catalog.cx never answered $BASE/__ping__"; cat "$LOG"; exit 1
	fi
	sleep 0.2
done
say '$ cx ../mock/catalog.cx                         # the fictional catalog, on loopback'
say 'catalog listening'

step '$ cx walk.cx                                    # list-products: the connection, two pages' walk.cx
step '$ cx colours.cx                                 # list-colours: a 200 carrying the failure' colours.cx
step '$ cx add.cx                                     # add-product: one mutation, the name a variable' add.cx
step '$ cx describe.cx                                # discovery is introspection' describe.cx
step '$ cx ingest.cx                                  # the shipped SDL to a package skeleton' ingest.cx
step '$ cx audit.cx                                   # what the calls recorded, read back' audit.cx

say
say 'exit=0'
