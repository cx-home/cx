#!/bin/sh
# reference/connectors/google-workspace/scenario/record-mock.sh — the recorded-responses lane's
# own proof (cx-platform-connector#34), with no network: live.sh's recording and replay.sh meet
# on the mock lane's Google.
#
#   1. the mock (../mock/google.cx, 8811) and the recorder (../mock/record.cx, 8812, with
#      GW_UPSTREAM at the mock) boot; sheets.cx, drive.cx and docs.cx run under deploy/mock.cx
#      with the three API gateways pointed at the recorder (the token URL stays the mock's, as
#      live.sh leaves it Google's; the mock has no Shared Drive, so none is named), each
#      program's exchanges kept in a scratch recordings directory. Through the recorder the programs print
#      the mock lane's expected.txt lines: the recorder only listens.
#   2. the transcript is written as live.sh writes recorded/expected.txt (named as the replay
#      lane prints it, redacted), the mock and the recorder stop, and replay.sh runs on that
#      directory: it must pass, with no mock running.
#   3. the same directory with its sheets recording's second exchange given another path:
#      replay.sh must fail, and name that exchange and that field.
#
# Exit 0 when all of that holds.
set -u
CX="${CX:-cx}"
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE" || exit 2
STATE="$(mktemp -d "${TMPDIR:-/tmp}/gw-record-mock.XXXXXX")"
say() { printf '%s\n' "${1-}"; }
PIDS=""
trap 'for p in $PIDS; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; rm -rf "$STATE"' EXIT

wait_up() { # port pid log
	i=0
	until curl -s -m 1 -o /dev/null "http://127.0.0.1:$1/__ping__"; do
		if ! kill -0 "$2" 2>/dev/null; then say "server on $1 died:"; cat "$3"; exit 1; fi
		i=$((i + 1)); [ "$i" -ge 600 ] && { say "server on $1 never answered"; exit 1; }
		sleep 0.1
	done
}

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$STATE/key.pem" 2>/dev/null
"$CX" --allow-read --allow-write --allow-env ./keyfile.cx "$STATE/key.pem" "$STATE/key.json" > /dev/null
GW_KEY_FILE="$(cat "$STATE/key.json")"
export GW_KEY_FILE
unset GW_SHARE_WITH GW_SHARED_DRIVE_ID
REC="$STATE/recorded"
mkdir -p "$STATE/mock" "$STATE/record" "$REC"

GW_PORT=8811 GW_STATE="$STATE/mock" "$CX" --allow-read --allow-write --allow-env --allow-clock \
	--allow-net=127.0.0.1:8811 ../mock/google.cx > "$STATE/mock.log" 2>&1 < /dev/null &
MOCK=$!; PIDS="$MOCK"
GW_PORT=8812 GW_STATE="$STATE/record" GW_RECORD_DIR="$REC" GW_UPSTREAM="http://127.0.0.1:8811" "$CX" \
	--allow-read --allow-write --allow-env --allow-net=127.0.0.1:8812 --allow-net=127.0.0.1:8811 \
	../mock/record.cx > "$STATE/record.log" 2>&1 < /dev/null &
RECORDER=$!; PIDS="$PIDS $RECORDER"
wait_up 8811 "$MOCK" "$STATE/mock.log"
wait_up 8812 "$RECORDER" "$STATE/record.log"
say "recorder: ready on 127.0.0.1:8812, forwarding to the mock on 8811"

# deploy/mock.cx with the API gateways at the recorder; the token URL stays the mock's
DEP="$STATE/record-mock.cx"
sed "s#base-url='http://127.0.0.1:8811'#base-url='http://127.0.0.1:8812'#" ../deploy/mock.cx > "$DEP"
[ "$(grep -c "base-url='http://127.0.0.1:8812'" "$DEP")" = 3 ] || { say "deploy/mock.cx names no three gateways at 8811"; exit 2; }

: > "$STATE/recorded.txt"
for p in sheets drive docs; do
	curl -s -o /dev/null "http://127.0.0.1:8812/__begin__?program=$p"
	{ say "\$ cx scenario/$p.cx deploy/mock.cx ci"
	  "$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net=127.0.0.1:8811 --allow-net=127.0.0.1:8812 \
		./$p.cx "$DEP" ci 2>&1; printf '\nexit=%s\n' "$?"; } >> "$STATE/recorded.txt"
done
kill "$MOCK" "$RECORDER" 2>/dev/null; wait "$MOCK" 2>/dev/null; wait "$RECORDER" 2>/dev/null; PIDS=""
awk '/^\$ cx scenario\/(sheets|drive|docs)\.cx /{on=1} on{print} /^exit=/{on=0}' ./expected.txt > "$STATE/mock-lane.txt"
if diff -u "$STATE/mock-lane.txt" "$STATE/recorded.txt"; then
	say "through the recorder the programs print the mock lane's lines"
else
	say "through the recorder the programs differ from the mock lane (diff above)"; exit 1
fi
for p in sheets drive docs; do
	say "recorded: $p $(grep -c . "$REC/$p.jsonl") exchange(s)"
done

# 2. as live.sh writes it, then the replay lane on it
sed -e 's#deploy/mock\.cx#deploy/replay.cx#' -e 's/google-workspace-mock/google-workspace-replay/g' "$STATE/recorded.txt" > "$STATE/expected.raw"
"$CX" --allow-read --allow-write --allow-env ./recorded_check.cx --redact "$STATE/expected.raw" "$REC/expected.txt"
GW_RECORDED_DIR="$REC" CX="$CX" sh ./replay.sh > "$STATE/replay.out" 2>&1
rc=$?
grep '^replay\|^recorded-check' "$STATE/replay.out"
[ "$rc" = 0 ] || { say "replay.sh failed on the recording (exit $rc):"; cat "$STATE/replay.out"; exit 1; }

# 3. a tampered recording is refused where it differs
sed '2s#"path":"/#"path":"/tampered/#' "$REC/sheets.jsonl" > "$STATE/sheets.tampered" && mv "$STATE/sheets.tampered" "$REC/sheets.jsonl"
GW_RECORDED_DIR="$REC" CX="$CX" sh ./replay.sh > "$STATE/tampered.out" 2>&1
rc=$?
grep -q '"mismatch":"exchange 2 differs in path"' "$STATE/tampered.out" && [ "$rc" = 1 ] \
	|| { say "a tampered recording was not refused at its exchange (exit $rc):"; cat "$STATE/tampered.out"; exit 1; }
say "tampered: replay.sh exit 1, sheets refused at exchange 2 (path)"
