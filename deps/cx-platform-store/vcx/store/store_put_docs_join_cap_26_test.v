module store

// cx-platform-store#26: a large batch's preps came back from the workers
// appended range by range onto the first range's list, so the list grew by
// doubling through the join — a large allocation zeroed and the preps joined
// so far copied at each step (vgc_alloc_large under store_put_docs_preps'
// push_many: 25 of the put-docs call's 618 samples late in a 10,000,000-row
// w26 write, box-p-swo4p). The joined list is allocated once, at the batch's
// size: no worker range finds it full.
import code { caps_set_all }
import cx
import os

fn test_a_large_batch_joins_its_preps_without_regrowing() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_join_cap26_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	ms, _, ok := store_get_open(h)
	assert ok
	n := 10_000
	mut docs := []cx.Node{cap: n}
	for i in 0 .. n {
		docs << (cx.parse('[row id="${i}" [n ${i}]]') or { panic('parse') }).elements[0]
	}
	assert store_put_docs_prep_workers(n) > 1, 'the batch splits across workers'
	g0 := store_put_docs_join_grows
	par := store_put_docs_preps(ms, [h, store_seq(docs)])
	assert par.len == n
	for i in [0, 1, n / 2, n - 1] {
		assert par[i].ok
		assert par[i].hash == store_put_prep(ms, 'store-put-doc', [h, docs[i]]).hash, 'prep ${i} is not its document'
	}
	assert store_put_docs_join_grows - g0 == 0, 'the join regrew the preps list ${store_put_docs_join_grows - g0} times for a ${n}-document batch'
}
