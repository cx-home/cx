#!/bin/sh
# reference/connectors/google-workspace/scenario/replay.sh — THE RECORDED-RESPONSES LANE
# (cx-platform-connector#34: "a unit lane that runs without network against recorded
# responses"). sheets.cx, drive.cx and docs.cx run under ../deploy/replay.cx against the
# replayer (../mock/replay.cx, loopback 8813), which answers from ./recorded/ what Google
# answered on the recorded live run (live.sh with GW_RECORD=1). No network but loopback.
#
# It passes (exit 0) when:
#   - recorded_check.cx refuses nothing in ./recorded/ (no token, key or real address);
#   - the transcript equals ./recorded/expected.txt (the live run's, redacted, its
#     deployment named google-workspace-replay) byte for byte;
#   - every program consumed every exchange it recorded, with no mismatch.
#
# The programs run as the redaction left the run: the share address is the mock lane's, and the
# Shared Drive gw-shared-drive when the recordings name it (exchange.cx). Exit 2 when ./recorded/ holds no recording yet.
# GW_RECORDED_DIR names another recordings directory (record-mock.sh replays its own there).
#
# GW_REPLAY_TRANSCRIPT=1 is the verifier's form (recorded/run.sh, the scenario contract of
# cx-private's tools/verify-examples.sh: run.sh exits 0 and its output equals expected.txt). The
# lane runs as above, and when every check holds it prints only the replayed transcript, which is
# then recorded/expected.txt byte for byte; when a check fails it prints what failed instead, so
# the verifier's comparison fails. It always exits 0.
set -u
CX="${CX:-cx}"
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE" || exit 2
REC="${GW_RECORDED_DIR:-$HERE/recorded}"
TRANSCRIPT="${GW_REPLAY_TRANSCRIPT:-0}"
MSGS="$(mktemp "${TMPDIR:-/tmp}/gw-replay-msgs.XXXXXX")"
say() { if [ "$TRANSCRIPT" = 1 ]; then printf '%s\n' "${1-}" >> "$MSGS"; else printf '%s\n' "${1-}"; fi; }
quit() { if [ "$TRANSCRIPT" = 1 ]; then cat "$MSGS"; rm -f "$MSGS"; exit 0; fi; rm -f "$MSGS"; exit "$1"; }
for p in sheets drive docs; do
	[ -s "$REC/$p.jsonl" ] || { say "replay: $REC/$p.jsonl is absent — record a live run first (GW_RECORD=1 sh scenario/live.sh)"; quit 2; }
done
[ -s "$REC/expected.txt" ] || { say "replay: $REC/expected.txt is absent"; quit 2; }
if [ "$TRANSCRIPT" = 1 ]; then
	"$CX" --allow-read --allow-write --allow-env ./recorded_check.cx "$REC" >> "$MSGS" 2>&1 || quit 1
else
	"$CX" --allow-read --allow-write --allow-env ./recorded_check.cx "$REC" || quit 1
fi

STATE="$(mktemp -d "${TMPDIR:-/tmp}/gw-replay.XXXXXX")"
trap 'kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; rm -rf "$STATE"' EXIT
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$STATE/key.pem" 2>/dev/null
"$CX" --allow-read --allow-write --allow-env ./keyfile.cx "$STATE/key.pem" "$STATE/key.json" > /dev/null
GW_KEY_FILE="$(cat "$STATE/key.json")"
export GW_KEY_FILE
unset GW_SHARE_WITH GW_SHARED_DRIVE_ID
# the recorded run created in a Shared Drive when its recordings name the redacted one
if grep -q 'gw-shared-drive' "$REC"/*.jsonl; then GW_SHARED_DRIVE_ID=gw-shared-drive; export GW_SHARED_DRIVE_ID; fi

GW_PORT=8813 GW_STATE="$STATE" GW_RECORD_DIR="$REC" "$CX" --allow-read --allow-write --allow-env \
	--allow-net=127.0.0.1:8813 ../mock/replay.cx > "$STATE/replay.log" 2>&1 < /dev/null &
SRV=$!
i=0
until curl -s -m 1 -o /dev/null "http://127.0.0.1:8813/__ping__"; do
	if ! kill -0 "$SRV" 2>/dev/null; then say "replayer died:"; say "$(cat "$STATE/replay.log")"; quit 1; fi
	i=$((i + 1)); [ "$i" -ge 600 ] && { say "replayer never answered"; quit 1; }
	sleep 0.1
done

: > "$STATE/got.txt"
bad=0
for p in sheets drive docs; do
	curl -s -o /dev/null "http://127.0.0.1:8813/__begin__?program=$p"
	{ printf '%s\n' "\$ cx scenario/$p.cx deploy/replay.cx ci"
	  "$CX" --allow-read --allow-write --allow-env --allow-clock --allow-net=127.0.0.1:8813 \
		./$p.cx ../deploy/replay.cx ci 2>&1; printf '\nexit=%s\n' "$?"; } >> "$STATE/got.txt"
	end="$(curl -s "http://127.0.0.1:8813/__end__")"
	c="$(printf '%s' "$end" | sed 's/.*"consumed":\([0-9]*\).*/\1/')"
	t="$(printf '%s' "$end" | sed 's/.*"total":\([0-9]*\).*/\1/')"
	if [ "$c" = "$t" ] && printf '%s' "$end" | grep -q '"mismatch":""'; then
		say "replay: $p consumed $c of $t exchange(s)"
	else
		say "replay: $p $end"; bad=1
	fi
done
if diff -u "$REC/expected.txt" "$STATE/got.txt" > "$STATE/diff.txt"; then
	say "replay: the transcript equals recorded/expected.txt"
else
	say "$(cat "$STATE/diff.txt")"
	say "replay: the transcript differs from recorded/expected.txt (diff above)"; bad=1
fi
if [ "$TRANSCRIPT" = 1 ] && [ "$bad" = 0 ]; then cat "$STATE/got.txt"; rm -f "$MSGS"; exit 0; fi
quit $bad
