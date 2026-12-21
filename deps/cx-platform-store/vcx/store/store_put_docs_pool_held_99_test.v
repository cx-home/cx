module store

// cx-platform-store#99 P5 PROBE (design-vgc1b 14:24 ET 12-03, item (1)): the
// memory a bulk session holds between put-docs calls, read exactly as
// store_put_docs_live_99_test.v reads it (48 calls of 10,000 w26 rows into a
// local columnar warehouse, durability none; after each call a forced
// collection, then heap size less free; held = mean of calls 9..48 less the
// live set after the open), once per setting of the session's put-docs pool:
// none (each call starts and joins its own threads, as store main), at most 1,
// at most 4, and as many workers as the batch's ranges; at 10,000-row batches
// (the guard's) and at 5,000 and 20,000 (the same 480,000 rows). The difference from
// 'none', per parked worker, is what one worker holds while it waits for the
// next call. Reported, not asserted: the guard is store_put_docs_live_99_test.v.
import code { caps_set_all }
import cx
import os
import time

const ph99_steady_from = 9

fn ph99_doc(i int) cx.Node {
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

fn ph99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << ph99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

fn ph99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn ph99_live() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size) - u64(u.free_bytes)
}

fn ph99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

@[noinline]
fn ph99_call(h cx.Node, b int, rows int) {
	seq, opts := ph99_batch(b * rows, rows)
	ph99_settle()
	r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
		panic('store-put-docs returned none')
	}
	assert store_seq_items(r).len == rows
}

// ph99_held — one session's held / top KB at pool setting `cap`, and its parked workers.
// store_columnar_open lives only under -d cxstore_columnar, so the body is too (the default
// build compiles this file; the test body is already behind the same define).
fn ph99_held(dir string, cap int, rows int) (u64, u64, int) {
	$if cxstore_columnar ? {
		calls := 480_000 / rows
		store_put_pool_cap = cap
		defer {
			store_put_pool_cap = 0
		}
		path := os.join_path(dir, 'orders_${cap + 1}_${rows}.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		ms, _, ok := store_get_open(h)
		assert ok
		base := ph99_live()
		mut sum := u64(0)
		mut top := u64(0)
		for b in 0 .. calls {
			ph99_call(h, b, rows)
			ph99_settle()
			live := ph99_live()
			over := if live > base { live - base } else { u64(0) }
			if b >= ph99_steady_from - 1 {
				sum += over
				if over > top {
					top = over
				}
			}
		}
		workers := if ms.put_pool == unsafe { nil } { 0 } else { ms.put_pool.ths.len }
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		return sum / u64(calls - ph99_steady_from + 1) / 1024, top / 1024, workers
	} $else {
		return 0, 0, 0
	}
}

fn test_held_memory_per_parked_put_docs_worker_probe_99() {
	$if cxstore_columnar ? {
		if !ph99_vgc() {
			eprintln("put-docs pool held probe: SKIP — the live reading is vgc's")
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_poolheld99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		for rows in [10_000, 5_000, 20_000] {
			mut base_held := u64(0)
			for cap in [-1, 1, 4, 0, -1] {
				if rows != 10_000 && cap == 4 {
					continue
				}
				held, top, workers := ph99_held(dir, cap, rows)
				if cap == -1 && base_held == 0 {
					base_held = held
				}
				per := if workers > 0 && held > base_held {
					(held - base_held) / u64(workers)
				} else {
					u64(0)
				}
				println('POOL-HELD rows=${rows} cap=${cap} parked_workers=${workers} held_kb=${held} top_kb=${top} over_none_kb=${i64(held) - i64(base_held)} per_worker_kb=${per}')
			}
		}
	}
}
