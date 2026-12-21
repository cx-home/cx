#!/usr/bin/env bash
# bench/rowset — row-set perf regression guards (#1080/#1081/#1082).
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CX_BIN="${CX_BIN:-$REPO/vcx/target/cx}"
exec "$CX_BIN" --allow-clock "$REPO/bench/rowset/guard.cx"
