module store

// cx-platform-store#99, slice F1 (design re-plan 4, section 4, and its 02:30 ET
// 12-03 addendum): a bulk session paces its collector by a flat budget, not by
// the 400 % growth term of cx-platform-store#26. Under the term the next
// collection started at about four times what the last one found alive, so a
// one-collection spike of +60 MB raised the goal by 240 MB (10M memory row
// 1.263 on kit 6), and the native build, which keeps less alive, collected 1.35
// times as often as the walker (time rows 1.067 / 1.048). The table's first
// put-docs call sets gc_set_flat_budget_mb(store_bulk_gc_budget_mb) and leaves
// the term as it was; the store's last close puts the previous budget back
// (0: none). An operator's VGC_GC_PERCENT or VGC_NEXT_GC_MB is left as set: no
// budget then.
import code { caps_set_all }
import cx
import os

const bg99_budget_want = 144 // the design's B (F0 decides 144 or 192)

fn bg99_batch(from int, n int) (cx.Node, cx.Node) {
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

fn test_a_bulk_session_paces_by_a_flat_budget_from_its_first_put_docs_to_its_close_99() {
	// one comptime branch for the whole body (cx-platform-store#95: no helper
	// that names store_columnar_open outside it, no nested $if with a defer)
	$if cxstore_columnar ? {
		if gc_gc_percent() == 0 || os.getenv('VGC_GC_PERCENT') != ''
			|| os.getenv('VGC_NEXT_GC_MB') != '' {
			eprintln('bulk flat budget: SKIP — no collector to pace, or the operator set its pacing')
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_bulk_gc99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		percent_before := gc_gc_percent()
		budget_before := gc_flat_budget_mb()
		assert budget_before == 0, 'the test needs no budget before the open (${budget_before} MB)'
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		for b in 0 .. 2 {
			seq, opts := bg99_batch(b * 2_000, 2_000)
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			assert store_seq_items(r).len == 2_000
			assert gc_flat_budget_mb() == bg99_budget_want, 'a bulk session paces at a ${gc_flat_budget_mb()} MB budget after put-docs call ${b} (want ${bg99_budget_want})'
			assert gc_gc_percent() == percent_before, 'a bulk session set the growth term to ${gc_gc_percent()} (was ${percent_before}; the budget replaces the term)'
		}
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		assert gc_flat_budget_mb() == 0, 'the budget is ${gc_flat_budget_mb()} MB after the store\'s last close (want 0)'
		assert gc_gc_percent() == percent_before

		// the operator's pacing: either variable leaves the budget unset
		for name in ['VGC_GC_PERCENT', 'VGC_NEXT_GC_MB'] {
			os.setenv(name, '144', true)
			p2 := os.join_path(dir, 'op_${name}.parquet')
			h2 := store_columnar_open('document+file://${p2}', p2, 'parquet', 'zstd', false, '')
			mut ms2, _, ok2 := store_get_open(h2)
			assert ok2
			seq, opts := bg99_batch(0, 500)
			store_stdlib_builtin('store-put-docs', [h2, seq, opts]) or { panic('none') }
			got := gc_flat_budget_mb()
			term := ms2.bulk_gc_term
			store_stdlib_builtin('store-close', [h2]) or { panic('none') }
			os.unsetenv(name)
			assert got == 0, 'with ${name} set a bulk session set a ${got} MB budget'
			assert term == 0, 'with ${name} set a bulk session started (${term})'
			assert gc_gc_percent() == percent_before
		}
	}
}
