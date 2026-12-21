module store

// cx-platform-store#99, slice P3c (the design on cx-platform-store#99; RE-PLAN
// of design-store99b 12:51 ET 12-02): a put-docs load's refs-level merges
// (the group merge a commit leaves to a job on a worker, and the commit's
// take of it) allocated about 1,677 bytes of collected memory a document,
// amortized — the 'merges' line of the census's steady table (the mean of
// calls 9..48 of 48 10,000-row w26 calls with aliases into a local columnar
// parquet warehouse, durability none). The line's budget, 150 (the design's
// re-split of 13:23 and ruling of 13:24 ET 12-02), is the refs-level merges'
// at most 100 — this slice's ceiling, asserted here — and the lineage-level
// merges' at most 50 (store_lineage_merge_bg.v, slice P3b). The test prints
// both parts, and where a refs merge's bytes go (store_refs_merge_alloc.v:
// setup, open, plan, maps, joinout, records, dead, tail, land, take).
import code { caps_set_all }
import cx
import os
import time

const ma99_rows = 10_000
const ma99_calls = 48
const ma99_steady_from = 9 // calls 9..48 (1-based)
const ma99_refs_max = 100 // bytes a document, steady: the refs-level merges

// ma99_doc is row i of w26.cx's put-docs batch: its fields string scalars, as
// `[?str …]` builds them (a parsed row takes another prep lane)
fn ma99_doc(i int) cx.Node {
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

fn ma99_batch(from int, n int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << ma99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names)),
		sw_kv('durability', cx.mk_string('none'))])
}

// ma99_settle waits for the workers a call left running to charge their bytes
fn ma99_settle() {
	for _ in 0 .. 50_000 {
		if store_put_alloc_bg == 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	panic('a put-docs worker stayed in flight for 10 s')
}

fn ma99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

fn test_a_put_docs_loads_merges_allocate_at_most_150_b_a_document_99() {
	$if cxstore_columnar ? {
		if !ma99_vgc() {
			eprintln("put-docs merges: SKIP — gc_thread_allocated is a thread's own count only under vgc")
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_merge99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		_, _, ok := store_get_open(h)
		assert ok
		mut merges := u64(0)
		mut parts := []u64{len: cold_merge_alloc_names.len}
		mut answers := []string{}
		for b in 0 .. ma99_calls {
			seq, opts := ma99_batch(b * ma99_rows, ma99_rows)
			ma99_settle()
			c0 := store_put_alloc_snapshot()
			m0 := cold_merge_alloc_snapshot()
			r := store_stdlib_builtin('store-put-docs', [h, seq, opts]) or {
				panic('store-put-docs returned none')
			}
			ma99_settle()
			c1 := store_put_alloc_snapshot()
			m1 := cold_merge_alloc_snapshot()
			items := store_seq_items(r)
			assert items.len == ma99_rows
			answers << store_arg_str(items[0]) or { '' }
			if b >= ma99_steady_from - 1 {
				merges += c1[put_alloc_merge] - c0[put_alloc_merge]
				for i in 0 .. parts.len {
					parts[i] += m1[i] - m0[i]
				}
			}
		}
		ndocs := f64((ma99_calls - ma99_steady_from + 1) * ma99_rows)
		per := f64(merges) / ndocs
		mut refs := u64(0)
		for i in 0 .. parts.len {
			refs += parts[i]
		}
		rest := if merges > refs { merges - refs } else { u64(0) }
		refs_per := f64(refs) / ndocs
		println('put-docs merges (cx-platform-store#99 P3c), mean of calls ${ma99_steady_from}..${ma99_calls}, ${ma99_rows} w26 rows a call: ${per:.0f} B a document (budget 150) = refs-level ${refs_per:.0f} (bar ${ma99_refs_max}) + lineage-level ${f64(rest) / ndocs:.0f} (P3b, budget 50)')
		for i, name in cold_merge_alloc_names {
			println('  refs merge: ${name:-8s} ${f64(parts[i]) / ndocs:8.1f} B a document')
		}
		// every call's first document is still where its alias says
		for b in 0 .. ma99_calls {
			ar := store_stdlib_builtin('store-get-alias', [h, cx.mk_string('orders/${b * ma99_rows}')]) or {
				panic('store-get-alias returned none')
			}
			assert (store_arg_str(ar) or { '' }) == answers[b], 'alias orders/${b * ma99_rows}'
		}
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
		assert refs_per <= ma99_refs_max, 'refs-level merges allocated ${refs_per:.0f} B of collected memory a document, steady (bar ${ma99_refs_max})'
	}
}
