module store

// https://github.com/cx-home/cx-platform-store/issues/99 (slice 1, the address lane): a put-docs
// call's prep — each document's canonical text and address through the node lane — allocated
// ~1 KB of collected memory a document on w26's shape (a text builder and its copy, a SHA-256
// state and its checksum, the address, quoting scratch strings, and an argument list per
// document). The prep range now owns one cx.NodeHashScratch and hands each document itself,
// so a document's prep is its answers (text + address, ~195 B), its PutPrep slot and the one-node
// list a columnar part reads: at most 300 B a document, read by this thread's allocation counter
// (gc_thread_allocated, vgc) around one range over the third batch of three, 10,000 rows of w26's
// shape with aliases into a local columnar parquet warehouse (durability none). The range's
// answers are store_put_prep's, document by document.
import code { caps_set_all }
import cx
import os

const pp99_rows = 10_000

// pp99_doc is row i of w26.cx's put-docs batch, its fields string scalars as `[?str …]` builds them
fn pp99_doc(i int) cx.Node {
	statuses := ['new', 'paid', 'shipped', 'closed']
	d := cx.parse('[row id="${i}" [customer "customer-${i % 100000}"] [total "${(i * 7) % 100000}.${i % 100}"] [status "${statuses[i % 4]}"] [updated_at "2026-10-${i % 28 + 1}T12:${i % 60}:00Z"]]') or {
		panic(err)
	}
	return d.elements[0]
}

fn pp99_batch(from int, n int) ([]cx.Node, cx.Node) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << pp99_doc(i)
		names << cx.mk_string('orders/${i}')
	}
	return docs, cx.mk_map([sw_kv('aliases', store_seq(names)), sw_kv('durability', cx.mk_string('none'))])
}

fn pp99_vgc() bool {
	$if vgc ? {
		return true
	} $else {
		return false
	}
}

fn test_a_put_docs_prep_costs_a_document_its_answers_99() {
	$if cxstore_columnar ? {
		if !pp99_vgc() {
			eprintln('put-docs prep: SKIP — gc_thread_allocated is a thread\'s own count only under vgc')
			return
		}
		caps_set_all()
		dir := os.join_path(os.temp_dir(), 'cx_prep99_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		ms, _, ok := store_get_open(h)
		assert ok
		for b in 0 .. 2 {
			docs, opts := pp99_batch(b * pp99_rows, pp99_rows)
			r := store_stdlib_builtin('store-put-docs', [h, store_seq(docs), opts]) or {
				panic('store-put-docs returned none')
			}
			assert store_seq_items(r).len == pp99_rows
		}
		docs, _ := pp99_batch(2 * pp99_rows, pp99_rows)
		// warm: the range's first call
		store_put_docs_prep_range(ms, h, docs, 0, 100)
		before := gc_thread_allocated()
		preps := store_put_docs_prep_range(ms, h, docs, 0, docs.len)
		per := f64(gc_thread_allocated() - before) / f64(docs.len)
		mut text := 0
		for p in preps {
			text += p.hash.len + p.canonical.len
		}
		println('put-docs prep (cx-platform-store#99): ${pp99_rows} w26 rows, call 3 of 3, local columnar parquet: ${per:.1f} B a document (text + address ${f64(text) / f64(docs.len):.1f} B)')
		assert preps.len == docs.len
		for i in [0, 1, 777, 5000, docs.len - 1] {
			one := store_put_prep(ms, 'store-put-doc', [h, docs[i]])
			assert preps[i].ok && one.ok, 'doc ${i}'
			assert preps[i].hash == one.hash, 'doc ${i}: address ${preps[i].hash} != ${one.hash}'
			assert preps[i].canonical == one.canonical, 'doc ${i}: text'
			assert preps[i].parsed == one.parsed, 'doc ${i}: parsed'
		}
		assert per <= 300.0, 'the prep allocated ${per:.1f} B a document (bar 300)'
		store_stdlib_builtin('store-close', [h]) or { panic('store-close returned none') }
	}
}
