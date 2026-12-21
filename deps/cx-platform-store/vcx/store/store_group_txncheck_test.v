module store

import os
import testenv

// store_group_txncheck_test.v — tooling/txncheck.cx, the transaction checker
// of distributed_store.md §5.3 property 4 (cx-platform-store#18 window 9): a
// serializable history passes; each planted anomaly — G0, G1a, G1c, G2
// (write skew) and an incompatible order — is refused, so the check is not
// vacuous.

fn tc_run(tag string, history string) string {
	dir := os.join_path(os.temp_dir(), 'cx_txncheck_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, '${tag}.cx')
	os.write_file(path, history) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'txncheck.cx'))
	r := os.execute('${testenv.cx_bin()} --data=${path} ${checker}')
	return r.output
}

fn test_a_serializable_history_passes() {
	out := tc_run('serial', '[history
  [txn id=t1 status=ok [r stream=x vals=""] [a stream=x val=x1] [a stream=y val=y1]]
  [txn id=t2 status=ok [r stream=x vals="x1"] [r stream=y vals="y1"] [a stream=y val=y2]]
  [txn id=t3 status=fail [a stream=x val=x9]]
  [txn id=t4 status=info [a stream=x val=x2]]
  [txn id=final status=ok [r stream=x vals="x1 x2"] [r stream=y vals="y1 y2"]]]')
	assert out.contains('ok=true'), out
}

fn test_a_write_skew_is_g2() {
	out := tc_run('skew', '[history
  [txn id=t1 status=ok [r stream=x vals=""] [r stream=y vals=""] [a stream=x val=x1]]
  [txn id=t2 status=ok [r stream=x vals=""] [r stream=y vals=""] [a stream=y val=y1]]
  [txn id=final status=ok [r stream=x vals="x1"] [r stream=y vals="y1"]]]')
	assert out.contains('ok=false') && out.contains('kind=G2') && out.contains('t1 t2'), out
}

fn test_a_read_of_a_failed_append_is_g1a() {
	out := tc_run('g1a', '[history
  [txn id=t1 status=fail [a stream=x val=x1]]
  [txn id=t2 status=ok [r stream=x vals="x1"]]]')
	assert out.contains('kind=G1a') && out.contains('t2 read x1'), out
}

fn test_a_cycle_of_writes_is_g0() {
	// t1 appends before t2 on x, after it on y
	out := tc_run('g0', '[history
  [txn id=t1 status=ok [a stream=x val=x1] [a stream=y val=y2]]
  [txn id=t2 status=ok [a stream=x val=x2] [a stream=y val=y1]]
  [txn id=final status=ok [r stream=x vals="x1 x2"] [r stream=y vals="y1 y2"]]]')
	assert out.contains('kind=G0'), out
}

fn test_a_cycle_of_writes_and_reads_is_g1c() {
	// t2 reads t1's append to x, and t1 reads t2's append to y
	out := tc_run('g1c', '[history
  [txn id=t1 status=ok [a stream=x val=x1] [r stream=y vals="y1"]]
  [txn id=t2 status=ok [a stream=y val=y1] [r stream=x vals="x1"]]
  [txn id=final status=ok [r stream=x vals="x1"] [r stream=y vals="y1"]]]')
	assert out.contains('kind=G1c'), out
}

fn test_reads_that_disagree_on_an_order_are_refused() {
	out := tc_run('order', '[history
  [txn id=t1 status=ok [a stream=x val=x1]]
  [txn id=t2 status=ok [a stream=x val=x2]]
  [txn id=r1 status=ok [r stream=x vals="x2"]]
  [txn id=final status=ok [r stream=x vals="x1 x2"]]]')
	assert out.contains('incompatible-order'), out
}
