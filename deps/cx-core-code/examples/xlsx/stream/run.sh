#!/bin/sh
# examples/xlsx/stream — 100,000 rows written and read a row at a time.
set -e
CX="${CX:-cx}"
"$CX" --allow-read --allow-write stream.cx 100000
echo "exit=$?"
