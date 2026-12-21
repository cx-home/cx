#!/bin/zsh
# bench/name_index/basex_bench.sh N RUNS BASEX_ZIP — the reference for name_index_bench.cx (cx-platform-store#43):
# BaseX's own release (BASEX_ZIP, from basex.org) run inside the official Java image, in a container removed at the
# end (nothing installed on the host). The same N records as N documents of one database, then each query RUNS times
# in one BaseX process, each answer serialized (BaseX's "Total" timing per query: parse, compile, evaluate, print).
# Prints [basex-load docs= ms=] and one [row q= form=basex run= ms= rows=] per run, the cx query's text in q=.
setopt NO_NOMATCH
N=${1:?N}; RUNS=${2:?RUNS}; ZIP=${3:?BASEX_ZIP}
HERE=${0:A:h}; IMG=${BASEX_IMAGE:-eclipse-temurin:21-jdk}; C=cxbench-basex
trap 'docker rm -f -v $C >/dev/null 2>&1' EXIT
docker rm -f -v $C >/dev/null 2>&1
docker run -d --name $C -v ${ZIP:A:h}:/dl:ro -v $HERE:/bench:ro $IMG sleep infinity >/dev/null || exit 1
docker exec $C sh -c "mkdir -p /opt && cd /opt && jar xf /dl/${ZIP:t}" || exit 1
J="java -Xmx${BASEX_HEAP:-6g} -cp /opt/basex/BaseX.jar org.basex.BaseX"
# the load: one database of N documents (DBPATH inside the container)
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
t0=$(ms)
docker exec $C sh -c "$J -b n=$N /bench/basex_create.xq" || exit 1
t1=$(ms)
echo "[basex-load docs=$N ms=$((t1 - t0))]"
# cx query text and its BaseX query, pairwise (an attribute row is its value, as cx answers it)
QS=('//alert' '//flag' '//flag/@v' "//rec[= \$_/flag/@v 'on']" '//alert/@level' '//kind')
XS=('//alert' '//flag' '//flag/@v/string()' "//rec[flag/@v = 'on']" '//alert/@level/string()' '//kind')
for i in {1..${#QS}}; do
  q=${QS[$i]}; x=${XS[$i]}
  rows=$(docker exec $C sh -c "$J -c \"OPEN c; XQUERY count($x)\"" | tail -1)
  # one -c per command (XQUERY takes the rest of its command string, so no ';' lists)
  cmds="-c \"OPEN c\""; for k in $(seq 1 $RUNS); do cmds="$cmds -c \"XQUERY $x\""; done
  docker exec $C sh -c "$J -V $cmds" | grep -E '^- Total:' | awk -v q="$q" -v r=$rows '{printf "[row q=\"%s\" form=basex run=%d ms=%s rows=%s]\n", q, NR, $3, r}'
done
