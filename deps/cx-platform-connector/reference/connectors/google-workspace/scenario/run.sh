#!/bin/sh
# reference/connectors/google-workspace/scenario/run.sh — the Sheets rung's
# scenario (cx-platform-connector#35) on the NETWORK-FREE LANE: the in-tree
# Google (../mock/google.cx, loopback 8811) answers as the discovery documents
# say Google does, and sheets.cx drives the package's own `apply` through it.
#
# THE GRADING UNIT. verify-examples runs this from its own directory with $CX
# bound to the binary it measured; the merged stdout+stderr must equal
# expected.txt byte for byte.
#
# WHAT RUNS
#   1. a fictional service account's key file is made for this run (an RSA key,
#      PKCS#8 PEM, in Google's JSON layout) — no key is ever committed — and
#      handed to the connector through the deployment's `env` provider and to
#      the mock, which verifies each assertion under its public half;
#   2. the mock boots and is polled until it answers;
#   3. sheets.cx: create, write 1,000 typed rows, read them back and compare
#      as CX values, append (the first append is a 429 RESOURCE_EXHAUSTED the
#      declared retry takes), share, delete, and a read of the deleted file;
#   4. drive.cx (#36): upload 192 KiB of every byte value, name it, list it
#      across Drive's pages, download it identical, export a Sheet as xlsx and
#      read it with cx-stdlib/xlsx, share, delete;
#   5. docs.cx (#37): a document created, a heading, a paragraph and a table of
#      100 records written in one back-to-front batch, read back as CX nodes
#      equal to what was written, deleted;
#   6. the mock's counts: one assertion per gateway per program — the token is
#      cached per (gateway, tenant) and re-used (connector.md §3.5), so each of
#      the three programs mints once per gateway it calls — and two
#      appends reached it, the 429 and the retry that landed.
#
# THE LIVE LANE is scenario/live.sh: the same three programs under
# ../deploy/ci.cx, in the CI project (owner 2026-10-21, G-3 (a)), with the
# project's key sealed as ./var/gw-ci.sealed; its transcript is compared with
# this expected.txt, the deployment's name aside.
set -u
CX="${CX:-cx}"
PORT=8811
STATE="$(mktemp -d "${TMPDIR:-/tmp}/gw-scenario.XXXXXX")"
LOG="$STATE/mock.log"
say() { printf '%s\n' "${1-}"; }

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$STATE/key.pem" 2>/dev/null
"$CX" --allow-read --allow-write --allow-env ./keyfile.cx "$STATE/key.pem" "$STATE/key.json" > /dev/null
GW_KEY_FILE="$(cat "$STATE/key.json")"
export GW_KEY_FILE
say "key file: $(printf '%s' "$GW_KEY_FILE" | grep -o '"type": *"[a-z_]*"\|"client_email": *"[^"]*"' | tr '\n' ' ' | sed 's/ $//')"

GW_PORT=$PORT GW_STATE="$STATE" "$CX" \
	--allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	../mock/google.cx > "$LOG" 2>&1 < /dev/null &
SRV=$!
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; rm -rf "$STATE"' EXIT

i=0
until curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/__ping__"; do
	if ! kill -0 "$SRV" 2>/dev/null; then say "mock died:"; cat "$LOG"; exit 1; fi
	i=$((i + 1)); [ "$i" -ge 600 ] && { say "mock never answered"; exit 1; }
	sleep 0.1
done
say "mock: ready on 127.0.0.1:$PORT"

say '$ cx scenario/sheets.cx deploy/mock.cx ci'
"$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	./sheets.cx ../deploy/mock.cx ci 2>&1
rc=$?
printf '\n'
say "exit=$rc"

say '$ cx scenario/drive.cx deploy/mock.cx ci'
"$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	./drive.cx ../deploy/mock.cx ci 2>&1
rc=$?
printf '\n'
say "exit=$rc"

say '$ cx scenario/docs.cx deploy/mock.cx ci'
"$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net="127.0.0.1:$PORT" \
	./docs.cx ../deploy/mock.cx ci 2>&1
rc=$?
printf '\n'
say "exit=$rc"

say "counts: $(curl -s "http://127.0.0.1:$PORT/__counts__")"
