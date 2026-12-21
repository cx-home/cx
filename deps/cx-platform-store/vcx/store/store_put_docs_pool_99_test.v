module store

// cx-platform-store#99 P5 (design-vgc1b, RESULT T3 A judged 14:00 ET 12-03): a
// put-docs call of 10,000 documents started 15 prep and 15 cold-read threads
// and joined them before it returned, so whether a collection fell while
// they lived was chance — and with it the size of the collector's small-span
// set for the rest of the load (1M native: 18.8-20.4k spans at the window's
// first stop when none fell there, 27.5-31.2k when one did; 4,700 carves in
// calls 16-40 against 462-1,085). A local columnar table's bulk session keeps
// its prep and cold-read workers from its first put-docs call to its last
// close and feeds them each call's ranges: the calls after the first start
// no thread, and the answers are the ones the per-call threads gave.
import code { caps_set_all }
import cx
import os

fn pp99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[row id="${i}" [customer "customer-${i % 1000}"] [total "${(i * 7) % 100000}.${i % 100}"] [status "paid"]]') or {
			panic(err)
		}
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])
}

fn test_a_bulk_sessions_put_docs_calls_after_the_first_start_no_thread_99() {
	$if cxstore_columnar ? {
		if store_put_docs_prep_workers(2_000) <= 1 {
			eprintln('put-docs pool: SKIP — one core, no prep workers')
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_put_pool99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		mut starts := []u64{}
		for b in 0 .. 4 {
			seq, opts := pp99_batch(b * 2_000, 2_000)
			s0 := store_put_docs_thread_starts
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			assert store_seq_items(r).len == 2_000, 'store-put-docs call ${b} answered ${store_seq_items(r).len} items'
			starts << store_put_docs_thread_starts - s0
		}
		eprintln('put-docs pool: thread starts by call ${starts}')
		for b in 1 .. starts.len {
			assert starts[b] == 0, 'put-docs call ${b} of a bulk session started ${starts[b]} threads (want 0; by call ${starts})'
		}
		// the answers are the per-call threads': every row is there, by alias
		for i in [0, 1_999, 2_000, 5_555, 7_999] {
			got := store_stdlib_builtin('store-get-alias-doc', [h, cx.mk_string('orders/${i}')]) or {
				panic('store-get-alias-doc returned none')
			}
			text := cx.cx_emit_node_str(got, false)
			assert text.starts_with('[row') && text.contains('customer-${i % 1000}')
				&& text.contains('${(i * 7) % 100000}.${i % 100}'), 'orders/${i} read back ${text}'
		}
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
	} $else {
		eprintln('put-docs pool: SKIP — built without -d cxstore_columnar')
	}
}
