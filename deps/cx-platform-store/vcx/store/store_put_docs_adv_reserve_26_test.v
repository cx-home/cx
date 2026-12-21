module store

// cx-platform-store#26 (batch put vs MongoDB, 0.771x at 10,000,000 rows on
// box-p): every put-docs commit seals the lineage, and the seal publish leaves
// ms.advances empty, so each call's acts — one a document, one an alias —
// regrew the list from nothing by doubling: a large allocation zeroed and every
// act staged so far copied, about twenty times through a 500,000-row call
// (array_ensure_cap under store_feed_append_k, 33 of the put-docs call's 618
// samples late in a 10M-row w26 write, box-p-swo4p). A batch reserves its acts
// once, at its size, before it stages.
import code { caps_set_all }
import cx
import os

fn par_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('store-put-docs returned none') }
	assert store_seq_items(r).len == n, 'the batch did not put its ${n} documents'
}

fn test_a_batch_reserves_its_lineage_acts_once() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_adv_reserve26_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	ms, _, ok := store_get_open(h)
	assert ok
	assert ms.lineage_active && ms.lineage_path != ''
	par_put(h, 0, 100)
	n := 6_000
	g0 := store_adv_grows
	par_put(h, 100, n)
	assert store_adv_grows - g0 == 0, 'a ${n}-document batch with aliases regrew its lineage acts ${store_adv_grows - g0} times'
	// a second batch on top: reserved again from the sealed (empty) list
	g1 := store_adv_grows
	par_put(h, 100 + n, n)
	assert store_adv_grows - g1 == 0, 'the second batch regrew its lineage acts ${store_adv_grows - g1} times'
	// many small batches: none regrows its acts either
	g2 := store_adv_grows
	for b in 0 .. 40 {
		par_put(h, 100 + 2 * n + b * 150, 150)
	}
	assert store_adv_grows - g2 == 0, '40 batches of 150 documents regrew their lineage acts ${store_adv_grows - g2} times'
}
