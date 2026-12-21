module store

// cx-platform-store#99, slice 6a (design seat's review 4, 16:20 ET 12-02): the
// memory a bulk session HOLDS between put-docs calls. Slices 1-3c made the
// phases keep their working memory (prep scratch, stage lists, part buffer,
// level image, lineage, merge scratch) so a call allocates little; the kit of
// all six read the 10M time row met and the 10M memory row over (1.307 against
// 1.05): the live set a collection marks rose from 25 to 54 MB in the native
// build (39 to 62 on the walker), and the collector's goal follows it.
//
// The reading: the census's load (48 calls of 10,000 w26 rows with aliases into
// a local columnar parquet warehouse, durability none); after each call, its
// workers settled, a forced collection, then the live bytes (heap size less
// free). 'held' is the mean over calls 9..48 of live less the live set right
// after the open; 'top' is the largest.
//
// Read on box-p 17:09-17:14 ET 12-02, held KB (top): store main 9516ef07 679
// (1,722); slices 1 + 2 (store99/stage-buffers) 6,981 (17,321); slice 3
// alone (store99/commit-buffers-b) 12,982 (13,452); slice 3b alone
// (store99/lineage-buffers) 9,446 (22,882); slices 1 + 2 + 3c
// (store99/merge-buffers) 25,294 (26,434), growing with each larger merge;
// all six stacked (store99/kit2 548920d8) 46,227 (47,359). By owner: prep +
// staging 6.3 MB, commit 12.3, lineage 8.8, merges 18.3. The bar (slice 6b):
// a bulk session's held working memory is capped. Design re-plan 4 (slice F1,
// 12-03): at most 28 MB held and 32 MB at the top on this load — held-bounds
// reads 27.1 MB, flat through the load; the 16 MB of review 6 is needed by no
// row once the session paces by a flat budget.
import code { caps_set_all }
import cx
import os
import time

const lv99_rows = 10_000
const lv99_calls = 48
const lv99_steady_from = 9 // calls 9..48 (1-based)
const lv99_held_max_kb = 28672 // store main 9516ef07 reads 679; held-bounds 27.1 MB
const lv99_top_max_kb = 32768 // store main 9516ef07 reads 1,722

// lv99_doc is row i of w26.cx's put-docs batch: its fields string scalars, as
// `[?str …]` builds them (a parsed row takes another prep lane)
fn lv99_doc(i int) cx.Node {
	statuses := ['new', 'paid', 'shipped', 'closed']
	fields := [['customer', 'customer-${i % 100000}'], ['total', '${(i * 7) % 100000}.${i % 100}'],
		['status', statuses[i % 4]], ['updated_at', '2026-10-${i % 28 + 1}T12:${i % 60}:00Z']]
	mut items := []cx.Node{cap: fields.len}
	for kv in fields {
		items << cx.mk_element(cx.Element{
			name:  kv[0]
			items: [cx.mk_string(kv[1])]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'row'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of('${i}')
		}]
		items: items
	})
}

fn lv99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << lv99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

// lv99_settle waits for the workers a call left running to charge their bytes
fn lv99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn lv99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

// lv99_live is the live set now: a forced collection, then heap size less free
fn lv99_live() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size) - u64(u.free_bytes)
}

fn test_a_bulk_session_holds_little_between_put_docs_calls_99() {
	$if cxstore_columnar ? {
		if !lv99_vgc() {
			eprintln("put-docs held memory: SKIP — the live reading is vgc's")
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_live99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		base := lv99_live()
		mut sum := u64(0)
		mut top := u64(0)
		mut line := []string{}
		for b in 0 .. lv99_calls {
			lv99_call(h, b)
			lv99_settle()
			live := lv99_live()
			over := if live > base { live - base } else { u64(0) }
			if b >= lv99_steady_from - 1 {
				sum += over
				if over > top {
					top = over
				}
			}
			line << '${over / 1024}'
		}
		held_kb := sum / u64(lv99_calls - lv99_steady_from + 1) / 1024
		top_kb := top / 1024
		println('put-docs held memory (cx-platform-store#99 slice 6a), ${lv99_calls} calls of ${lv99_rows} w26 rows: live after the open ${base / 1024} KB; held, mean of calls ${lv99_steady_from}..${lv99_calls}: ${held_kb} KB (bar ${lv99_held_max_kb}); top ${top_kb} KB (bar ${lv99_top_max_kb})')
		println('  live less the open\'s, KB, after each call: ${line.join(' ')}')
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		assert held_kb <= lv99_held_max_kb, 'a bulk session held ${held_kb} KB between calls, steady (bar ${lv99_held_max_kb})'
		assert top_kb <= lv99_top_max_kb, 'a bulk session held ${top_kb} KB after one call (bar ${lv99_top_max_kb})'
	}
}

// lv99_call is one put-docs call of the load; its batch dies with this frame
@[noinline]
fn lv99_call(h cx.Node, b int) {
	seq, opts := lv99_batch(b * lv99_rows, lv99_rows)
	lv99_settle()
	r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
		panic('store-put-docs returned none')
	}
	assert store_seq_items(r).len == lv99_rows
}
