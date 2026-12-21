module store

import os
import testenv
import time

// store_operator_kind_verdict_test.v — tooling/operator_kind_verdict.cx, the
// verdict of one kind scenario (cx-private#2036 row O3, slice S7 piece 6):
// a writer ran throughout the scenario; zero failed appends, zero lost
// acknowledged appends (every acknowledged value is in the final read of the
// aggregate), every group's verified chain identical across its voters, the
// cluster at the spec's node count and version, and the append p99 under the
// bound O2 uses (1 s). Each planted fault is refused, so the verdict is not
// vacuous.

fn okv_run(tag string, run string) string {
	dir := os.join_path(os.temp_dir(), 'cx_okverdict_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, '${tag}.cx')
	os.write_file(path, run) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'operator_kind_verdict.cx'))
	return os.execute('${testenv.cx_bin()} --data=${path} ${checker}').output
}

fn okv_doc(appends string, final string, voters string, cluster string) string {
	return '[kind-run scenario="node-loss" bound-ms=1000 want-nodes=3 want-version="2"
  ${appends}
  [final read="ok" from=1 vals="${final}"]
  ${voters}
  ${cluster}]'
}

const okv_appends = '[append val=w1 ms=12 seq=1] [append val=w2 ms=30 seq=2] [append val=w3 ms=640 seq=3]'

const okv_voters = '[voter group=g node=1 head="ab12" len=3 valid=true read="ok"] [voter group=g node=2 head="ab12" len=3 valid=true read="ok"] [voter group=g node=4 head="ab12" len=3 valid=true read="ok"]'

