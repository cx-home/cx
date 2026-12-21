module store

import cx
import os

// store_columnar_batch_bytes_test.v — cx-platform-store#29: what a local
// columnar table's put-docs batch allocates a row. Every byte the store
// allocates while a batch is live is a share of a collector cycle that marks
// the whole batch, and a fields-shaped row (`[row id= [customer …] [total …]
// [status …] [updated_at …]]`) has four more elements to mark than the same
// values as attributes — so the store's garbage a row is what the fields
// shape pays for, over and over (cx-platform-store#29, issuecomment-7081781930:
// 11.7 KB a row, 663 cycles a 100,000-row load).
//
// Two levers are pinned here: a batch that commits as ONE part and level
// builds no D and A records for a delta log it never writes (they were built
// for `held_recs` and dropped at the release, about 860 bytes a row), and the
// part writer's hot tree map keeps the row's node, not a whole Document a key.
// Gated on -d cxstore_columnar like store_columnar_test.v.

const cb29_rows = 2500

fn cb29_rm(path string) {
	dir := os.dir(path)
	base := os.base(path)
	for e in os.ls(dir) or { []string{} } {
		if e == base || e.starts_with(base + '.') {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
}

fn cb29_is_err(n cx.Node) bool {
	return n.is_element() && n.element().name == 'err'
}

// cb29_row — cx-platform-reference bulk-load's row, as bench/bulk/put_docs.cx
// builds it (fields-shaped)
fn cb29_row(i int) cx.Node {
	t := '[row id=\'${i}\' [customer \'c${i % 9973}\'] [total \'${(i * 37) % 100000}.${i % 100}\'] [status \'paid\'] [updated_at \'2026-10-25T00:00:00Z\']]'
	d := cx.parse(t) or { panic('parse ${t}') }
	return d.elements[0]
}

// cb29_batch puts rows from..from+n-1 in ONE put-docs call with the alias
// orders/<i> each, and answers the bytes it allocated a row
fn cb29_batch(h cx.Node, from int, n int) u64 {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << cb29_row(i)
		names << cx.mk_string('orders/${i}')
	}
	seq := store_seq(docs)
	opts := cx.mk_map([sw_kv('aliases', store_seq(names))])
	a0 := gc_total_allocated()
	r := store_stdlib_builtin_inner('store-put-docs', [h, seq, opts]) or { panic('put-docs') }
	a1 := gc_total_allocated()
	assert !cb29_is_err(r), 'put-docs refused: ${r}'
	return (a1 - a0) / u64(n)
}

fn test_a_columnar_batch_allocates_no_records_it_drops_29() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_cb29_${os.getpid()}.parquet')
		cb29_rm(path)
		defer {
			cb29_rm(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !cb29_is_err(h), 'open: ${h}'
		_ := cb29_batch(h, 0, cb29_rows) // the first commit sets the table up
		per_row := cb29_batch(h, cb29_rows, cb29_rows)
		// main 601168b: 10,699 bytes a row through the verb (the D and A
		// records 856 of it, a Document a key in the hot tree map most of the
		// rest of the 2,026 this change takes off); after: 8,673
		assert per_row <= 9600, 'a columnar put-docs batch allocated ${per_row} bytes a row (cx-platform-store#29: at most 9,600)'
		// the batch is still whole: every row and alias reads, before and
		// after a reopen (the part and level are the commit; no delta log)
		assert !os.exists(path + store_columnar_delta_suffix), 'a batch commit writes no delta log'
		for i in [0, cb29_rows - 1, cb29_rows, 2 * cb29_rows - 1] {
			key := store_stdlib_builtin_inner('store-get-alias', [h, store_str('orders/${i}')]) or {
				panic('alias')
			}
			assert !cb29_is_err(key), 'alias orders/${i}: ${key}'
			txt := store_stdlib_builtin_inner('store-get-doc-text', [h, key]) or { panic('get') }
			assert (store_arg_str(txt) or { '' }).contains("[customer 'c${i % 9973}']") || (store_arg_str(txt) or { '' }).contains('[customer c${i % 9973}]'), 'row ${i}: ${txt}'
		}
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !cb29_is_err(h2), 'reopen: ${h2}'
		key := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('orders/${2 * cb29_rows - 1}')]) or {
			panic('alias')
		}
		assert !cb29_is_err(key), 'alias after reopen: ${key}'
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

// cx-platform-store#26: a commit writes its parts on a worker while it builds
// and writes the refs level that points at them (the parts' numbers are drawn
// first; part write 229 and refs encode + push 307 of a commit's 827 writer
// samples, w26 1M on box-p). The worker's parts are the parts the one-at-a-time
// writer writes, and a part that fails on the worker fails the whole commit:
// the manifest stays as it was, no part or level of the commit is left, and
// the next batch commits and reads back.
fn test_a_commit_writes_its_parts_beside_its_refs_level_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_pw26_${os.getpid()}.parquet')
		cb29_rm(path)
		defer {
			cb29_rm(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !cb29_is_err(h), 'open: ${h}'
		_ := cb29_batch(h, 0, cb29_rows)
		mut ms, _, ok := store_get_open(h)
		assert ok

		// (a) the worker's parts: two ranges of hot rows, written by
		// store_columnar_write_parts and by store_columnar_write_part
		mut keys := []string{}
		for i in 0 .. 300 {
			j := 1_000_000 + i
			txt := '[row id="${j}" [customer "c${j % 9973}"] [total "${(j * 37) % 100000}.${j % 100}"] [status "paid"] [updated_at "2026-10-25T00:00:00Z"]]'
			k := cx.cx_text_hash(txt) or { panic(err) }
			keys << k
			ms.docs[k] = txt
		}
		ms.doc_order = keys.clone()
		base := ms.col.next
		out := store_columnar_write_parts(ms, [[0, 120], [120, 300]], base, ms.col.schemas, false)
		assert out.fail == '', out.fail
		assert out.parts.len == 2
		assert out.parts[0].n == base && out.parts[1].n == base + 1
		assert out.parts[0].rows == 120 && out.parts[1].rows == 180
		assert out.fresh == [store_columnar_part_path(ms, base), store_columnar_part_path(ms, base + 1)]
		mut one := []string{}
		for rg in [[0, 120], [120, 300]] {
			mut sc := ms.col.schemas.clone()
			ks := keys[rg[0]..rg[1]]
			mut bs := []string{}
			for k in ks {
				bs << ms.docs[k]
			}
			n, _ := store_columnar_write_part(mut ms, mut sc, ks, bs, false) or { panic(err) }
			one << store_columnar_part_path(ms, n)
		}
		for i in 0 .. 2 {
			a := os.read_bytes(out.fresh[i]) or { panic(err) }
			b := os.read_bytes(one[i]) or { panic(err) }
			assert a == b, 'part ${i}: the worker wrote ${a.len} bytes, the one-at-a-time writer ${b.len}'
		}
		for f in out.fresh {
			os.rm(f) or {}
		}
		for f in one {
			os.rm(f) or {}
		}
		ms.doc_order = []
		ms.docs = map[string]string{}

		// (b) a part the worker cannot write fails the commit whole
		man := store_col_root(ms) + store_columnar_manifest_suffix
		man0 := os.read_file(man) or { panic(err) }
		blocker := store_columnar_part_path(ms, ms.col.next)
		os.mkdir_all(blocker) or { panic(err) }
		// this table's files only (the temp directory is shared with the
		// other columnar tests), the blocker aside (the part writer's cleanup
		// removes the empty directory, as it did before)
		mine := fn [path, blocker] () []string {
			mut out := []string{}
			for e in os.ls(os.dir(path)) or { []string{} } {
				if (e == os.base(path) || e.starts_with(os.base(path) + '.'))
					&& e != os.base(blocker) {
					out << e
				}
			}
			out.sort()
			return out
		}
		before := mine()
		mut docs := []cx.Node{}
		mut names := []cx.Node{}
		for i in cb29_rows .. 2 * cb29_rows {
			docs << cb29_row(i)
			names << cx.mk_string('orders/${i}')
		}
		r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
			cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('put-docs') }
		assert cb29_is_err(r), 'a commit whose part cannot be written answers an error: ${r}'
		assert (os.read_file(man) or { '' }) == man0, 'the manifest is as it was'
		after := mine()
		assert after == before, 'no part or level of the failed commit is left: extra ${after.filter(it !in before)}, gone ${before.filter(it !in after)}'
		os.rmdir(blocker) or {}
		_ := cb29_batch(h, 2 * cb29_rows, cb29_rows)
		for i in [0, cb29_rows - 1, 2 * cb29_rows, 3 * cb29_rows - 1] {
			key := store_stdlib_builtin_inner('store-get-alias', [h, store_str('orders/${i}')]) or {
				panic('alias')
			}
			assert !cb29_is_err(key), 'alias orders/${i}: ${key}'
		}
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !cb29_is_err(h2), 'reopen: ${h2}'
		key := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('orders/${3 * cb29_rows - 1}')]) or {
			panic('alias')
		}
		assert !cb29_is_err(key), 'alias after reopen: ${key}'
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}
