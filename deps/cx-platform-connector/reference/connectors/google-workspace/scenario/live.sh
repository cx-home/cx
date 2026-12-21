#!/bin/sh
# reference/connectors/google-workspace/scenario/live.sh — THE LIVE LANE
# (cx-platform-connector#35, #36, #37; owner 2026-10-22: the three close on the
# CI project's first credentialed run). The same sheets.cx, drive.cx and docs.cx
# the network-free lane (run.sh) runs against the mock, here under
# ../deploy/ci.cx against Google itself, as the CI project's service account.
#
# ONE COMMAND, from reference/connectors/google-workspace/:
#
#   CX=<cx> CX_GW_CI_MASTER_KEY=<64 hex digits> GW_SHARE_WITH=<a Google account> sh scenario/live.sh
#
# With GW_RECORD=1 the same run is also recorded for the recorded-responses lane
# (cx-platform-connector#34): see the GW_RECORD block below, and scenario/replay.sh.
#
# GW_SHARE_WITH is the address the share steps grant reader on the test files:
# Google takes a share only to an address with a Google account (the mock lane
# uses reviewer@example.com, which has none). The files are deleted at the end.
#
# It needs the sealed key file ./var/gw-ci.sealed, which holds the service
# account's JSON key under handle:gw/ci/service-account, sealed once with
#
#   CX_GW_CI_MASTER_KEY=<64 hex digits> <cx> secrets put handle:gw/ci/service-account \
#     --deployment deploy/ci.cx --allow-read --allow-write --allow-env --allow-random < <key.json>
#
# (mkdir -p var first). No key and no answer is ever committed.
#
# WHAT IT RECORDS. Each program's transcript, Google's answers as the programs
# read them, goes to ./var/live-<UTC instant>.txt (GW_LIVE_OUT to name another
# file) and to stdout. The run then compares every program's lines with the
# network-free lane's expected.txt, the deployment's name aside
# (google-workspace-mock there, google-workspace-ci here): the mock was written
# from Google's discovery documents, and this run is where Google says whether
# it answers the same. A difference is printed as a diff and the exit is 1;
# the transcript is kept either way.
#
# Grants: the net grant is scoped to the four Google hosts the deployment
# names (the token endpoint and the three APIs); nothing else is reachable.
set -u
CX="${CX:-cx}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
say() { printf '%s\n' "${1-}"; }

missing=0
[ -f ./var/gw-ci.sealed ] || { say "live: ./var/gw-ci.sealed is absent — seal the CI service account's key first (see the head of scenario/live.sh)"; missing=1; }
[ -n "${CX_GW_CI_MASTER_KEY:-}" ] || { say "live: CX_GW_CI_MASTER_KEY is not set — the master key the sealed file was put under"; missing=1; }
[ -n "${GW_SHARE_WITH:-}" ] || { say "live: GW_SHARE_WITH is not set — a Google account the share steps grant reader to"; missing=1; }
[ -n "${GW_SHARED_DRIVE_ID:-}" ] || { say "live: GW_SHARED_DRIVE_ID is not set — the Shared Drive the service account is a Content manager of (a service account has no Drive storage of its own)"; missing=1; }
[ "$missing" = 0 ] || exit 2
export GW_SHARE_WITH GW_SHARED_DRIVE_ID

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${GW_LIVE_OUT:-./var/live-$STAMP.txt}"
WANT="$(mktemp "${TMPDIR:-/tmp}/gw-live-want.XXXXXX")"
GOT="$(mktemp "${TMPDIR:-/tmp}/gw-live-got.XXXXXX")"
trap 'rm -f "$WANT" "$GOT"' EXIT

NET="--allow-net=oauth2.googleapis.com --allow-net=sheets.googleapis.com --allow-net=www.googleapis.com --allow-net=docs.googleapis.com"
# The programs run from scenario/, as run.sh runs them (each reads ../google-workspace.feature.cxd),
# under a copy of deploy/ci.cx whose sealed-file path is this directory's ./var/gw-ci.sealed made
# absolute — the deployment's own path is relative to the package directory, where it is sealed.
DEP="$(mktemp "${TMPDIR:-/tmp}/gw-live-ci.XXXXXX")"
trap 'rm -f "$WANT" "$GOT" "$DEP"' EXIT
sed "s#path='./var/gw-ci.sealed'#path='$HERE/var/gw-ci.sealed'#" ./deploy/ci.cx > "$DEP"
grep -q "path='$HERE/var/gw-ci.sealed'" "$DEP" || { say "live: deploy/ci.cx names no path='./var/gw-ci.sealed' provider"; exit 2; }