fn test_a_clean_scenario_passes() {
	out := okv_run('pass', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('[kind-verdict scenario=node-loss ok=true'), out
	assert out.contains('failed=0') && out.contains('acked=3') && out.contains('lost=0'), out
	assert out.contains('p99-ms=640'), out
}

// seq 2 of the final read holds another value: the append acknowledged at seq 2 is lost
fn test_a_lost_acknowledged_append_fails() {
	out := okv_run('lost', okv_doc(okv_appends, 'w1 x9 w3', okv_voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('lost=1'), out
	assert out.contains('w2'), out
}

fn test_a_failed_append_fails() {
	out := okv_run('failed', okv_doc(okv_appends + ' [append val=w4 ms=15000 seq=-1]', 'w1 w2 w3',
		okv_voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('failed=1'), out
}

fn test_chains_that_differ_fail() {
	out := okv_run('chains', okv_doc(okv_appends, 'w1 w2 w3', okv_voters.replace('node=4 head="ab12"',
		'node=4 head="ff00"'), '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('chains=differ'), out
	assert out.contains('group g'), out
}

fn test_a_p99_over_the_bound_fails() {
	mut many := []string{}
	for i in 1 .. 101 {
		many << '[append val=v${i} ms=${if i > 98 { 1500 } else { 20 }} seq=${i}]'
	}
	vals := []string{len: 100, init: 'v${index + 1}'}.join(' ')
	out := okv_run('p99', okv_doc(many.join(' '), vals, okv_voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('p99-ms=1500'), out
}

fn test_the_cluster_short_of_the_spec_fails() {
	out := okv_run('nodes', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, '[cluster nodes=2 version="1"]'))
	assert out.contains('ok=false') && out.contains('nodes=2') && out.contains("version='1'"), out
}

fn test_no_append_acknowledged_fails() {
	out := okv_run('none', okv_doc('', '', okv_voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('acked=0'), out
}

fn test_a_chain_that_does_not_verify_fails() {
	out := okv_run('verify', okv_doc(okv_appends, 'w1 w2 w3', okv_voters.replace('node=2 head="ab12" len=3 valid=true',
		'node=2 head="ab12" len=3 valid=false'), '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('does not verify'), out
}

// every acknowledged append is in every voter's chain: a voter shorter than
// the highest acknowledged seq is missing one (identical empty chains are not
// a pass)
fn test_a_voter_short_of_the_acknowledged_appends_fails() {
	short := okv_voters.replace('len=3', 'len=0')
	out := okv_run('short', okv_doc(okv_appends, 'w1 w2 w3', short, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('holds 0 entries'), out
}

// cx-private#2036 row O3 (certificate rotation), S7 piece 7: a cert-rotation
// run carries the CxStoreCluster's certSerial before the act and after
// (cert-before / cert-want) and the fingerprint each member serves as the
// placement journal records it (certs=): it passes only when the certificate
// moved and every node serves the new one
const okv_cert_cluster = '[cluster nodes=3 version="2" cert-before="aaaa000011112222" cert-want="bbbb333344445555" certs="bbbb333344445555 bbbb333344445555 bbbb333344445555"]'

fn test_a_rotation_every_node_serves_passes() {
	out := okv_run('rot', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, okv_cert_cluster))
	assert out.contains('ok=true'), out
	assert out.contains('certs=rotated'), out
}

fn test_a_node_still_on_the_old_certificate_fails() {
	c := okv_cert_cluster.replace('certs="bbbb333344445555 bbbb333344445555 bbbb333344445555"',
		'certs="bbbb333344445555 aaaa000011112222 bbbb333344445555"')
	out := okv_run('rotold', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, c))
	assert out.contains('ok=false'), out
	assert out.contains('a node serves certificate aaaa000011112222, the spec bbbb333344445555'), out
}

fn test_a_rotation_that_did_not_move_fails() {
	c := okv_cert_cluster.replace('cert-before="aaaa000011112222"', 'cert-before="bbbb333344445555"')
	out := okv_run('rotstill', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, c))
	assert out.contains('ok=false') && out.contains('the certificate serial did not move'), out
}

fn test_a_rotation_short_of_a_node_fails() {
	c := okv_cert_cluster.replace('certs="bbbb333344445555 bbbb333344445555 bbbb333344445555"',
		'certs="bbbb333344445555 bbbb333344445555"')
	out := okv_run('rotshort', okv_doc(okv_appends, 'w1 w2 w3', okv_voters, c))
	assert out.contains('ok=false') && out.contains('2 node certificate(s) for 3 nodes'), out
}

// cx-platform-store#86: the kind upgrade read "every acknowledged append
// lost, every voter at 0 entries, chains same" because every reader died in a
// kind VM out of memory and printed nothing — the store held every entry
// (the group index climbed through each restart to 823285). A read that did not
// reach its end marker proves nothing: it is reported as not read, never as a
// loss, and never as identical (empty) chains.

// the run document of the 11-21 kind upgrade, its shape kept: the final read
// and each voter's read came back empty, with no read= (no end marker)
const okv_unread_run = '[kind-run scenario=upgrade bound-ms=1000 want-nodes=3 want-version="2"
  [append val=w788885 ms=4 seq=788885] [append val=w788886 ms=5 seq=788886] [append val=w788887 ms=6 seq=788887]
  [final vals=""]
  [voter group=g node=cxs-0 len=0 valid=unknown head="valid=?:0:"]
  [voter group=g node=cxs-1 len=0 valid=unknown head="valid=?:0:"]
  [voter group=g node=cxs-2 len=0 valid=unknown head="valid=?:0:"]
  [cluster nodes=3 version="2"]]'

fn test_reads_that_never_finished_are_not_a_loss() {
	out := okv_run('unread', okv_unread_run)
	assert out.contains('ok=false'), out
	assert out.contains('lost=unread') && !out.contains('lost=3'), out
	assert out.contains('chains=unread') && !out.contains('chains=same'), out
	assert out.contains('the final read through pod 0 did not finish'), out
	assert out.contains('voter cxs-0 of group g: its chain was not read'), out
	assert !out.contains('acknowledged but not in the final read'), out
	assert !out.contains('holds 0 entries') && !out.contains('does not verify'), out
}

fn test_a_final_read_that_failed_names_why() {
	out := okv_run('finfail', okv_doc(okv_appends, '', okv_voters, '[cluster nodes=3 version="2"]').replace('[final read="ok" from=1 vals=""]',
		'[final read="failed" err="exit 137: Killed" vals="w1"]'))
	assert out.contains('ok=false') && out.contains('lost=unread'), out
	assert out.contains('exit 137: Killed'), out
	assert !out.contains('acknowledged but not in the final read'), out
}

fn test_a_voter_whose_read_failed_is_not_short_or_unverified() {
	v := okv_voters.replace('node=2 head="ab12" len=3 valid=true read="ok"',
		'node=2 head="" len=0 valid=unknown read="failed" err="exit 1: out of memory"')
	out := okv_run('vfail', okv_doc(okv_appends, 'w1 w2 w3', v, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('lost=0') && out.contains('chains=unread'), out
	assert out.contains('voter 2 of group g: its chain was not read: exit 1: out of memory'), out
	assert !out.contains('holds 0 entries') && !out.contains('does not verify'), out
}

// the final read holds each value at its seq: an acknowledged value read at
// another seq is not the append the writer was acknowledged for
fn test_an_acknowledged_value_at_another_seq_is_lost() {
	out := okv_run('reorder', okv_doc(okv_appends, 'w1 w3 w2', okv_voters,
		'[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('lost=2'), out
	assert out.contains('w2 w3'), out
}

fn test_a_final_read_from_a_later_seq_is_aligned() {
	out := okv_run('from', okv_doc(okv_appends, 'w2 w3', okv_voters,
		'[cluster nodes=3 version="2"]').replace('from=1', 'from=2'))
	assert out.contains('ok=false') && out.contains('lost=1'), out
	assert out.contains('final read at its seq: w1'), out
}

// the writer's whole history is judged (the kubelet's log keeps only its last
// 10 MiB, so the 11-21 run judged 10449 of 799333 appends): 200k acknowledged
// appends are judged in well under a minute — a search of the final read per
// append is quadratic (20k took 36 s, 200k would take an hour)
fn test_a_long_run_is_judged_in_time() {
	n := 200000
	mut b := []string{cap: n + 8}
	b << '[kind-run scenario="upgrade" bound-ms=1000 want-nodes=3 want-version="2"'
	mut vals := []string{cap: n}
	for i in 1 .. n + 1 {
		b << '[append val=w${i} ms=3 seq=${i}]'
		vals << 'w${i}'
	}
	b << '[final read="ok" from=1 vals="${vals.join(' ')}"]'
	b << okv_voters.replace('len=3', 'len=${n}')
	b << '[cluster nodes=3 version="2"]]'
	dir := os.join_path(os.temp_dir(), 'cx_okverdict_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'long.cx')
	os.write_file(path, b.join('\n')) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling',
		'operator_kind_verdict.cx'))
	mut p := os.new_process(testenv.cx_bin())
	p.set_args(['--data=${path}', checker])
	p.set_redirect_stdio()
	p.run()
	mut waited := 0
	for p.is_alive() && waited < 60000 {
		time.sleep(100 * time.millisecond)
		waited += 100
	}
	if p.is_alive() {
		p.signal_kill()
		p.wait()
		assert false, 'the verdict of 200000 appends did not finish in 60 s'
	}
	out := p.stdout_slurp()
	p.wait()
	p.close()
	assert out.contains('ok=true') && out.contains('acked=200000') && out.contains('lost=0'), out
}

// the writer's history is read whole from its file: a history the driver could
// not read to the writer's end marker fails the run and says why
fn test_a_writer_history_not_read_whole_fails() {
	out := okv_run('wcut', okv_doc(okv_appends, 'w1 w2 w3', okv_voters,
		'[writer read="failed" err="the writer did not reach its end marker in 120 s"] [cluster nodes=3 version="2"]'))
	assert out.contains('ok=false'), out
	assert out.contains("the writer's history was not read whole: the writer did not reach its end marker"), out
	ok := okv_run('wwhole', okv_doc(okv_appends, 'w1 w2 w3', okv_voters,
		'[writer read="ok" err=""] [cluster nodes=3 version="2"]'))
	assert ok.contains('ok=true'), ok
}

// tooling/operator_kind.cx itself, against a cluster whose API server does not
// answer (box-1 kind5 on store 8d7c2987, 11-24: the Docker VM's disk full,
// every kubectl 'Unable to connect to the server: EOF'): the scenario's spec
// is not read, so the driver prints a failed [kind-verdict …] that says so —
// it read `spec.nodes` as () and stopped on CXER0100 at `[+ $spec0 1]` with no
// verdict line (driver rc 1), and cert-rotation answered 'the release serves
// no TLS' for an API it never reached.
fn okd_dead_api(sc string) string {
	dir := os.join_path(os.temp_dir(), 'cx_okdriver_${os.getpid()}_${sc}')
	bin := os.join_path(dir, 'bin')
	os.mkdir_all(bin) or { panic(err) }
	for tool in ['kubectl', 'docker', 'helm'] {
		f := os.join_path(bin, tool)
		os.write_file(f, '#!/bin/sh\necho "Unable to connect to the server: EOF" >&2\nexit 1\n') or {
			panic(err)
		}
		os.chmod(f, 0o755) or { panic(err) }
	}
	driver := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'operator_kind.cx'))
	mut env := os.environ()
	env['PATH'] = '${bin}:${env['PATH']}'
	env['OK_SCENARIO'] = sc
	env['OK_OUT'] = dir
	env['OK_STORE'] = os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	env['OK_TIMEOUT_S'] = '5'
	mut p := os.new_process(testenv.cx_bin())
	p.set_args(['--allow-all', driver])
	p.set_environment(env)
	p.set_redirect_stdio()
	p.run()
	mut waited := 0
	for p.is_alive() && waited < 30000 {
		time.sleep(100 * time.millisecond)
		waited += 100
	}
	if p.is_alive() {
		p.signal_kill()
		p.wait()
		p.close()
		return 'TIMEOUT: ${sc} gave no verdict in 30 s against a dead API'
	}
	out := p.stdout_slurp()
	p.wait()
	p.close()
	return out
}

fn test_a_dead_api_gives_a_failed_verdict_not_a_crash() {
	for sc in ['scale-up', 'scale-down', 'cert-rotation'] {
		out := okd_dead_api(sc)
		assert out.contains('[kind-verdict scenario=${sc} ok=false'), out
		assert out.contains("the cluster's spec was not read"), out
		assert out.contains('Unable to connect to the server: EOF'), out
	}
}

// cx-private#2095 (ks 1225, box-1 11-27, store f380006e): the final read's
// lines carry their seqs, and a read whose seqs were not 1, 2, … in order was
// reported unfinished (lost=unread), so no loss was judged. With seqs= the
// final read holds vals[i] at seqs[i]: loss is judged by seq, in any order.
fn test_a_final_read_with_seqs_out_of_order_is_judged_by_seq() {
	out := okv_run('seqs', okv_doc(okv_appends, 'w2 w1 w3', okv_voters, '[cluster nodes=3 version="2"]').replace('from=1',
		'seqs="2 1 3"'))
	assert out.contains('[kind-verdict scenario=node-loss ok=true'), out
	assert out.contains('lost=0'), out
}

// ks 1225's read through pod 0 held seqs 1..49455 and 49621..83418: the 165
// seqs it did not hold are named as acknowledged appends not in the final
// read, not a read that did not finish
fn test_a_final_read_with_a_hole_names_the_missing_appends() {
	out := okv_run('hole', okv_doc(okv_appends, 'w1 w3', okv_voters, '[cluster nodes=3 version="2"]').replace('from=1',
		'seqs="1 3"'))
	assert out.contains('ok=false') && out.contains('lost=1'), out
	assert out.contains('final read at its seq: w2'), out
	assert !out.contains('lost=unread') && !out.contains('did not finish'), out
}

fn test_a_long_read_by_seq_is_judged_in_time() {
	n := 200000
	mut b := []string{cap: n + 8}
	mut vals := []string{cap: n}
	mut seqs := []string{cap: n}
	for i in 1 .. n + 1 {
		b << '[append val=w${i} ms=3 seq=${i}]'
	}
	for i := n; i >= 1; i-- {
		vals << 'w${i}'
		seqs << '${i}'
	}
	run := okv_doc(b.join(' '), vals.join(' '), okv_voters.replace('len=3', 'len=${n}'), '[cluster nodes=3 version="2"]').replace('from=1',
		'seqs="${seqs.join(' ')}"')
	t0 := time.now()
	out := okv_run('longseq', run)
	el := time.since(t0)
	assert out.contains('ok=true') && out.contains('lost=0') && out.contains('acked=${n}'), out
	assert el < 60 * time.second, 'judged in ${el}'
}

// cx-private#2036 box-1 ks 1127T2327 upgrade (store 29d7e526): the operator
// converged at 19:13 ET ('act=… patched converged=true'), the writer stopped,
// and the driver then gave no verdict before the 6,600 s cap. settled-voters
// re-read every voter's chain (~900k entries, ~2 min a pod in the kind VM:
// the sampler shows the three workers' memory rising in turn for 1.5 h) while
// the heads differed, and its OK_SETTLE_S bound (300) counted only its 15 s
// naps, never the reads: 20 rounds of three chain reads, ~2 h. The bound is
// time on the clock: once OK_SETTLE_S has passed the voters as last read go to
// the verdict, which names the heads that differ.
fn okd_settle_kubectl() string {
	return '#!/bin/sh
shift 2
case "$1" in
  get)
    case "$*" in
      *secret*) exit 1 ;;
      *spec.nodes*) echo 3 ;;
      *spec.version*) echo 1 ;;
      *spec.certSerial*) echo "" ;;
      *nodeName*) echo kn ;;
      *pods*) printf "cxs-0 cxstore:1 True \\ncxs-1 cxstore:1 True \\ncxs-2 cxstore:1 True \\n" ;;
    esac ;;
  exec)
    pod=$2
    case "$*" in
      *"tail -n 2 /tmp/w.log"*) printf "w2 1000000 2000000 2\\nend 2\\n" ;;
      *"cat /tmp/w.log"*) printf "w1 1000000 2000000 1\\nw2 1000000 2000000 2\\nend 2\\n" ;;
      *"/tmp/prog.cx"*)
        if grep -q verify-slice "$OK_OUT/prog-$pod.cx"; then
          echo "$pod" >> "$OK_OUT/chain-reads.log"
          sleep 3
          if [ "$pod" = cxs-2 ]; then printf "1 w1\\nvalid=true\\nend true\\nnull"; else printf "1 w1\\n2 w2\\nvalid=true\\nend true\\nnull"; fi
        else
          printf "1 w1\\n2 w2\\nend 2\\nnull"
        fi ;;
    esac ;;
esac
exit 0
'
}

