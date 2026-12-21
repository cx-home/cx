#!/bin/bash
# scripts/gate_alone_selftest.sh — cx tower round 43 (2) (flow-agent-r43 11-26, https://github.com/cx-home/cx-private/issues/2086):
# scripts/gate_alone.sh over a fake make (PATH shim that logs its args + CX_NATIVE_TCC / VJOBS and fails on request).
# Checks: the plan's groups (a SHARD-FILE in scripts/alone_shards.txt -> one test-vcx-alone-sharded make; native_tcc_* -> ONE
# make under env -u CX_NATIVE_TCC VJOBS=1; vcx/code -> test-vcx-code; others -> test-vcx-suite), every SEL_ALONE file in exactly
# one group, -o build-vcx-dev -o build-vcx-kit when target/cx-dev exists (one dev build per gate, not one per make), every group
# runs when one is red, rc 1 + the red group named, the status lines. Plain bash; deletes only under its own mktemp dir.
set -u
T=$(mktemp -d "${TMPDIR:-/tmp}/gate-alone-st.XXXXXX")
H=$(cd "$(dirname "$0")/.." && pwd)
pass=0; fail=0
ok() { if [ "$1" = 0 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $2"; fi; }
mkdir -p "$T/bin" "$T/w/deps/cx-core-code/vcx/target" "$T/w/scripts"
cat > "$T/bin/make" <<'EOF'
#!/bin/bash
echo "MAKE $* | TCC=${CX_NATIVE_TCC-unset} VJOBS=${VJOBS-unset}" >> "$FAKE_LOG"
case " $* " in *"$FAKE_FAIL"*) [ -n "$FAKE_FAIL" ] && exit 2;; esac
exit 0
EOF
chmod +x "$T/bin/make"
printf '# SHARD-FILE fused_differential_test.v   (shard me)\ntest_a 3\n' > "$T/w/scripts/alone_shards.txt"
FD=deps/cx-core-code/vcx/code/fused_differential_test.v
T1=deps/cx-core-code/vcx/tests/native_tcc_cc_later_test.v
T2=deps/cx-core-code/vcx/tests/native_tcc_tier_test.v
AC=deps/cx-core-code/vcx/tests/async_conc_umbrella_test.v
CD=deps/cx-core-code/vcx/code/compiled_join_slices_test.v
GA="$H/scripts/gate_alone.sh"
# 1. plan
P=$(cd "$T/w" && bash "$GA" plan $FD $T1 $AC $T2 $CD 2>&1)
echo "$P" | grep -q "^GROUP shard fused_differential_test make test-vcx-alone-sharded ALONE_FILE=$FD " ; ok $? "plan: fused_differential is one sharded make ($P)"
echo "$P" | grep -q "^GROUP tcc native_tcc env -u CX_NATIVE_TCC VJOBS=1 make test-vcx-suite SUITE_FILES=$T1 $T2\$" ; ok $? "plan: native_tcc_* in ONE make, tier unset, VJOBS=1"
echo "$P" | grep -q "^GROUP alone async_conc_umbrella_test make test-vcx-suite SUITE_FILES=$AC\$" ; ok $? "plan: async_conc alone via test-vcx-suite"
echo "$P" | grep -q "^GROUP alone compiled_join_slices_test make test-vcx-code CODE_TEST_DIRS=$CD\$" ; ok $? "plan: a vcx/code file via test-vcx-code"
n=$(echo "$P" | grep -c '^GROUP '); [ "$n" = 4 ]; ok $? "plan: 4 groups for 5 files (got $n)"
for f in $FD $T1 $T2 $AC $CD; do c=$(echo "$P" | grep '^GROUP ' | tr ' ' '\n' | grep -c -- "$f\$"); [ "$c" = 1 ]; ok $? "plan: $f in exactly one group (got $c)"; done
# 2. run, no cx-dev yet: plain makes (no -o), every group green
L="$T/log1"; : > "$T/m1"
out=$(cd "$T/w" && FAKE_LOG="$T/m1" FAKE_FAIL="" PATH="$T/bin:$PATH" CX_NATIVE_TCC=0 bash "$GA" run "$L" $FD $T1 $AC $T2 2>&1); rc=$?
[ $rc = 0 ]; ok $? "run green rc 0 (got $rc: $out)"
n=$(grep -c '^MAKE ' "$T/m1"); [ "$n" = 3 ]; ok $? "run: 3 makes for 3 groups (got $n)"
grep -q -- '-o build-vcx-dev' "$T/m1"; [ $? != 0 ]; ok $? "run without target/cx-dev: no -o (it builds)"
grep -q "^MAKE test-vcx-suite SUITE_FILES=$T1 $T2 | TCC=unset VJOBS=1\$" "$T/m1"; ok $? "run: tcc group under env -u CX_NATIVE_TCC VJOBS=1"
grep -q "^MAKE test-vcx-suite SUITE_FILES=$AC | TCC=0 " "$T/m1"; ok $? "run: async_conc keeps the gate env (CX_NATIVE_TCC=0)"
grep -q "^GATE-ALONE group shard fused_differential_test rc=0 " "$L/gate-alone.status"; ok $? "status: shard line"
grep -q "^GATE-ALONE DONE rc=0 groups=3 red=none " "$L/gate-alone.status"; ok $? "status: DONE line"
# 3. run with cx-dev present: one dev build per gate -> -o on every make
: > "$T/w/deps/cx-core-code/vcx/target/cx-dev"; : > "$T/m2"
(cd "$T/w" && FAKE_LOG="$T/m2" FAKE_FAIL="" PATH="$T/bin:$PATH" bash "$GA" run "$T/log2" $FD $T1 >/dev/null 2>&1)
n=$(grep -c -- '^MAKE -o build-vcx-dev -o build-vcx-kit ' "$T/m2"); [ "$n" = 2 ]; ok $? "run with cx-dev: -o build-vcx-dev -o build-vcx-kit on every make (got $n)"
# 4. a red group: every group still runs, rc 1, the red named
: > "$T/m3"
out=$(cd "$T/w" && FAKE_LOG="$T/m3" FAKE_FAIL="SUITE_FILES=$T1" PATH="$T/bin:$PATH" bash "$GA" run "$T/log3" $FD $T1 $T2 $AC 2>&1); rc=$?
[ $rc = 1 ]; ok $? "red: rc 1 (got $rc)"
n=$(grep -c '^MAKE ' "$T/m3"); [ "$n" = 3 ]; ok $? "red: every group still ran (got $n makes)"
grep -q "^GATE-ALONE DONE rc=1 groups=3 red=native_tcc " "$T/log3/gate-alone.status"; ok $? "red: DONE names the red group"
# 5. no files
out=$(cd "$T/w" && bash "$GA" run "$T/log4" 2>&1); rc=$?
[ $rc = 0 ] && echo "$out" | grep -q 'GATE-ALONE DONE rc=0 groups=0'; ok $? "empty SEL_ALONE: rc 0, groups=0 ($out)"
echo "gate-alone-selftest: $pass passed, $fail failed"
rm -rf -- "$T"
[ $fail = 0 ]
