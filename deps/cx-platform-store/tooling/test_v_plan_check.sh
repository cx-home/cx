#!/bin/sh
# tooling/test_v_plan_check.sh — the main batch's program count (https://github.com/cx-home/cx-platform-store/issues/178,
# DESIGN-178 slices 1 + 5): tooling/test_v_batch.py's plan of every file, the long ones included,
# as tooling/test_v_pool.sh asks it (a batch line = one program; a file alone = one). Exit 1 when the programs are over the
# bound (default 26: DESIGN-178 slice 5, the long files share compiles; 60 was slice 1) or a file is not planned, 0 otherwise.
#   sh tooling/test_v_plan_check.sh <store-dir> [bound]
set -u
sd=$1; bound=${2:-26}
t=$(mktemp -d "${TMPDIR:-/tmp}/store-plan.XXXXXX") || exit 2
trap 'rm -rf "$t"' EXIT
( cd "$sd/vcx" && find cxstore store tests -name testdata -prune -o ! -type d \( -name '*_test.v' -o -name '*_test.*.v' -o -name '*_test.vv2' \) -print 2>/dev/null ) | LC_ALL=C sort > "$t/all"
# the pool's own order (the long files first, then path order): the planner fills its batches in the
# order it is given, so the check plans what the pool runs
: > "$t/order"
sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' "$sd/tooling/test_v_long.txt" 2>/dev/null | grep -v '^$' | while read -r f; do
  grep -qxF "$f" "$t/all" && ! grep -qxF "$f" "$t/order" && echo "$f" >> "$t/order"
done
grep -vxF -f "$t/order" "$t/all" >> "$t/order"
mkdir "$t/shadow"
python3 -I "$sd/tooling/test_v_batch.py" "$sd" "$t/shadow" "${STORE_TV_BATCH_MAX:-48}" $(cat "$t/order") > "$t/plan" || exit 2
files=$(wc -l < "$t/all" | tr -d ' ')
batches=$(awk 'NF > 1' "$t/plan" | wc -l | tr -d ' '); members=$(awk 'NF > 1 {m += NF - 1} END {print m + 0}' "$t/plan")
alone=$(awk 'NF == 1' "$t/plan" | wc -l | tr -d ' ')
planned=$(( members + alone ))
programs=$(( batches + alone ))
echo "test-v plan: $programs programs for $files files ($batches batches of $members files, $alone alone; bound $bound)"
[ "$planned" = "$files" ] || { echo "test-v plan: $planned files planned of $files" >&2; exit 1; }
[ "$programs" -le "$bound" ]