fn test_the_voters_settle_within_their_bound_on_the_clock() {
	dir := os.join_path(os.temp_dir(), 'cx_okdriver_${os.getpid()}_settle')
	bin := os.join_path(dir, 'bin')
	os.mkdir_all(bin) or { panic(err) }
	for tool in ['kubectl', 'docker', 'helm'] {
		f := os.join_path(bin, tool)
		os.write_file(f, if tool == 'kubectl' { okd_settle_kubectl() } else { '#!/bin/sh\nexit 0\n' }) or {
			panic(err)
		}
		os.chmod(f, 0o755) or { panic(err) }
	}
	os.rm(os.join_path(dir, 'chain-reads.log')) or {}
	driver := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'operator_kind.cx'))
	mut env := os.environ()
	env['PATH'] = '${bin}:${env['PATH']}'
	env['OK_SCENARIO'] = 'upgrade'
	env['OK_NEW_VERSION'] = '1'
	env['OK_OUT'] = dir
	env['OK_STORE'] = os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	env['OK_TIMEOUT_S'] = '5'
	env['OK_SETTLE_S'] = '20'
	mut p := os.new_process(testenv.cx_bin())
	p.set_args(['--allow-all', driver])
	p.set_environment(env)
	p.set_redirect_stdio()
	p.run()
	mut waited := 0
	for p.is_alive() && waited < 150000 {
		time.sleep(100 * time.millisecond)
		waited += 100
	}
	if p.is_alive() {
		p.signal_kill()
		p.wait()
		p.close()
		assert false, 'the driver gave no verdict in 150 s'
		return
	}
	out := p.stdout_slurp()
	p.wait()
	p.close()
	reads := (os.read_file(os.join_path(dir, 'chain-reads.log')) or { '' }).split_into_lines()
	assert out.contains('[kind-verdict scenario=upgrade ok=false'), out
	assert out.contains('different chain heads'), out
	// three voters a round, a round 9 s, a nap 15 s: OK_SETTLE_S 20 on the
	// clock is two rounds; counted in naps it was three (t = 0, 15, 30)
	assert reads.len <= 6, 'the settle read ${reads.len} chains (${reads}); its 20 s bound counts its naps, not its reads'
	assert reads.len >= 3, 'the settle read ${reads.len} chains: ${out}'
}

