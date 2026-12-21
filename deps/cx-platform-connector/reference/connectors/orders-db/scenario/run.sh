#!/bin/sh
# reference/connectors/orders-db/scenario/run.sh — the orders-db connector's
# incremental sync, end to end over a real sqlite file: seed, two capture
# runs, one live read (reference/connectors/README.md §2.2, §5.1, §5.5; sync.md
# §3.1, §2.4, §4.4; RULED: SYNC-2, SYNC-4, SYNC-9, ODB-1, 1430-f).
#
# THE GRADING UNIT. `make scenarios` here and the front door's
# `verify-examples` run this from its own directory with $CX bound to the
# binary they measured, and it passes when the merged stdout+stderr equals
# expected.txt byte for byte. Each command's exit code is echoed into the
# output, so a refusal is an asserted answer.
#
# WHAT RUNS — every step its own `cx` process over ONE file:// store
# (./var/store, the journal attached to it), so a run can only know where the
# last one stopped by reading the committed watermark back off its stream:
#   1. mock/orders-seed.cx writes the order book into ./var/orders.db — three
#      orders, o-2 and o-3 sharing an instant; no service, no port;
#   2. capture.cx — run ONE: the source opened through the kit (the URL sealed
#      behind the gateway's credential handle, mock/orders-host.cx), the
#      statement's two-row walk, three creates, the watermark committed at
#      max(updated_at) − overlap = 09:25 by one compare-and-swap append;
#   3. change.cx — the source changes: o-2's total and stamp, at 10:00;
#   4. capture.cx — run TWO starts from the committed 09:25, reads what its
#      since slot admits (o-2 and o-3), emits ONE change, suppresses o-3 by
#      its content address, and commits 09:55;
#   5. live.cx — the one live read: a `live` view over the adapter stream
#      `orders-db/orders` answers the four changes in order and the book they
#      fold (each order's latest state), beside the source's status;
#   6. audit.cx — the file:// journal read back after every process exited:
#      one [audit module=sync] record per run with both cursors and the
#      counts, and the watermark stream's two entries.
#
# THE GRANTS. `--allow-net` is sync:open's and sync:run's §6.5 capability —
# the kind=db gateway over sqlite dials no socket; `--allow-write` is the file
# and the store; `--allow-random` and `--allow-subprocess` seal the URL under a
# mode-0600 fixture key; `--allow-eval` is live's quoted planar execution. No
# document carries a value (I-5), and the transcript prints none — only
# counts, cursors the DATA fixes, codes and names, never an instant a clock
# wrote (§5.2).
set -u
CX="${CX:-cx}"
GRANTS='--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net'

say() { printf '%s\n' "${1-}"; }
step() { # step LABEL PROGRAM [extra-grants] — one process, its answer and its exit
	say
	say "$1"
	OUT="$("$CX" $GRANTS ${3-} "$2" 2>&1)"
	rc=$?
	printf '%s\n' "$OUT" | "$CX" fmt 2>/dev/null || printf '%s\n' "$OUT"
	say "exit=$rc"
}

trap 'rm -rf ./var' EXIT
rm -rf ./var && mkdir ./var

say '$ cx ../mock/orders-seed.cx                     # the order book, a sqlite file'
OUT="$("$CX" --allow-read --allow-write ../mock/orders-seed.cx 2>&1)"
rc=$?
say "$OUT"
say "exit=$rc"

step '$ cx capture.cx                                 # run one: every order is a create' capture.cx
step '$ cx change.cx                                  # the source changes o-2' change.cx
step '$ cx capture.cx                                 # run two: from the committed cursor, one change' capture.cx
step '$ cx live.cx                                    # the one live read over the adapter stream' live.cx --allow-eval
step '$ cx audit.cx                                   # what the runs recorded, read back' audit.cx

say
say 'exit=0'
