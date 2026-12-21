#!/bin/sh
# reference/connectors/google-workspace/scenario/recorded/run.sh — the recorded-responses lane
# (cx-platform-connector#34) in the verifier's scenario form: this directory's expected.txt is
# the recorded live run's transcript, and ../replay.sh replays Google's recorded answers with no
# network and prints that transcript when every exchange matches and is consumed
# (GW_REPLAY_TRANSCRIPT=1). Run from this directory with $CX bound.
cd "$(dirname "$0")/.." || exit 0
GW_REPLAY_TRANSCRIPT=1 sh ./replay.sh