// cx-private#2036 box-1 ks 1127T2327 upgrade, after the clock bound: a settle
// round read every voter's whole chain (~900k entries, ~2 min a pod), so
// OK_SETTLE_S 300 on the clock was ONE round, taken the moment the writer
// stopped — a voter still applying the writer's last entries then, or one
// read racing its daemon, went to the verdict as a split with no second
// look. The voters settle on their chain tips first: one head read a pod
// (the journal's head seq and hash, no entry), every 5 s, until every voter
// names one tip or OK_SETTLE_S passes; the whole chains are read after that,
// once when they agree. The stub's cxs-2 names tip 1 for its first two head
// reads and holds one entry until its third.
fn okd_tips_kubectl() string {
	return '#!/bin/sh
shift 2
case "$1" in
  get)
    case "$*" in
      *secret*) exit 1 ;;
      *spec.nodes*) echo 3 ;;
      *spec.version*) echo 1 ;;
      *spec.certSerial*) echo "" ;;
      *nodeName*) echo kn ;;
      *pods*) printf "cxs-0 cxstore:1 True \\ncxs-1 cxstore:1 True \\ncxs-2 cxstore:1 True \\n" ;;
    esac ;;
  exec)
    pod=$2
    case "$*" in
      *"tail -n 2 /tmp/w.log"*) printf "w2 1000000 2000000 2\\nend 2\\n" ;;
      *"cat /tmp/w.log"*) printf "w1 1000000 2000000 1\\nw2 1000000 2000000 2\\nend 2\\n" ;;
      *"/tmp/prog.cx"*)
        if grep -q verify-slice "$OK_OUT/prog-$pod.cx"; then
          echo "$pod" >> "$OK_OUT/chain-reads.log"
          if [ "$pod" = cxs-2 ] && [ ! -f "$OK_OUT/cxs-2.caught" ]; then printf "1 w1\\nvalid=true\\nend true\\nnull"; else printf "1 w1\\n2 w2\\nvalid=true\\nend true\\nnull"; fi
        elif grep -q "end tip" "$OK_OUT/prog-$pod.cx"; then
          echo "$pod" >> "$OK_OUT/tip-reads.log"
          if [ "$pod" = cxs-2 ] && [ "$(grep -c cxs-2 "$OK_OUT/tip-reads.log")" -lt 3 ]; then
            printf "tip 1 h1\\nend tip\\nnull"
          else
            if [ "$pod" = cxs-2 ]; then touch "$OK_OUT/cxs-2.caught"; fi
            printf "tip 2 h2\\nend tip\\nnull"
          fi
        else
          printf "1 w1\\n2 w2\\nend 2\\nnull"
        fi ;;
    esac ;;
