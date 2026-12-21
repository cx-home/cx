module store

// cx-platform-store#99 slice 3, the commit's buffers (the design on
// cx-platform-store#99, issuecomment-7346287876; ceiling re-split by RE-PLAN 2
// on the steady census, issuecomment-7349850286): a put-docs call's commit
// built its working memory anew at every commit — the part writer's list of
// documents (a cx.Document is 272 bytes, and its one-node element list its own
// allocation), the refs level's records, a 32-byte root allocation a row, the
// level image with its offset, sort and hash lists. The commit state holds
// them now (ColState: cdocs, cals, roots, enc, pbuf) and reuses them from
// commit to commit. Lineage (P3b) and the level merges (P3c) are other pieces.
//
// The number, read by the census counters (store_put_docs_alloc.v), which read
// gc_thread_allocated around each phase and so do not depend on the box: the
// steady put-docs call — the mean of calls 9..12 of 10,000 rows of w26's shape
// (five fields, string scalars), with aliases, into a fresh local columnar
// warehouse (parquet, durability none) — allocates at most 200 B a document in
// its commit+parts phase (963 before).
import code { caps_set_all }
import cx
import os
import time

const ca99_rows = 10_000
const ca99_ceiling = 200
const ca99_calls = 12
const ca99_steady_from = 9 // calls 9..12 (1-based) are read

// ca99_doc is row i of w26.cx's put-docs batch (as store_put_docs_alloc_99_test's
// pa99_doc): its fields string scalars, as `[?str …]` builds them
fn ca99_doc(i int) cx.Node {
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

fn ca99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << ca99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

// ca99_settle waits for the workers a call left running to charge their bytes
fn ca99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn ca99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

fn test_a_put_docs_commit_reuses_its_buffers_99() {
	$if cxstore_columnar ? {
		if !ca99_vgc() {
			eprintln('commit buffers: SKIP — gc_thread_allocated is a thread\'s own count only under vgc')
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_commit_alloc99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		mut sums := []u64{len: put_alloc_names.len}
		for b in 0 .. ca99_calls {
			seq, opts := ca99_batch(b * ca99_rows, ca99_rows)
			ca99_settle()
			c0 := store_put_alloc_snapshot()
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			ca99_settle()
			c1 := store_put_alloc_snapshot()
			assert store_seq_items(r).len == ca99_rows
			if b + 1 >= ca99_steady_from {
				for i in [put_alloc_commit, put_alloc_merge, put_alloc_lineage] {
					sums[i] += c1[i] - c0[i]
				}
			}
		}
		n := u64(ca99_rows * (ca99_calls - ca99_steady_from + 1))
		mut table := 'put-docs commit side (cx-platform-store#99), mean of calls ${ca99_steady_from}..${ca99_calls}, ${ca99_rows} w26 rows a call with aliases, local columnar parquet, durability none:\n'
		for i in [put_alloc_commit, put_alloc_merge, put_alloc_lineage] {
			table += '  ${put_alloc_names[i]:-13s} ${sums[i]:12} B  ${f64(sums[i]) / f64(n):8.0f} B a document\n'
		}
		per := sums[put_alloc_commit] / n
		table += '  commit+parts ${per} B a document (ceiling ${ca99_ceiling}; merges and lineage are P3c / P3b)'
		println(table)
		// every row is still read back from the committed state
		for i in [0, ca99_rows + 17, ca99_calls * ca99_rows - 1] {
			got := store_stdlib_builtin('store-get-alias-doc', [h, cx.mk_string('orders/${i}')]) or {
				panic('store-get-alias-doc returned none')
			}
			text := cx.cx_emit_node_str(got, false)
			assert text.starts_with('[row') && text.contains('customer-${i % 100000}')
				&& text.contains('${(i * 7) % 100000}.${i % 100}'), 'orders/${i} read back ${text}'
		}
		assert per <= ca99_ceiling, 'the commit+parts phase allocated ${per} B a document (ceiling ${ca99_ceiling})\n${table}'
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
	}
}
