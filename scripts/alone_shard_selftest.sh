#!/bin/bash
# scripts/alone_shard_selftest.sh — cx tower round 42 (4), https://github.com/cx-home/cx-private/issues/2082.
# scripts/alone_shard.sh splits one alone test file's test_ functions across K processes (V's -run-only, a VTMP each).
# Same cases, same assertions: every test_ fn in exactly one shard (a new fn is never dropped), the gate is green only
# when every shard is rc 0 AND every assigned fn reports OK in its shard's -stats log; LPT over measured seconds.
set -u
H=$(cd "$(dirname "$0")/.." && pwd); S=$H/scripts/alone_shard.sh
T=$(mktemp -d "${TMPDIR:-/tmp}/alone-shard-st.XXXXXX"); pass=0; fail=0
ok() { if [ "$1" = "$2" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $3: got [$1] want [$2]"; fi; }
printf 'fn helper() {}\nfn test_a() {\n}\nfn test_b() {\n}\nfn test_c() {\n}\nfn test_d() {\n}\nfn test_e() {\n}\n' > $T/x_test.v
printf 'test_a 100\ntest_b 10\ntest_c 60\ntest_d 50\n' > $T/times.txt
# 1 LPT with times (e unmeasured weighs the max known, 100): a e c d b longest first, each to the lightest shard
ok "$(bash $S plan $T/x_test.v 3 $T/times.txt | tr '\n' ';')" "SHARD 1 110 test_a,test_b;SHARD 2 100 test_e;SHARD 3 110 test_c,test_d;" plan-lpt
# 2 no times: every fn weighs 1 -> round-robin by load, all covered
ok "$(bash $S plan $T/x_test.v 2 | tr '\n' ';')" "SHARD 1 3 test_a,test_c,test_e;SHARD 2 2 test_b,test_d;" plan-even
# 3 K above the fn count: no empty shard printed
ok "$(bash $S plan $T/x_test.v 9 | wc -l | tr -d ' ')" "5" plan-k-cap
# 4 coverage: the union is the file's fns, each once
ok "$(bash $S plan $T/x_test.v 3 $T/times.txt | cut -d' ' -f4 | tr ',' '\n' | sort | tr '\n' ' ')" "test_a test_b test_c test_d test_e " plan-cover
# 5 run with a fake V: every shard OK -> rc 0, a summary line naming K and the fns seen
cat > $T/fakev <<'EOF2'
#!/bin/bash
# fake 'v … -stats test -run-only a,b file': one line per fn in V's -stats format (box-d3 12:27 ET 11-26), rc from FAKE_RED
for a in "$@"; do case $p in -run-only) fns=$a;; esac; p=$a; done
for f in ${fns//,/ }; do if [ "${FAKE_RED:-}" = "$f" ]; then echo "     FAIL  [ 1/9]     1.000 ms     1 asserts | code.$f()"; r=1; else echo "     OK    [ 1/9]     2.500 ms     3 asserts | code.$f()"; fi; done
[ -n "${FAKE_DROP:-}" ] && exit 0
exit ${r:-0}
EOF2
chmod +x $T/fakev
out=$(V_CMD="$T/fakev" bash $S run $T/x_test.v 2 $T/run1 2>&1); rc=$?
ok "$rc" "0" run-green-rc
ok "$(echo "$out" | grep -c '^ALONE-SHARD x_test.v K=2 rc=0 .* fns=5 seen=5')" "1" run-green-line
ok "$(sort $T/run1/times.txt | tr '\n' ';')" "test_a 0.0025;test_b 0.0025;test_c 0.0025;test_d 0.0025;test_e 0.0025;" run-times
# 6 one red fn -> rc 1, the shard named
out=$(FAKE_RED=test_d V_CMD="$T/fakev" bash $S run $T/x_test.v 2 $T/run2 2>&1); rc=$?
ok "$rc" "1" run-red-rc
ok "$(echo "$out" | grep -c 'rc=1 .*red=test_d')" "1" run-red-named
# 7 a shard that exits 0 but never ran its fns (a filter that matched nothing) is RED: seen < fns
cat > $T/fakev0 <<'EOF2'
#!/bin/bash
exit 0
EOF2
chmod +x $T/fakev0
out=$(V_CMD="$T/fakev0" bash $S run $T/x_test.v 2 $T/run3 2>&1); rc=$?
ok "$rc" "1" run-unseen-rc
ok "$(echo "$out" | grep -c 'seen=0')" "1" run-unseen-line
rm -rf "$T"
echo "alone-shard-selftest: $pass passed, $fail failed"
[ $fail = 0 ]
