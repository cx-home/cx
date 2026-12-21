module store

// cx-platform-store#99, slice 2 (the batch lists; the design on
// cx-platform-store#99, issuecomment-7346287876): a put-docs call built the
// lists it works through anew every call — its alias names, a second copy of
// its prepared documents, the cold stack's answers (each worker range's, then
// joined again into lists at the batch's size), its undo lists, a fresh
// stream key string for every alias's head read and act. A local columnar
// table's bulk session holds them now and each call reuses them
// (store_put_docs_lists.v). The census counters (store_put_docs_alloc.v)
// read the ceilings: staging at most 530 bytes of collected memory a
// document (the design's rulings of 09:56 and 12:19 ET 12-02 on
// cx-platform-store#99: what staging keeps is V map inserts — the hot maps'
// re-reserve and their key copies, slice P2b — and the answer list), cold
// reads at most 100, over the third of three 10,000-row calls
// with aliases into a fresh local columnar warehouse (parquet, durability
// none). The answers are the same: every document's address and every
// alias's target, in each of the three calls.
import code { caps_set_all }
import cx
import os
import time

const sa99_rows = 10_000
const sa99_stage_max = 530 // bytes a document
const sa99_cold_max = 100 // bytes a document

fn sa99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[row id="${i}" [customer "customer-${i % 100000}"] [total "${(i * 7) % 100000}.${i % 100}"] [status "paid"]]') or {
			panic(err)
		}
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

fn sa99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn sa99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

fn test_put_docs_staging_and_cold_reads_reuse_the_sessions_lists_99() {
	$if cxstore_columnar ? {
		if !sa99_vgc() {
			eprintln('put-docs staging ceilings: SKIP — gc_thread_allocated is a thread\'s own count only under vgc')
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_stage99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		mut batches := [][]cx.Node{}
		for b in 0 .. 3 {
			seq, opts := sa99_batch(b * sa99_rows, sa99_rows)
			batches << [seq, opts]
		}
		mut answers := [][]string{}
		for b in 0 .. 2 {
			r := store_stdlib_builtin('store-put-docs', [h, batches[b][0], batches[b][1]]) or {
				panic('store-put-docs returned none')
			}
			answers << store_seq_items(r).map(store_arg_str(it) or { '' })
		}
		sa99_settle()
		c0 := store_put_alloc_snapshot()
		s0 := store_put_stage_split_snapshot()
		store_put_stage_split_on = true
		r := store_stdlib_builtin('store-put-docs', [h, batches[2][0], batches[2][1]]) or {
			panic('store-put-docs returned none')
		}
		store_put_stage_split_on = false
		sa99_settle()
		c1 := store_put_alloc_snapshot()
		s1 := store_put_stage_split_snapshot()
		answers << store_seq_items(r).map(store_arg_str(it) or { '' })
		stage := f64(c1[put_alloc_stage] - c0[put_alloc_stage]) / sa99_rows
		cold := f64(c1[put_alloc_cold] - c0[put_alloc_cold]) / sa99_rows
		println('put-docs call 3 of 3 (cx-platform-store#99 slice 2): staging ${stage:.0f} B a document (bar ${sa99_stage_max}), cold reads ${cold:.0f} B a document (bar ${sa99_cold_max})')
		// staging's split (store_put_stage_sub): the named parts, and the rest
		// of staging as 'other' (the calling thread's unnamed stretches and
		// the object-graph workers' ranges)
		stage_b := c1[put_alloc_stage] - c0[put_alloc_stage]
		mut named := u64(0)
		for i in 1 .. put_stage_names.len {
			named += s1[i] - s0[i]
		}
		assert named <= stage_b, 'staging split ${named} B > staging ${stage_b} B'
		for i, name in put_stage_names {
			b := if i == put_stage_other { stage_b - named } else { s1[i] - s0[i] }
			println('  staging: ${name:-24s} ${f64(b) / sa99_rows:7.1f} B a document')
		}
		// the answers: each document's address and its alias's target
		for b in 0 .. 3 {
			assert answers[b].len == sa99_rows
			for i in [0, 1, sa99_rows / 2, sa99_rows - 1] {
				d := cx.parse('[row id="${b * sa99_rows + i}" [customer "customer-${(b * sa99_rows + i) % 100000}"] [total "${((b * sa99_rows + i) * 7) % 100000}.${(b * sa99_rows + i) % 100}"] [status "paid"]]') or {
					panic(err)
				}
				hp := store_put_prep(store_lookup(store_handle_of(h) or { panic('handle') }) or {
					panic('store')
				}, 'store-put-doc', [h, d.elements[0]])
				assert hp.ok
				assert answers[b][i] == hp.hash, 'call ${b} item ${i}: ${answers[b][i]} != ${hp.hash}'
				ar := store_stdlib_builtin('store-get-alias', [h, cx.mk_string('orders/${b * sa99_rows + i}')]) or {
					panic('store-get-alias returned none')
				}
				assert (store_arg_str(ar) or { '' }) == hp.hash, 'alias orders/${b * sa99_rows + i}'
			}
		}
		assert stage <= sa99_stage_max, 'staging allocated ${stage:.0f} B of collected memory a document (bar ${sa99_stage_max})'
		assert cold <= sa99_cold_max, 'cold reads allocated ${cold:.0f} B of collected memory a document (bar ${sa99_cold_max})'
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
	}
}
