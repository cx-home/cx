module store

// cx-platform-store#26 (batch put vs MongoDB, 0.837x at 10,000,000 rows on
// box-p, memory met with room: the writes add ~300 MB on cx's side, ~1.9 GB on
// MongoDB's): a bulk load's collector ran at the process's GOGC term (100),
// and its cycles were 13-14 % of a put-docs call's calling thread
// (vgc_maybe_gc / vgc_gc_start / drain_mark under the commit and the stage,
// box-p-swq1p 10M). A local columnar table's first put-docs call (the eval
// path, w26's) sets the collector's term to store_bulk_gc_percent for the
// store's bulk session, and the store's last close puts the term it found
// back — held between calls too: a term set only inside each call left the
// cycles that ended between calls pacing the next call at 100 (box-p-swr1
// 10M: 534,217 rows/s in-call vs 560,000-570,000 with the term held). An
// operator's VGC_GC_PERCENT is left as set. Since cx-platform-store#99 slice F1
// the session's pacing is a flat budget (store_bulk_gc_budget_mb,
// store_bulk_gc_99_test.v) and the term is left as the caller set it.
import code { caps_set_all }
import cx
import os

fn gt26_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[row id="${i}" [customer "customer-${i % 100000}"] [total "${(i * 7) % 100000}.${i % 100}"] [status "paid"]]') or {
			panic(err)
		}
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])
}

fn test_a_columnar_store_holds_the_bulk_term_from_its_first_put_docs_to_its_close_26() {
	// the whole body sits in ONE comptime branch: store_columnar_open exists only
	// under -d cxstore_columnar, so a helper outside the branch kept test-v's main
	// line from compiling the file (cx-platform-store#95); a nested $if with a
	// defer in it leaves the C an unterminated conditional, so none is nested here
	$if cxstore_columnar ? {
		// no collector to pace, or the operator's pacing
		if gc_gc_percent() == 0 || os.getenv('VGC_GC_PERCENT') != ''
			|| os.getenv('VGC_NEXT_GC_MB') != '' {
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_gc_term26_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		mut ms, _, ok := store_get_open(h)
		assert ok
		before := gc_gc_percent()
		for b in 0 .. 2 {
			seq, opts := gt26_batch(b * 2_000, 2_000)
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			assert store_seq_items(r).len == 2_000
			assert ms.bulk_gc_term == store_bulk_gc_budget_want, 'a columnar put-docs call ran its collector at a ${ms.bulk_gc_term} MB budget (want ${store_bulk_gc_budget_want})'
			assert gc_flat_budget_mb() == store_bulk_gc_budget_want, 'the budget is ${gc_flat_budget_mb()} MB between a bulk session\'s calls (want ${store_bulk_gc_budget_want} until the store closes)'
			assert gc_gc_percent() == before, 'the term is ${gc_gc_percent()} in a bulk session (was ${before}; the budget paces it)'
		}
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		assert gc_gc_percent() == before, 'the term is ${gc_gc_percent()} after the store closed (was ${before})'
		assert gc_flat_budget_mb() == 0, 'the budget is ${gc_flat_budget_mb()} MB after the store closed'
		// a mem:// store's put-docs leaves the term alone
		hm := store_open_impl('mem://gt26', '', '', false, true, map[string]string{})
		mut mm, _, okm := store_get_open(hm)
		assert okm
		seq, opts := gt26_batch(0, 100)
		store_stdlib_builtin('store-put-docs', [hm, seq, opts]) or { panic('none') }
		assert mm.bulk_gc_term == 0, 'a mem:// put-docs call set the collector term (${mm.bulk_gc_term})'
		assert gc_gc_percent() == before
	}
}

// the budget a columnar put-docs call runs under (cx-platform-store#99 F1)
const store_bulk_gc_budget_want = 144