esac
exit 0
'
}

fn test_the_voters_settle_on_their_tips_before_their_chains_are_read() {
	dir := os.join_path(os.temp_dir(), 'cx_okdriver_${os.getpid()}_tips')
	bin := os.join_path(dir, 'bin')
	os.mkdir_all(bin) or { panic(err) }
	for tool in ['kubectl', 'docker', 'helm'] {
		f := os.join_path(bin, tool)
		os.write_file(f, if tool == 'kubectl' { okd_tips_kubectl() } else { '#!/bin/sh\nexit 0\n' }) or {
			panic(err)
		}
		os.chmod(f, 0o755) or { panic(err) }
	}
	for f in ['chain-reads.log', 'tip-reads.log', 'cxs-2.caught'] {
		os.rm(os.join_path(dir, f)) or {}
	}
	driver := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'operator_kind.cx'))
	mut env := os.environ()
	env['PATH'] = '${bin}:${env['PATH']}'
	env['OK_SCENARIO'] = 'upgrade'
	env['OK_NEW_VERSION'] = '1'
	env['OK_OUT'] = dir
	env['OK_STORE'] = os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	env['OK_TIMEOUT_S'] = '5'
	env['OK_SETTLE_S'] = '40'
	mut p := os.new_process(testenv.cx_bin())
	p.set_args(['--allow-all', driver])
	p.set_environment(env)
	p.set_redirect_stdio()
	p.run()
	mut waited := 0
	for p.is_alive() && waited < 150000 {
		time.sleep(100 * time.millisecond)
		waited += 100
	}
	if p.is_alive() {
		p.signal_kill()
		p.wait()
		p.close()
		assert false, 'the driver gave no verdict in 150 s'
		return
	}
	out := p.stdout_slurp()
	p.wait()
	p.close()
	chains := (os.read_file(os.join_path(dir, 'chain-reads.log')) or { '' }).split_into_lines()
	tips := (os.read_file(os.join_path(dir, 'tip-reads.log')) or { '' }).split_into_lines()
	assert out.contains('[kind-verdict scenario=upgrade ok=true'), 'cxs-2 caught up at its third head read, inside OK_SETTLE_S: ${out}'
	assert out.contains('chains=same'), out
	assert tips.len == 9, 'three rounds of three head reads until the tips agree, ${tips.len} were made: ${tips}'
	assert chains.len == 3, 'each voter\'s chain is read once the tips agree, once: ${chains.len} reads (${chains})'
}

// the voters that end apart are named with what each holds (valid, entries,
// last entry): the 1127T2327 verdict would have said only that they differ
fn test_chains_that_differ_name_each_voter_s_head() {
	voters := '[voter group=g node="cxs-0" head="valid=true:3:3 w3" len=3 valid=true read="ok"] [voter group=g node="cxs-1" head="valid=true:3:3 w3" len=3 valid=true read="ok"] [voter group=g node="cxs-2" head="valid=true:2:2 w2" len=2 valid=true read="ok"]'
	out := okv_run('differ-named', okv_doc(okv_appends, 'w1 w2 w3', voters, '[cluster nodes=3 version="2"]'))
	assert out.contains('ok=false') && out.contains('chains=differ'), out
	assert out.contains('end on different chain heads'), out
	assert out.contains('cxs-0 valid=true:3:3 w3') && out.contains('cxs-2 valid=true:2:2 w2'), out
}