# GW_RECORD=1 (cx-platform-connector#34): the same run through the recorder (mock/record.cx on
# loopback 8812), which forwards to Google and keeps every exchange, redacted, in
# ./scenario/recorded/<program>.jsonl. The three API gateways point at it; the token URL stays
# Google's (the assertion's audience is that URL), so no token is ever recorded. The run's
# transcript becomes ./scenario/recorded/expected.txt, redacted and named as the replay lane
# (scenario/replay.sh) prints it, and recorded_check.cx then says whether it may be committed.
RECORD="${GW_RECORD:-0}"
if [ "$RECORD" = 1 ]; then
	REC="$HERE/scenario/recorded"
	RSTATE="$(mktemp -d "${TMPDIR:-/tmp}/gw-record.XXXXXX")"
	mkdir -p "$REC"
	GW_PORT=8812 GW_STATE="$RSTATE" GW_RECORD_DIR="$REC" "$CX" --allow-read --allow-write --allow-env \
		--allow-net=127.0.0.1:8812 --allow-net=sheets.googleapis.com --allow-net=www.googleapis.com \
		--allow-net=docs.googleapis.com ./mock/record.cx > "$RSTATE/record.log" 2>&1 < /dev/null &
	RECPID=$!
	trap 'kill "$RECPID" 2>/dev/null; wait "$RECPID" 2>/dev/null; rm -rf "$RSTATE"; rm -f "$WANT" "$GOT" "$DEP"' EXIT
	i=0
	until curl -s -m 1 -o /dev/null "http://127.0.0.1:8812/__ping__"; do
		if ! kill -0 "$RECPID" 2>/dev/null; then say "live: the recorder died:"; cat "$RSTATE/record.log"; exit 2; fi
		i=$((i + 1)); [ "$i" -ge 600 ] && { say "live: the recorder never answered"; exit 2; }
		sleep 0.1
	done
	sed -e "s#base-url='https://sheets.googleapis.com'#base-url='http://127.0.0.1:8812' allow-insecure=true#" \
	    -e "s#base-url='https://www.googleapis.com'#base-url='http://127.0.0.1:8812' allow-insecure=true#" \
	    -e "s#base-url='https://docs.googleapis.com'#base-url='http://127.0.0.1:8812' allow-insecure=true#" \
	    "$DEP" > "$DEP.rec" && mv "$DEP.rec" "$DEP"
	[ "$(grep -c "base-url='http://127.0.0.1:8812'" "$DEP")" = 3 ] || { say "live: deploy/ci.cx names no three Google gateways to point at the recorder"; exit 2; }
	NET="$NET --allow-net=127.0.0.1:8812"
	say "live: recording through 127.0.0.1:8812 into $REC"
fi
: > "$OUT"
for p in sheets drive docs; do
	[ "$RECORD" = 1 ] && curl -s -o /dev/null "http://127.0.0.1:8812/__begin__?program=$p"
	{
		say "\$ cx scenario/$p.cx deploy/ci.cx ci"
		# shellcheck disable=SC2086
		(cd ./scenario && "$CX" --allow-read --allow-write --allow-env --allow-clock $NET ./$p.cx "$DEP" ci 2>&1)
		rc=$?
		printf '\n'
		say "exit=$rc"
	} >> "$OUT"
done
cat "$OUT"

if [ "$RECORD" = 1 ]; then
	sed -e 's#deploy/ci\.cx#deploy/replay.cx#' -e 's/google-workspace-ci/google-workspace-replay/g' "$OUT" > "$RSTATE/expected.raw"
	(cd ./scenario && "$CX" --allow-read --allow-write --allow-env ./recorded_check.cx --redact "$RSTATE/expected.raw" "$REC/expected.txt")
	if (cd ./scenario && "$CX" --allow-read --allow-write --allow-env ./recorded_check.cx "$REC"); then
		say "live: recorded into scenario/recorded/ — the replay lane: CX=<cx> sh scenario/replay.sh"
	else
		say "live: scenario/recorded/ holds what may not be committed (above): do not commit it as it is"
	fi
fi

# the network-free lane's program sections, the deployment's name as here
awk '/^\$ cx scenario\/(sheets|drive|docs)\.cx /{on=1} on{print} /^exit=/{on=0}' scenario/expected.txt \
	| sed 's/deploy\/mock\.cx/deploy\/ci.cx/; s/google-workspace-mock/google-workspace-ci/g' > "$WANT"
cp "$OUT" "$GOT"
if diff -u "$WANT" "$GOT"; then
	say "live: Google answered as the mock does — every program's lines equal expected.txt's (transcript $OUT)"
else
	say "live: Google's answers differ from the mock's (diff above; transcript $OUT)"
	exit 1
fi
