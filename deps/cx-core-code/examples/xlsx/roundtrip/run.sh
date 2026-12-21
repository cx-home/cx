#!/bin/sh
# examples/xlsx/roundtrip — emit a workbook, read it back three ways, and the ods twin.
set -e
CX="${CX:-cx}"
"$CX" --allow-read --allow-write workbook.cx
echo "exit=$?"
