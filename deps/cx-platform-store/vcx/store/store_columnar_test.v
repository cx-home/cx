module store

import code
import cx
import cxstore
import os

// store_columnar_test.v — #129 PR-D / D5 (#76) acceptance gate (spec/02-working/
// cxstore_columnar_backend.md §9), driven through the LIVE `[$store]` verb engine
// (store_stdlib_builtin_inner) — no engine-only island. The body is gated on
// `-d cxstore_columnar` (matching the backend's feature gate) AND needs the Arrow
// build (`-d cx_arrow_files` + libcx_arrow); without the flags this is a no-op, so
// the default `test-vcx-code` build compiles clean and never references an
// Arrow-gated symbol. The dedicated gate target is `make test-vcx-columnar`.
//
// store_columnar_open is the real open engine (the cap_guard sits in the
// stdlib_store.v dispatcher store_open_columnar, exercised by the CX/conformance
// layer; here we drive the persistence + verb engine the dispatcher forwards to).

fn col_is_err(n cx.Node) bool {
	return n.is_element() && (n.element()).name == 'err'
}

// col_land commits a columnar store's records since its last commit as a part
// (cx-platform-store#14/#26), so a test that reads the part — or the pushdown
// flag the commit derives — sees every put.
fn col_land(h cx.Node) {
	id := store_handle_of(h) or { panic('no handle') }
	mut ms := store_lookup(id) or { panic('no store') }
	store_persist(mut ms) or { panic('land: ${err}') }
}

// col_only_part answers the path of a table's one part file — what a test that
// lands its puts in ONE commit reads (store.md §8).
fn col_only_part(h cx.Node) string {
	$if cxstore_columnar ? {
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		assert ms.col != unsafe { nil } && ms.col.parts.len == 1, 'expected one part, got ${if ms.col == unsafe { nil } { -1 } else { ms.col.parts.len }}'
		return store_columnar_part_path(ms, ms.col.parts[0].n)
	}
	return ''
}

// col_rm_table removes every file of the local table at `path` (its single
// file, sidecars, delta log, manifest, parts, levels, lineage and lock).
fn col_rm_table(path string) {
	dir := os.dir(path)
	base := os.base(path)
	for e in os.ls(dir) or { []string{} } {
		if e == base || e.starts_with(base + '.') {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
}

fn col_str(n cx.Node) string {
	return store_arg_str(n) or { panic('expected scalar result, got ${n.kind().name()}') }
}

// GATE 1 (round-trip + self-describing reopen) + GATE 6 (interop: the reopen reads
// the file back through the production vcx/arrow reader, i.e. the file IS standard
// Parquet/Arrow).
fn test_columnar_roundtrip_reopen() {
	$if cxstore_columnar ? {
		for enc in ['parquet', 'arrow-ipc'] {
			ext := if enc == 'arrow-ipc' { 'arrow' } else { 'parquet' }
			path := os.join_path(os.temp_dir(), 'cxcol_rt_${os.getpid()}.${ext}')
			col_rm_table(path)
			os.rm(path + '.cxstore-aliases') or {}
			defer {
				col_rm_table(path)
				os.rm(path + '.cxstore-delta') or {}
			}
			h := store_columnar_open('document+file://${path}', path, enc, 'zstd', false, '')
			assert !col_is_err(h), 'open err (${enc}): ${h}'

			docs := [
				'[event [level "error"] [ts 1] [msg "boom"]]',
				'[event [level "info"] [ts 2] [msg "ok"]]',
				'[event [level "error"] [ts 3] [msg "again"]]',
			]
			mut keys := []string{}
			for d in docs {
				r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or {
					panic('put none (${enc})')
				}
				assert !col_is_err(r), 'put err (${enc}): ${r}'
				keys << col_str(r)
			}
			// cx-platform-store#14: the puts are durable in the delta log
			// before any compaction — the reopen below replays it over the
			// (absent) snapshot.
			assert os.exists(path + '.cxstore-delta'), 'delta log not written (${enc})'

			// Self-describing reopen (read-only): same docs, byte-identical canonical.
			h2 := store_columnar_open('document+file://${path}', path, enc, 'zstd', true, '')
			assert !col_is_err(h2), 'reopen err (${enc}): ${h2}'
			for i, k in keys {
				r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
					panic('get none (${enc})')
				}
				got := col_str(r)
				want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
				assert got == want, 'roundtrip mismatch (${enc}) ${k}: got=${got} want=${want}'
			}
			// The last writable handle's close commits the log as a part
			// (store.md §8): the manifest and its parts are the collection, each
			// part a standard file, the log is gone.
			store_stdlib_builtin_inner('store-close', [h]) or { panic('close none (${enc})') }
			assert os.exists(path + '.manifest'), 'manifest not written at close (${enc})'
			part := path + '.part-1.${ext}'
			assert os.exists(part), 'the close commits the puts as part 1 (${enc})'
			magic := if enc == 'arrow-ipc' { 'ARROW1' } else { 'PAR1' }
			pbytes := os.read_bytes(part) or { panic('read part (${enc})') }
			assert pbytes.len > magic.len && pbytes[..magic.len].bytestr() == magic, 'the part is a standard ${enc} file'
			assert !os.exists(path), 'a table with parts writes no single file (${enc})'
			assert !os.exists(path + '.cxstore-delta'), 'delta log survived the close (${enc})'
			h3 := store_columnar_open('document+file://${path}', path, enc, 'zstd', true, '')
			assert !col_is_err(h3), 'reopen after close err (${enc}): ${h3}'
			for i, k in keys {
				r := store_stdlib_builtin_inner('store-get-doc-text', [h3, store_str(k)]) or {
					panic('get none (${enc})')
				}
				want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
				assert col_str(r) == want, 'roundtrip after close mismatch (${enc}) ${k}'
			}
		}
	}
}

// GATE 2 (doc-identity universality): the store-key in a columnar store == the
// store-key in a mem:// store (same strict-canonical hash, substrate-invariant).
fn test_columnar_doc_identity_universal() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_id_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		doc := '[record [id 42] [name "Acme"] [active +]]'

		col := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !col_is_err(col), 'columnar open err: ${col}'
		rc := store_stdlib_builtin_inner('store-put-doc-text', [col, store_str(doc)]) or {
			panic('col put none')
		}
		k_col := col_str(rc)

		mem := store_open_impl('mem://', '', '', false, true, map[string]string{})
		assert !col_is_err(mem), 'mem open err: ${mem}'
		rm := store_stdlib_builtin_inner('store-put-doc-text', [mem, store_str(doc)]) or {
			panic('mem put none')
		}
		k_mem := col_str(rm)

		assert k_col == k_mem, 'doc-identity not universal: columnar=${k_col} mem=${k_mem}'
	}
}

// GATE 3 (migrate): migrate a mem:// collection → columnar and back; all
// store-keys preserved (doc-identity is substrate-invariant; columnar interops at
// the document level via the migrate fallback).
fn test_columnar_migrate_roundtrip() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_mig_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		docs := [
			'[m [a 1]]',
			'[m [a 2]]',
			'[m [a 3]]',
		]
		mem := store_open_impl('mem://', '', '', false, true, map[string]string{})
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [mem, store_str(d)]) or {
				panic('mem put')
			}
			keys << col_str(r)
		}

		col := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		mr := store_stdlib_builtin_inner('store-migrate', [mem, col]) or { panic('migrate none') }
		assert !col_is_err(mr), 'migrate err: ${mr}'

		// reopen the columnar store: every store-key is preserved and the doc it
		// resolves to re-hashes to that key (doc-identity is substrate-invariant;
		// the byte form may re-canonicalize across a subtree→document migrate, but
		// the store-key — the SHA-256 of strict-canonical bytes — does not).
		col2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		for k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [col2, store_str(k)]) or {
				panic('col get')
			}
			got := col_str(r)
			rehash := cx.cx_text_hash(got) or { panic('rehash') }
			assert rehash == k, 'migrated doc ${k} no longer hashes to its key (got rehash ${rehash})'
		}

		// migrate back columnar → fresh mem; keys preserved.
		mem2 := store_open_impl('mem://', '', '', false, true, map[string]string{})
		mr2 := store_stdlib_builtin_inner('store-migrate', [col2, mem2]) or { panic('migrate-back none') }
		assert !col_is_err(mr2), 'migrate-back err: ${mr2}'
		for k in keys {
			r := store_stdlib_builtin_inner('store-exists', [mem2, store_str(k)]) or {
				panic('exists')
			}
			present := if r.is_scalar_node() { cx.scalar_value_str_public(r.scalar_value()) } else { '' }
			assert present == 'true', 'key ${k} lost on migrate-back (exists=${r})'
		}
	}
}

// GATE 5 (heterogeneity totality): an irregular collection (varied shapes) stores
// and round-trips byte-identically via the blob path — fidelity + doc-identity are
// preserved regardless of shape.
fn test_columnar_heterogeneity_totality() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_het_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		docs := [
			'[a [x 1]]',
			'[b [nested [deep [v "z"]]] [list 1 2 3]]',
			"[c 'just a scalar body']",
			'[d [k "v"] [k2 [inner +]]]',
		]
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or {
				panic('put')
			}
			keys << col_str(r)
		}
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		for i, k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
				panic('get')
			}
			got := col_str(r)
			want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
			assert got == want, 'irregular doc ${k} not byte-identical'
		}
	}
}

// GATE 7 (integrity): a tampered __cx_doc that no longer re-hashes to its __cx_key
// is a HARD error on reopen (CXER1120) — never a silent wrong doc.
fn test_columnar_integrity_rehash_guard() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_int_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc [v 1]]')]) or {
			panic('put')
		}
		key := col_str(r)

		// Tamper the live body so it no longer hashes to its key, then commit a
		// corrupted part.
		id := store_handle_of(h) or { panic('no handle') }
		mut ms := store_lookup(id) or { panic('no store') }
		ms.docs[key] = '[doc [v 999]]' // different bytes, same key
		store_columnar_flush(mut ms) or { panic('flush: ${err.msg()}') }

		// store.md §8: every read re-hashes __cx_doc against __cx_key — the
		// reopened table HARD-errors at the read (integrity), never returning
		// the wrong doc.
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !col_is_err(h2), 'a table with parts opens without reading its rows: ${h2}'
		g := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(key)]) or {
			panic('get none')
		}
		assert col_is_err(g) && col_err_code(g) == 'cx-err:CXER1120', 'expected CXER1120 at the read, got ${g}'

		// A single-file table is read whole at open: a tampered row fails the
		// open itself.
		lpath := os.join_path(os.temp_dir(), 'cxcol_intl_${os.getpid()}.parquet')
		col_rm_table(lpath)
		defer {
			col_rm_table(lpath)
		}
		framed := store_columnar_frame([key], ['[doc [v 999]]'], []ColumnarFieldSpec{}, 'zstd') or {
			panic('frame: ${err}')
		}
		store_columnar_write_file(framed, lpath, 'parquet') or { panic('write: ${err}') }
		h3 := store_columnar_open('document+file://${lpath}', lpath, 'parquet', 'zstd', true, '')
		assert col_is_err(h3) && col_err_code(h3) == 'cx-err:CXER1120', 'tampered single file must fail reopen, got: ${h3}'
	}
}

// Step 2 — schema union + scalar column promotion: a homogeneous record
// collection promotes its top-level scalar fields to typed columns (so the file
// carries projectable/predicate columns alongside the __cx_doc anchor), sets
// columnar_pushdown, and still round-trips byte-identically.
fn test_columnar_scalar_promotion() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_promote_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		// homogeneous: same scalar fields (level::string, ts::int, ratio::float, ok::bool)
		docs := [
			'[event [level "error"] [ts 1] [ratio 0.5] [ok +]]',
			'[event [level "info"] [ts 2] [ratio 0.9] [ok -]]',
			'[event [level "warn"] [ts 3] [ratio 0.1] [ok +]]',
		]
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or {
				panic('put')
			}
			keys << col_str(r)
		}

		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		assert ms.columnar_pushdown, 'homogeneous records must promote columns (pushdown)'

		// The written file carries the reserved columns PLUS the promoted scalar
		// fields, typed by union — proving it is a real columnar projection, not
		// just the __cx_doc blob. (String columns report an empty type_name —
		// string is the implicit CXCol default; `+`/`-` with no type context are
		// text → string, not bool.)
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read: ${err}') }
		doc := cx.parse_data_bin(framed) or { panic('decode: ${err}') }
		td := store_columnar_table_of(doc) or { panic('no table') }
		mut byname := map[string]string{}
		for c in td.cols {
			byname[c.name] = c.type_name
		}
		assert '__cx_key' in byname && '__cx_doc' in byname, 'reserved cols missing: ${byname}'
		assert 'level' in byname && byname['level'] in ['', 'string'], 'level col: ${byname}'
		assert 'ok' in byname && byname['ok'] in ['', 'string'], 'ok col: ${byname}'
		assert byname['ts'] == 'int', 'ts col: ${byname}'
		assert byname['ratio'] == 'float', 'ratio col: ${byname}'

		// Reopen: docs byte-identical AND pushdown re-derived true.
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		id2 := store_handle_of(h2) or { panic('no handle2') }
		ms2 := store_lookup(id2) or { panic('no store2') }
		assert ms2.columnar_pushdown, 'pushdown not re-derived on reopen'
		for i, k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
				panic('get')
			}
			want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
			assert col_str(r) == want, 'promoted-store doc ${k} not byte-identical'
		}
	}
}

// G3-Q2=a done right — one-level-nested promotion via column FLATTENING: a flat
// scalar sub-record `[meta [src …] [seq …]]` promotes to real typed columns
// `meta.src` / `meta.seq` (not a blob, not a serialized string), round-trips
// byte-identically, and a name seen in MORE THAN ONE shape stays unpromoted.
fn test_columnar_nested_flattening() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_flat_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		docs := [
			'[event [level "error"] [meta [src "a"] [seq 1]]]',
			'[event [level "info"] [meta [src "b"] [seq 2]]]',
		]
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
			keys << col_str(r)
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		assert ms.columnar_pushdown, 'flat sub-record must promote (pushdown)'

		// the file carries FLATTENED typed columns meta.src (string) + meta.seq (int).
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read') }
		doc := cx.parse_data_bin(framed) or { panic('decode') }
		td := store_columnar_table_of(doc) or { panic('no table') }
		mut byname := map[string]string{}
		for c in td.cols {
			byname[c.name] = c.type_name
		}
		assert 'meta.src' in byname && byname['meta.src'] in ['', 'string'], 'meta.src col: ${byname}'
		assert byname['meta.seq'] == 'int', 'meta.seq col: ${byname}'
		assert 'level' in byname, 'level col: ${byname}'

		// byte-identical round-trip (reconstruction via __cx_doc, untouched by flattening).
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		for i, k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or { panic('get') }
			want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
			assert col_str(r) == want, 'nested-flattened doc ${k} not byte-identical'
		}
	}
}

// A field seen in MORE THAN ONE shape (scalar vs sub-record) is NOT promoted —
// keeps column-null ⟺ path-absent so pushdown stays exact.
fn test_columnar_mixed_shape_not_promoted() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_mix_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		// `info` is a scalar in doc 1 but a sub-record in doc 2 → mixed → unpromoted.
		for d in ['[r [info "x"] [n 1]]', '[r [info [a 1]] [n 2]]'] {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read') }
		doc := cx.parse_data_bin(framed) or { panic('decode') }
		td := store_columnar_table_of(doc) or { panic('no table') }
		mut names := []string{}
		for c in td.cols {
			names << c.name
		}
		// `n` (consistently scalar) promotes; `info` (mixed) and `info.a` do NOT.
		assert 'n' in names, 'n should promote: ${names}'
		assert 'info' !in names, 'mixed-shape info must NOT promote: ${names}'
		assert 'info.a' !in names, 'mixed-shape info.a must NOT promote: ${names}'
	}
}

// An irregular collection (no uniformly-scalar field) promotes NO columns
// (columnar_pushdown=false, blob fallback) and still round-trips byte-identically.
fn test_columnar_irregular_no_promotion() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_irr_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		// `v` is scalar in one doc but nested in another → disqualified (would make
		// pushdown unsound); no other shared scalar field → nothing promotable.
		docs := [
			'[a [v 1]]',
			'[b [v [nested [x 2]]]]',
		]
		for d in docs {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		assert !ms.columnar_pushdown, 'irregular collection must NOT promote (got pushdown)'

		// The DECLINE direction at the LIVE VERB (stream 17 W7 ruled
		// engagement witness — §7 honest reporting): [$store:status]
		// reports columnar-pushdown=false, never a silent full-scan
		// masquerading as pushdown. (The engage direction's verb-level
		// twin is test_columnar_status_observables.)
		st := store_stdlib_builtin_inner('store-status', [h]) or { panic('status') }
		assert col_attr(st, 'columnar-pushdown') == 'false', 'verb must report pushdown=false: ${st}'

		// totality: both docs still round-trip byte-identically (blob fallback).
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read') }
		rdoc := cx.parse_data_bin(framed) or { panic('decode') }
		td := store_columnar_table_of(rdoc) or { panic('no table') }
		assert td.cols.len == 2, 'irregular store must be blob-only (2 cols), got ${td.cols.len}'
	}
}

fn col_seq_len(n cx.Node) int {
	if n.is_element() {
		return n.element().items.len
	}
	return -1
}

fn col_attr(n cx.Node, name string) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == name {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// Introspection (§4): a columnar store reports its OWN observables (row count,
// encoding, codec, pushdown flag, column count) and NOT object-graph / remote
// metrics (doc-identity only — no fabricated object_count, not remote).
fn test_columnar_status_observables() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_st_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		for d in ['[r [a 1] [b "x"]]', '[r [a 2] [b "y"]]'] {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		st := store_stdlib_builtin_inner('store-status', [h]) or { panic('status') }
		assert col_attr(st, 'backend') == 'columnar', 'backend: ${st}'
		assert col_attr(st, 'encoding') == 'parquet', 'encoding: ${st}'
		assert col_attr(st, 'codec') == 'zstd', 'codec: ${st}'
		assert col_attr(st, 'columnar-pushdown') == 'true', 'pushdown: ${st}'
		assert col_attr(st, 'docs') == '2', 'docs: ${st}'
		assert col_attr(st, 'columns') == '4', 'columns (2 reserved + a,b): ${st}'
		// object-identity / remote metrics are NOT-APPLICABLE → absent (not 0/true).
		assert col_attr(st, 'objects') == '', 'object_count must be absent: ${st}'
		assert col_attr(st, 'remote') == '', 'columnar is not remote: ${st}'
	}
}

// GATE 4 — query pushdown: a column-projecting query over a promoted column runs
// the columnar scan (pushdown), while a structural / non-promoted-field query
// falls back to row materialization (no pushdown) — both return the correct rows.
fn test_columnar_query_pushdown() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_q_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		docs := [
			'[event [level "error"] [ts 1] [meta [src "alpha"]]]',
			'[event [level "info"] [ts 2] [meta [src "beta"]]]',
		]
		for d in docs {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }

		// PUSHDOWN: //level is a promoted depth-1 scalar column → the columnar
		// executor answers it (some), reading only that column.
		pd := store_columnar_query_matches(ms, '//level') or {
			panic('expected pushdown for //level')
		}
		assert pd.len == 2, 'pushdown //level should match 2 rows, got ${pd.len}'

		// PUSHDOWN over a FLATTENED one-level-nested column (G3-Q2=a done right):
		// `meta` is a flat scalar sub-record → promoted to a `meta.src` column, so
		// //meta/src pushes down to that column.
		pn := store_columnar_query_matches(ms, '//meta/src') or {
			panic('expected pushdown for //meta/src (flattened column)')
		}
		assert pn.len == 2, 'pushdown //meta/src should match 2 rows, got ${pn.len}'

		// FALLBACK (pushdown=false): a bare `//src` names no column (the column is
		// `meta.src`); `//meta` names the parent, not a leaf column; a 3-segment path
		// is not column-projectable → all decline (none) → caller materializes.
		if _ := store_columnar_query_matches(ms, '//src') {
			assert false, '//src (no such column; flattened is meta.src) must NOT push down'
		}
		if _ := store_columnar_query_matches(ms, '//meta') {
			assert false, '//meta (parent, not a leaf column) must NOT push down'
		}
		if _ := store_columnar_query_matches(ms, '//a/b/c') {
			assert false, 'a 3-segment path must NOT push down'
		}

		// LIVE verb correctness, BOTH paths: //level (pushdown) and //src (fallback
		// materialization) return the correct rows through the same [$store:query].
		r1 := store_stdlib_builtin_inner('store-query', [h, store_str('//level')]) or { panic('q1') }
		assert col_seq_len(r1) == 2, 'verb //level should return 2, got ${col_seq_len(r1)}'
		r2 := store_stdlib_builtin_inner('store-query', [h, store_str('//src')]) or { panic('q2') }
		assert col_seq_len(r2) == 2, 'verb //src (fallback) should return 2, got ${col_seq_len(r2)}'

		// SHAPE PARITY (#711 item 8, ruling L97): one store, one query, both
		// executors — the columnar column projection and the row scan MUST emit
		// the byte-identical flat provenance-bearing relation.
		row_pairs, _, row_ok := store_query_scan(ms, '//level')
		assert row_ok, 'row scan must answer //level'
		src := store_source_ref(ms, '//level')
		mut col_tuples := []cx.Node{}
		for p in pd {
			col_tuples << store_query_tuple(p.hash, src, p.node)
		}
		mut row_tuples := []cx.Node{}
		for p in row_pairs {
			row_tuples << store_query_tuple(p.hash, src, p.node)
		}
		// (cx_emit_node_str: the columnar lane builds without -d cx_platform, so
		// module `code`'s render_canonical is out of reach — the cx emitter is
		// the same canonical text.)
		col_rendered := cx.cx_emit_node_str(store_seq(col_tuples), false)
		row_rendered := cx.cx_emit_node_str(store_seq(row_tuples), false)
		assert col_rendered == row_rendered, 'columnar vs row relation must be byte-identical (L97 shape parity):\ncolumnar: ${col_rendered}\nrow:      ${row_rendered}'
		// The live verb's answer IS that relation (tuples carry doc= + source=).
		live_rendered := cx.cx_emit_node_str(r1, false)
		assert live_rendered == col_rendered, 'live [$store:query] must emit the same relation, got ${live_rendered}'
	}
}

// Q6 exactness gate (RULED #766/#767/#768): the pushdown answers ONLY when
// provably exact — every precondition failure declines to the row scan, and
// the live verb's answer equals the row scan's either way.
fn test_columnar_pushdown_exactness_envelope() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_env_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		docs := [
			// `level` also occurs NESTED (depth 2, under `wrap`) in doc 3 →
			// occurs-only-top-level fails for `level`; `ts` stays top-only.
			// `ratio` is DECIMAL → float column, coerced → non-exact.
			// `tag` is duplicated top-level in doc 2 → force-complex.
			'[event [level "error"] [ts 1] [ratio 0.5] [tag "a"]]',
			'[event [level "info"] [ts 2] [ratio 0.9] [tag "b"] [tag "c"]]',
			'[event [ts 3] [wrap [level "nested"]]]',
		]
		for d in docs {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }

		// deep occurrence: `//level` must DECLINE (a column answer would omit
		// the nested match the row scan finds).
		if _ := store_columnar_query_matches(ms, '//level') {
			assert false, '//level must decline: `level` occurs nested (occurs-only-top-level)'
		}
		// the row scan finds all three (2 top-level + 1 nested).
		lv := store_stdlib_builtin_inner('store-query', [h, store_str('//level')]) or { panic('q') }
		assert col_seq_len(lv) == 3, '//level row scan must find 3 (incl. nested), got ${col_seq_len(lv)}'

		// non-exact column: `ratio` is decimal-sourced (float column, coerced)
		// → decline; the row scan answers with the EXACT stored leaves.
		if _ := store_columnar_query_matches(ms, '//ratio') {
			assert false, '//ratio must decline: decimal-sourced float column is non-exact'
		}
		rt := store_stdlib_builtin_inner('store-query', [h, store_str('//ratio')]) or { panic('q') }
		assert col_seq_len(rt) == 2, '//ratio row scan must find 2, got ${col_seq_len(rt)}'

		// duplicated top-level name: `tag` force-complex → no column → decline.
		if _ := store_columnar_query_matches(ms, '//tag') {
			assert false, '//tag must decline: duplicated top-level name is force-complex'
		}
		tg := store_stdlib_builtin_inner('store-query', [h, store_str('//tag')]) or { panic('q') }
		assert col_seq_len(tg) == 3, '//tag row scan must find 3 (dup preserved), got ${col_seq_len(tg)}'

		// absolute/relative forms address the per-doc ROOT (document-node
		// anchoring, #768) — never column-projectable.
		if _ := store_columnar_query_matches(ms, '/ts') {
			assert false, '/ts (absolute) must decline: roots vary per doc'
		}
		if _ := store_columnar_query_matches(ms, 'ts') {
			assert false, 'ts (relative) must decline'
		}

		// the sound survivor: `ts` is top-only, int, native → pushes down and
		// equals the row scan byte-for-byte.
		pd := store_columnar_query_matches(ms, '//ts') or {
			panic('expected pushdown for //ts (top-only, exact int column)')
		}
		assert pd.len == 3, 'pushdown //ts should match 3 rows, got ${pd.len}'
		row_pairs, _, row_ok := store_query_scan(ms, '//ts')
		assert row_ok, 'row scan must answer //ts'
		src := store_source_ref(ms, '//ts')
		mut col_tuples := []cx.Node{}
		for p in pd {
			col_tuples << store_query_tuple(p.hash, src, p.node)
		}
		mut row_tuples := []cx.Node{}
		for p in row_pairs {
			row_tuples << store_query_tuple(p.hash, src, p.node)
		}
		assert cx.cx_emit_node_str(store_seq(col_tuples), false) == cx.cx_emit_node_str(store_seq(row_tuples), false), '//ts columnar vs row must be byte-identical'
	}
}

// ColStubS3 — an in-memory S3 transport for the hermetic s3-columnar gate (no live
// S3). Mirrors the s3-subtree test stub; two stores sharing one stub model a reopen
// against the same bucket.
@[heap]
struct ColStubS3 {
mut:
	blobs map[string][]u8
	puts  []string // every PUT's key, in order (cx-platform-store#26 s3 parts)
}

fn (t &ColStubS3) fetch(method string, key string) (int, []u8, bool) {
	match method {
		'HEAD' {
			return if key in t.blobs { 200 } else { 404 }, []u8{}, true
		}
		'GET' {
			if v := t.blobs[key] {
				return 200, v, true
			}
			return 404, []u8{}, true
		}
		else {
			return 400, []u8{}, true
		}
	}
}

fn (mut t ColStubS3) store(key string, body []u8) (int, bool) {
	t.puts << key
	t.blobs[key] = body.clone()
	return 200, true
}

fn (mut t ColStubS3) remove(key string) (int, bool) {
	t.blobs.delete(key)
	return 204, true
}

fn (t &ColStubS3) keys() []string {
	return t.blobs.keys()
}

fn (t &ColStubS3) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

// GATE (G3-Q5=b) — s3-hosted columnar: the columnar file is a single s3 object;
// put / reopen / get round-trips through the live verbs over an in-memory stub,
// and column promotion (pushdown) still holds over s3.
fn test_columnar_s3_roundtrip() {
	$if cxstore_columnar ? {
		mut stub := &ColStubS3{}
		mut ms := &MemStore{
			url:             'document+s3://bucket/events.parquet'
			backend:         'columnar'
			model:           'document'
			encoding:        'parquet'
			compression:     'zstd'
			is_open:         true
			columnar_s3:     S3Transport(stub)
			columnar_s3_key: 'events.parquet'
		}
		id := store_register(ms)
		h := store_handle_element(id, ms)
		docs := [
			'[event [level "error"] [ts 1]]',
			'[event [level "info"] [ts 2]]',
		]
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or {
				panic('s3 put')
			}
			keys << col_str(r)
		}
		assert 'events.parquet.manifest' in stub.blobs, 's3 columnar manifest object not written'

		// reopen: a fresh store over the SAME stub bucket → load the object.
		mut ms2 := &MemStore{
			url:             'document+s3://bucket/events.parquet'
			backend:         'columnar'
			model:           'document'
			encoding:        'parquet'
			compression:     'zstd'
			is_open:         true
			columnar_s3:     S3Transport(stub)
			columnar_s3_key: 'events.parquet'
		}
		store_columnar_load_s3(mut ms2) or { panic('s3 reopen: ${err.msg()}') }
		id2 := store_register(ms2)
		h2 := store_handle_element(id2, ms2)
		for i, k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
				panic('s3 get')
			}
			want := cx.cx_text_canonical(docs[i]) or { panic('canon') }
			assert col_str(r) == want, 's3 roundtrip mismatch ${k}'
		}
		assert ms2.columnar_pushdown, 's3-backed columnar must still promote level/ts'
	}
}

// G3-Q3=a done right — declared ?schema= pins the table: a conforming doc is
// accepted, a non-conforming doc is REJECTED (CXER1115) at put time, via the
// existing cx-stdlib/validate engine.
fn test_columnar_declared_schema() {
	$if cxstore_columnar ? {
		schema_src := '[schema of=event]\n[event\n  [elem level [card "1..1"]]\n  [elem ts [card "1..1"]]\n]\n[type level::string]\n[type ts::int]\n'
		path := os.join_path(os.temp_dir(), 'cxcol_sch_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false,
			schema_src)
		assert !col_is_err(h), 'open err: ${h}'

		// conforming doc → accepted.
		ok := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[event [level "error"] [ts 1]]')]) or {
			panic('put none')
		}
		assert !col_is_err(ok), 'conforming put should succeed: ${ok}'

		// non-conforming doc (missing required ts) → hard CXER1115, not stored.
		bad := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[event [level "error"]]')]) or {
			panic('put none2')
		}
		assert col_is_err(bad), 'non-conforming put must be rejected: ${bad}'
		bel := bad.element()
		assert cx.scalar_value_str_public(bel.attrs[0].value) == 'cx-err:CXER1115', 'expected CXER1115: ${bad}'

		// only the conforming doc landed.
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		assert store_root_count(ms) == 1, 'only the conforming doc should be stored, got ${store_root_count(ms)}'
	}
}

// store_normalize_uri unit coverage (pure, no caps): model prefix + query parse.
fn test_columnar_normalize_uri() {
	base1, q1, m1 := store_normalize_uri('document+file:///tmp/x.parquet?encoding=parquet&compression=zstd&schema=/etc/s.cxs')
	assert base1 == 'file:///tmp/x.parquet', base1
	assert m1 == 'document', m1
	assert q1['encoding'] == 'parquet', q1.str()
	assert q1['compression'] == 'zstd', q1.str()
	assert q1['schema'] == '/etc/s.cxs', q1.str()

	// additive: a plain URL is unchanged.
	base2, q2, m2 := store_normalize_uri('mem://')
	assert base2 == 'mem://' && m2 == '' && q2.len == 0

	base3, _, m3 := store_normalize_uri('subtree+file:///data')
	assert base3 == 'file:///data' && m3 == 'subtree'
}

// Subtree + columnar are incompatible: a bare (no document+) ?encoding=parquet is a
// hard error directing the caller to the document model.
fn test_columnar_requires_document_model() {
	$if cxstore_columnar ? {
		// bare file://…?encoding=parquet (subtree default) → hard error before any
		// capability work (the document-model check precedes cap_guard).
		r := store_open_impl('file:///tmp/whatever.parquet?encoding=parquet', '', '', false,
			true, map[string]string{})
		assert col_is_err(r), 'bare ?encoding=parquet must error, got ${r}'
	}
}

// L89 (stream 17 W3b): SECRET NEVER COLUMNAR — a __cx_secret__-wrapped
// field is a marker ELEMENT (never a scalar leaf), so promotion
// excludes it BY CONSTRUCTION: it rides the __cx_doc node path, no
// column carries it, and the stored document round-trips with the
// wrapper intact. This fixture PINS the structural rule (the
// force-node negative the ruling names).
fn test_columnar_secret_never_promoted() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_secret_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		docs := [
			'[cred [user "alice"] [token [__cx_secret__ [v "s3cr3t-1"]]]]',
			'[cred [user "bob"] [token [__cx_secret__ [v "s3cr3t-2"]]]]',
		]
		for d in docs {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read: ${err}') }
		doc := cx.parse_data_bin(framed) or { panic('decode: ${err}') }
		td := store_columnar_table_of(doc) or { panic('no table') }
		mut names := []string{}
		for c in td.cols {
			names << c.name
		}
		assert 'user' in names, 'plain scalar sibling must promote: ${names}'
		assert 'token' !in names && 'token.v' !in names,
			'a secret-wrapped field must NEVER become a column (forced node path): ${names}'
	}
}

// Stream 17 W3c: NULL positions round-trip through the FULL columnar
// stack (CX docs → parquet write via Arrow validity → read back via
// the 0x80 import) — the real-Arrow-validity acceptance.
fn test_columnar_null_roundtrip_through_arrow() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_nullrt_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		// doc 2 lacks `n` — the promoted column carries a null there.
		docs := [
			'[event [tag "a"] [n 1]]',
			'[event [tag "b"]]',
			'[event [tag "c"] [n 3]]',
		]
		mut keys := []string{}
		for d in docs {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
			keys << col_str(r)
		}
		// Read the parquet back through the Arrow import: the n column
		// must be nullable with the null at row 2 (not a zero).
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		framed := store_columnar_read_file(col_only_part(h), 'parquet') or { panic('read: ${err}') }
		doc := cx.parse_data_bin(framed) or { panic('decode: ${err}') }
		td := store_columnar_table_of(doc) or { panic('no table') }
		mut n_idx := -1
		for i, c in td.cols {
			if c.name == 'n' {
				n_idx = i
			}
		}
		assert n_idx >= 0, 'n column missing'
		assert td.rows.len == 3
		assert td.rows[0][n_idx] is i64 && (td.rows[0][n_idx] as i64) == 1, '${td.rows[0][n_idx]}'
		assert td.rows[1][n_idx] is cx.NullValue, 'row 2 must be NULL, got ${td.rows[1][n_idx]}'
		assert td.rows[2][n_idx] is i64 && (td.rows[2][n_idx] as i64) == 3, '${td.rows[2][n_idx]}'
	}
}

// GATE (stream 17 W4, #710 item 2) — predicate pushdown: a final-step
// predicate over a promoted+exact column evaluates ONCE against the
// promotion-invariant candidate shape (scalar leaf — no attrs, no element
// children) via the row scan's OWN predicate function, so the verdict —
// and therefore the answer — is provably equal to the row scan's. The
// attribute axis is provably empty on promoted leaves. Anything the plan
// refuses (CXER5012) or promotion does not cover stays `none` (row-scan
// fallback) — the honest-reporting contract unchanged.
fn test_columnar_predicate_pushdown() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_pred_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		docs := [
			'[event [level "error"] [ts 1] [meta [src "alpha"]]]',
			'[event [level "info"] [ts 2] [meta [src "beta"]]]',
		]
		for d in docs {
			store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		}
		// cx-platform-store#14/#26: the puts sit in the delta log; commit them as a part.
		col_land(h)
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }

		// FALSE verdict, answered by pushdown (some, empty): promoted leaves
		// carry no attributes, so any attr predicate matches nothing — and the
		// row scan agrees.
		pf := store_columnar_query_matches(ms, "//level[= \$_@x '1']") or {
			panic('expected pushdown (some) for the attr-compare predicate')
		}
		assert pf.len == 0, 'attr predicate over promoted leaves must match 0, got ${pf.len}'
		rf, _, rf_ok := store_query_scan(ms, "//level[= \$_@x '1']")
		assert rf_ok, 'row scan must answer the attr predicate'
		assert rf.len == 0, 'row scan attr predicate must match 0, got ${rf.len}'
		pe := store_columnar_query_matches(ms, '//level[@x]') or {
			panic('expected pushdown (some) for the attr-existence predicate')
		}
		assert pe.len == 0, 'attr-existence over promoted leaves must match 0, got ${pe.len}'

		// TRUE verdict, answered by pushdown: `[1]` holds for every
		// singleton candidate in the row scan — byte-identical relations.
		pt := store_columnar_query_matches(ms, '//ts[1]') or {
			panic('expected pushdown (some) for the position predicate')
		}
		rt, _, rt_ok := store_query_scan(ms, '//ts[1]')
		assert rt_ok, 'row scan must answer //ts[1]'
		src := store_source_ref(ms, '//ts[1]')
		mut col_tuples := []cx.Node{}
		for p in pt {
			col_tuples << store_query_tuple(p.hash, src, p.node)
		}
		mut row_tuples := []cx.Node{}
		for p in rt {
			row_tuples << store_query_tuple(p.hash, src, p.node)
		}
		assert cx.cx_emit_node_str(store_seq(col_tuples), false) == cx.cx_emit_node_str(store_seq(row_tuples), false), '//ts[1] columnar vs row must be byte-identical'
		assert pt.len == 2, '//ts[1] should match both docs, got ${pt.len}'

		// Predicate on a FLATTENED column's leaf: same lowering.
		pn := store_columnar_query_matches(ms, '//meta/src[@x]') or {
			panic('expected pushdown (some) for the flattened-leaf predicate')
		}
		assert pn.len == 0, 'flattened-leaf attr predicate must match 0, got ${pn.len}'

		// The attribute AXIS on a promoted column: provably empty (promotion
		// admits attr-less leaves only) — answered without touching the file.
		pa := store_columnar_query_matches(ms, '//level/@x') or {
			panic('expected pushdown (some) for the attribute axis')
		}
		assert pa.len == 0, 'attribute axis over promoted leaves must match 0, got ${pa.len}'
		ra, _, ra_ok := store_query_scan(ms, '//level/@x')
		assert ra_ok && ra.len == 0, 'row scan attribute axis must match 0'

		// REFUSED by the plan (an intermediate predicate) → none here; the
		// row lane raises the honest CXER5012 — never answered from columns.
		if _ := store_columnar_query_matches(ms, '//meta[1]/src') {
			assert false, 'an intermediate predicate must NOT push down (plan refusal)'
		}
		// A predicate over a NON-promoted name → none (row-scan fallback).
		if _ := store_columnar_query_matches(ms, '//src[1]') {
			assert false, '//src[1] (no such column) must NOT push down'
		}
		// `//a//b` (descendant second step) may match deeper than the column
		// carries → none.
		if _ := store_columnar_query_matches(ms, '//meta//src') {
			assert false, '//meta//src (descendant second step) must NOT push down'
		}

		// LIVE verb parity through [$store:query] for the predicate forms.
		lv := store_stdlib_builtin_inner('store-query', [h, store_str('//ts[1]')]) or { panic('q') }
		assert col_seq_len(lv) == 2, 'live //ts[1] should return 2, got ${col_seq_len(lv)}'
		le := store_stdlib_builtin_inner('store-query', [h, store_str("//level[= \$_@x '1']")]) or {
			panic('q')
		}
		assert col_seq_len(le) == 0, 'live //level[= \$_@x 1] should return 0, got ${col_seq_len(le)}'
	}
}

// ── #891: shared-open protection for the columnar substrate ─────────────────
//
// The columnar substrate rewrites the WHOLE object on every mutation, so two
// independent writable opens of one path do not merely race: the second flush
// discards the first's entire document collection. Before #891 it registered
// with neither store_open_shared_or_conflict nor any lock, so that clobbering
// was SILENT. These pin the #628 shape for this substrate — a second writable
// open is the same live store, divergent at-rest options refuse loudly, and
// read-only opens keep their private snapshot view.

fn col_handle_id(n cx.Node) string {
	return (n.element()).attr('handle')
}

fn col_err_code(n cx.Node) string {
	return (n.element()).attr('code')
}

// A second WRITABLE open of one path is a live view of the SAME store: a doc
// put through the first handle is visible through the second. Pre-#891 the
// second open built a private MemStore and the two clobbered each other.
fn test_columnar_second_writable_open_shares_the_live_store() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_share_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
			os.rm(path + '.cxstore-aliases') or {}
		}
		h1 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(h1), 'first open err: ${h1}'
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(h2), 'second open err: ${h2}'

		// Same live store, so the doc written through h1 is readable through h2.
		put := store_stdlib_builtin_inner('store-put-doc-text', [h1,
			store_str('[event [level "error"] [ts 1]]')]) or {
			panic('put none')
		}
		assert !col_is_err(put), 'put err: ${put}'
		key := col_str(put)
		got := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(key)]) or {
			panic('get none')
		}
		assert !col_is_err(got), 'second handle cannot see the first handle write — the opens did not share (#891): ${got}'
		assert col_str(got).contains('error'), 'shared view returned the wrong doc: ${got}'
	}
}

// Divergent at-rest options on a LIVE writable root refuse loudly
// (CXER1143 E_STORE_OPEN_CONFLICT) rather than silently applying one opener's
// options to the other's writes.
fn test_columnar_conflicting_at_rest_options_refuse() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_conflict_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
			os.rm(path + '.cxstore-aliases') or {}
		}
		h1 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(h1), 'first open err: ${h1}'
		// Same path, different compression codec.
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'none',
			false, '')
		assert col_is_err(h2), 'a live root reopened with different compression must REFUSE (#891), got: ${h2}'
		assert col_err_code(h2) == 'cx-err:CXER1143', 'wrong refusal code: ${h2}'
	}
}

// The declared columnar schema is part of the at-rest identity: it shapes the
// file layout exactly as encoding and compression do, so two writers declaring
// different schemas over one path are not sharing-compatible.
fn test_columnar_conflicting_declared_schema_refuses() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_schema_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
			os.rm(path + '.cxstore-aliases') or {}
		}
		h1 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(h1), 'first open err: ${h1}'
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '[schema [field name=ts kind=int]]')
		assert col_is_err(h2), 'a live root reopened with a different declared schema must REFUSE (#891), got: ${h2}'
		assert col_err_code(h2) == 'cx-err:CXER1143', 'wrong refusal code: ${h2}'
	}
}

// READ-ONLY opens are untouched: they never write, so a private snapshot view
// is both safe and cheaper — and two read-only opens are distinct handles.
fn test_columnar_read_only_opens_stay_private() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_ro_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
			os.rm(path + '.cxstore-aliases') or {}
		}
		// Seed the file so a read-only open has something to load.
		hw := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(hw), 'seed open err: ${hw}'
		store_stdlib_builtin_inner('store-put-doc-text', [hw,
			store_str('[event [level "info"] [ts 1]]')]) or { panic('seed put none') }
		store_stdlib_builtin_inner('store-close', [hw]) or { panic('close none') }

		r1 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			true, '')
		assert !col_is_err(r1), 'first read-only open err: ${r1}'
		r2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			true, '')
		assert !col_is_err(r2), 'second read-only open err: ${r2}'
		assert col_handle_id(r1) != col_handle_id(r2), 'read-only opens must stay private (distinct handles), got the same id'
	}
}

// ── #891: the s3 arm of the same-root sharing identity ──────────────────────
//
// #891 left one question open — whether s3 can participate in same-root
// sharing at all, having "no local inode to key on". It can, and the shipped
// answer is endpoint + bucket + object key (store_share_root / the
// store_share_root_s3 identity that store_columnar_open_s3 hands to
// store_open_shared_or_conflict).
//
// That answer is the part of #891 the file-backed pins above cannot reach:
// an s3-backed columnar MemStore has NO `root` at all, so keying on `ms.root`
// — the pre-#891 registry predicate — collapses EVERY s3 columnar store onto
// the one empty identity. These pin the discrimination in both directions:
// the same endpoint+bucket+key shares, and a different bucket OR a different
// endpoint does not. The registry half is driven directly (as the s3
// round-trip gate above drives the substrate over a stub transport) because
// store_columnar_open_s3 loads the object over the network before it returns.

// col_s3_mem builds a live, registered, writable s3-backed columnar store over
// the in-memory stub transport — the shape store_columnar_open_s3 registers.
fn col_s3_mem(endpoint string, bucket string, key string, codec string) &MemStore {
	mut stub := &ColStubS3{}
	mut ms := &MemStore{
		url:         'document+s3://${bucket}/${key}'
		backend:     'columnar'
		model:       'document'
		encoding:    'parquet'
		compression: codec
		is_open:     true
		columnar_s3: S3Transport(stub)

		columnar_s3_key:      key
		columnar_s3_endpoint: endpoint
		columnar_s3_bucket:   bucket
	}
	_ := store_register(ms)
	return ms
}

// The sharing identity of an s3-backed columnar store is its addressing
// triple, NOT `ms.root` (which is empty — there is no local path).
fn test_columnar_s3_share_root_is_the_addressing_triple() {
	$if cxstore_columnar ? {
		ms := col_s3_mem('s3.example.test', 'bkt-id-${os.getpid()}', 'events.parquet',
			'zstd')
		assert ms.root == '', 's3-backed columnar has no local path; root should be empty, got ${ms.root}'
		assert store_share_root(ms) == store_share_root_s3('s3.example.test', 'bkt-id-${os.getpid()}',
			'events.parquet'), 'the s3 sharing identity must be endpoint+bucket+key (#891), got ${store_share_root(ms)}'
		assert store_share_root(ms) != ms.root, 'the s3 identity must not fall back to the empty root (#891)'
	}
}

// A second WRITABLE open of the same endpoint+bucket+key is the SAME live
// store — the whole-object rewrite makes a clobbering PUT unrecoverable over
// s3, so sharing is if anything more necessary here than on a local path.
fn test_columnar_s3_second_writable_open_shares_the_live_store() {
	$if cxstore_columnar ? {
		bucket := 'bkt-share-${os.getpid()}'
		ms := col_s3_mem('s3.example.test', bucket, 'events.parquet', 'zstd')
		before := ms.open_count
		root := store_share_root_s3('s3.example.test', bucket, 'events.parquet')
		if r := store_open_shared_or_conflict('columnar', root, false, '|document|parquet|zstd|') {
			assert !col_is_err(r), 'a matching s3 reopen must SHARE, not refuse: ${r}'
			id := store_handle_of(r) or { panic('no handle') }
			got := store_lookup(id) or { panic('no store') }
			assert got.columnar_s3_bucket == bucket && got.columnar_s3_key == 'events.parquet', 'the shared handle resolved to a different store (#891)'
			assert ms.open_count == before + 1, 'a shared open must take a reference on the live store, open_count ${before} -> ${ms.open_count}'
		} else {
			assert false, 'a second writable s3 open of one endpoint+bucket+key must share the live store (#891)'
		}
	}
}

// The bucket and the endpoint are BOTH load-bearing: one bucket name on two
// endpoints is two different stores, and two buckets on one endpoint likewise.
// Pre-#891 registry keying (ms.root, empty for every s3 store) would have
// wrongly collapsed all of these onto one identity.
fn test_columnar_s3_distinct_addresses_do_not_share() {
	$if cxstore_columnar ? {
		pid := os.getpid()
		_ := col_s3_mem('s3.example.test', 'bkt-a-${pid}', 'events.parquet', 'zstd')

		// Same endpoint + key, DIFFERENT bucket.
		other_bucket := store_share_root_s3('s3.example.test', 'bkt-b-${pid}', 'events.parquet')
		if r := store_open_shared_or_conflict('columnar', other_bucket, false, '|document|parquet|zstd|') {
			assert false, 'a different BUCKET is a different store and must not share (#891): ${r}'
		}

		// Same bucket + key, DIFFERENT endpoint.
		other_endpoint := store_share_root_s3('s3.other.test', 'bkt-a-${pid}', 'events.parquet')
		if r := store_open_shared_or_conflict('columnar', other_endpoint, false, '|document|parquet|zstd|') {
			assert false, 'a different ENDPOINT is a different store and must not share (#891): ${r}'
		}

		// Same endpoint + bucket, DIFFERENT object key.
		other_key := store_share_root_s3('s3.example.test', 'bkt-a-${pid}', 'other.parquet')
		if r := store_open_shared_or_conflict('columnar', other_key, false, '|document|parquet|zstd|') {
			assert false, 'a different object KEY is a different store and must not share (#891): ${r}'
		}
	}
}

// Divergent at-rest options over one s3 identity refuse loudly (CXER1143),
// exactly as they do for a local path.
fn test_columnar_s3_conflicting_at_rest_options_refuse() {
	$if cxstore_columnar ? {
		bucket := 'bkt-conflict-${os.getpid()}'
		_ := col_s3_mem('s3.example.test', bucket, 'events.parquet', 'zstd')
		root := store_share_root_s3('s3.example.test', bucket, 'events.parquet')
		// Same object, different compression codec.
		if r := store_open_shared_or_conflict('columnar', root, false, '|document|parquet|none|') {
			assert col_is_err(r), 'a live s3 object reopened with different compression must REFUSE (#891), got: ${r}'
			assert col_err_code(r) == 'cx-err:CXER1143', 'wrong refusal code: ${r}'
		} else {
			assert false, 'a divergent-options s3 reopen must refuse, not open privately (#891)'
		}
	}
}

// READ-ONLY s3 opens stay private, as everywhere else: they never write, so a
// private snapshot view is both safe and cheaper.
fn test_columnar_s3_read_only_opens_stay_private() {
	$if cxstore_columnar ? {
		bucket := 'bkt-ro-${os.getpid()}'
		_ := col_s3_mem('s3.example.test', bucket, 'events.parquet', 'zstd')
		root := store_share_root_s3('s3.example.test', bucket, 'events.parquet')
		if r := store_open_shared_or_conflict('columnar', root, true, '|document|parquet|zstd|') {
			assert false, 'a read-only s3 open must keep its private snapshot view (#891): ${r}'
		}
	}
}

// ── #1005: the same protection ACROSS processes ─────────────────────────────
//
// #891's remedy shares one live MemStore through a process-global registry, so
// it stops at the process boundary. For columnar that boundary was the worst
// place to stop: the substrate rewrites the WHOLE object on every mutation, so
// a second WRITING process does not interleave with the first — its next flush
// DISCARDS the first's entire document collection. `store_root_lock_take` now
// guards the writable open with an flock on a sentinel beside the columnar file.
//
// The holder is an INDEPENDENT open file description, which is the mechanism
// itself: flock conflicts between descriptions, so this open meets exactly the
// condition a second process creates. (A `cx` holder is unavailable here — the
// dev binary carries no `-d cxstore_columnar`, which is why this file is gated.)
fn col_hold_foreign_lock(path string, fake_pid int) os.File {
	mut f := os.open_file(path, 'a+', 0o644) or { panic('sentinel: ${err.msg()}') }
	assert C.flock(f.fd, C.LOCK_EX | C.LOCK_NB) == 0, 'could not take the sentinel lock at ${path}'
	C.ftruncate(f.fd, 0)
	f.write_string('cxstore-lock v1 pid=${fake_pid} host=elsewhere.test url=document+file://${path} since=2026-08-26T00:00:00.000Z\n') or {
	}
	f.flush()
	return f
}

// col_err_msg reads the refusal TEXT (the file imports neither caps_set_all nor
// render_canonical — store_columnar_open is the engine below the cap_guard).
fn col_err_msg(n cx.Node) string {
	if n.is_element() {
		return (n.element()).attr('message')
	}
	return ''
}

fn test_columnar_cross_process_writable_open_refuses_1005() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxstore_col_xproc_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		lockp := store_root_lock_path('columnar', path)
		assert lockp == path + '.cxstore-lock', 'a FILE root takes a SIBLING sentinel, never a directory: ${lockp}'
		defer {
			os.rm(lockp) or {}
		}
		mut held := col_hold_foreign_lock(lockp, 515151)

		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert col_is_err(h), '#1005: a columnar file held WRITABLE elsewhere was opened writable anyway — the next flush would discard the holder\'s whole collection: ${h}'
		assert col_err_code(h) == 'cx-err:CXER1143', 'wrong refusal code: ${h}'
		assert col_err_msg(h).contains('pid=515151'), 'the refusal does not NAME the holder: ${col_err_msg(h)}'
		assert col_err_msg(h).contains('RECOVERY:'), 'the refusal names no recovery path: ${col_err_msg(h)}'

		// The read-only exemption reaches this substrate too.
		r := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			true, '')
		assert !col_is_err(r), '#1005: the read-only exemption was lost for columnar: ${r}'

		C.flock(held.fd, C.LOCK_UN)
		held.close()
		w := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd',
			false, '')
		assert !col_is_err(w), '#1005: the columnar root stayed refused after its holder released: ${w}'
	}
}

// cx-platform-store#14: a local columnar store's put/set-alias appends a record
// to the durable delta log instead of rewriting the whole Parquet file, and the
// file is compacted geometrically — so N puts cost O(N) writes in total, not
// the O(N^2) of one whole-file rewrite per op (400 puts ran 10.8 s, 100 ran
// 0.9 s). Pinned structurally: 600 put + set-alias pairs (1200 records)
// compact the file a handful of times (log2-many), never once per op; every
// record is durable before any compaction (a read-only reopen of the
// un-closed store sees it all); a writable reopen of a store left with a log
// compacts it; gc lands the log; and the alias sidecar + log replay keep
// aliases, re-pointed aliases and deletes exact.
fn test_columnar_put_appends_to_a_delta_log_not_a_whole_file_rewrite_14() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_delta14_${os.getpid()}.parquet')
		delta := path + '.cxstore-delta'
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !col_is_err(h), 'open err: ${h}'
		id := store_handle_of(h) or { panic('no handle') }
		mut ms := store_lookup(id) or { panic('no store') }
		mut keys := []string{}
		for i in 1 .. 601 {
			before := ms.columnar_delta_recs
			r := store_stdlib_builtin_inner('store-put-doc-text', [h,
				store_str('[row [id "i-${i}"] [amount 10]]')]) or { panic('put none') }
			assert !col_is_err(r), 'put ${i}: ${r}'
			k := col_str(r)
			keys << k
			// one appended record per op — never a rewrite (cx-platform-store#14)
			assert ms.columnar_delta_recs == before + 1, 'put ${i} appends one record'
			a := store_stdlib_builtin_inner('store-set-alias', [h, store_str('inv/i-${i}'),
				store_str(k)]) or { panic('alias none') }
			assert !col_is_err(a), 'alias ${i}: ${a}'
			assert ms.columnar_delta_recs == before + 2, 'set-alias ${i} appends one record'
		}
		// store.md §8: below store_columnar_commit_recs the records ride in the
		// log — nothing is committed yet
		assert ms.col.parts.len == 0 && !os.exists(path + '.manifest'), 'no commit below the threshold'
		assert os.exists(delta), 'delta log present while the store is open'
		// Re-point one alias, delete one doc: both are log records too.
		store_stdlib_builtin_inner('store-set-alias', [h, store_str('inv/i-1'), store_str(keys[1])]) or {
			panic('repoint none')
		}
		gone := col_str(store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row [id "gone"]]')]) or {
			panic('gone put')
		})
		del := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(gone)]) or {
			panic('delete none')
		}
		assert !col_is_err(del), 'delete: ${del}'
		// Durable before any compaction: a private read-only reopen replays the log.
		ro := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !col_is_err(ro), 'ro reopen: ${ro}'
		rid := store_handle_of(ro) or { panic('no ro handle') }
		rms := store_lookup(rid) or { panic('no ro store') }
		assert store_root_count(rms) == 600, 'ro reopen sees 600 docs, got ${store_root_count(rms)}'
		assert (store_alias(rms, 'inv/i-1') or { '' }) == keys[1], 'ro reopen sees the re-pointed alias'
		assert (store_alias(rms, 'inv/i-600') or { '' }) == keys[599], 'ro reopen sees the last alias'
		assert !store_docmap_has(rms, gone), 'ro reopen sees the delete'
		// The read-only handle's pushdown declines while records sit past the
		// file's snapshot (the file alone is not the collection) …
		if _ := store_columnar_query_matches(rms, '//id') {
			assert false, 'a read-only handle over a pending log must not push down'
		}
		// … and its live query still answers every doc (the row scan).
		rq := store_stdlib_builtin_inner('store-query', [ro, store_str('//id')]) or { panic('ro q') }
		assert col_seq_len(rq) == 600, 'ro query over the log answers 600, got ${col_seq_len(rq)}'
		store_stdlib_builtin_inner('store-close', [ro]) or { panic('ro close') }
		// The writer's query lands the log first, then pushes down.
		wq := store_stdlib_builtin_inner('store-query', [h, store_str('//id')]) or { panic('w q') }
		assert col_seq_len(wq) == 600, 'writer query answers 600, got ${col_seq_len(wq)}'
		assert ms.columnar_delta_recs == 0 && !os.exists(delta), 'the writer query committed the log'
		assert ms.col.parts.len == 1 && ms.col.parts[0].rows == 600, 'one part of the 600 live docs (the deleted one never reaches it)'
		pd := store_columnar_query_matches(ms, '//id') or { panic('pushdown after landing') }
		assert pd.len == 600, 'pushdown after landing answers 600, got ${pd.len}'
		// One more put leaves a log; abandon the handle (no close) and reopen
		// writable in a fresh registry entry: the open compacts the found log.
		store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row [id "late"]]')]) or {
			panic('late put')
		}
		assert os.exists(delta), 'the late put rides in the log'
		store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		assert !os.exists(delta), 'close committed the log'
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !col_is_err(h2), 'reopen: ${h2}'
		id2 := store_handle_of(h2) or { panic('no handle 2') }
		mut ms2 := store_lookup(id2) or { panic('no store 2') }
		assert store_root_count(ms2) == 601, 'reopen sees 601 docs, got ${store_root_count(ms2)}'
		assert (store_alias(ms2, 'inv/i-1') or { '' }) == keys[1], 'the re-pointed alias survived the commit'
		store_stdlib_builtin_inner('store-put-doc-text', [h2, store_str('[row [id "later"]]')]) or {
			panic('later put')
		}
		assert os.exists(delta), 'the later put rides in the log'
		// Simulate a run that ended without a close: release the handle's
		// cross-process guard and registry entry by hand, then reopen writable.
		ms2.open_count = 0
		ms2.is_open = false
		store_root_unlock(ms2.lock_key)
		ms2.lock_key = ''
		{
			mut l := unsafe { g_store_reg_lock }
			l.@lock()
			mut reg := store_reg()
			reg.stores.delete(id2)
			reg.closed[id2] = true
			l.unlock()
		}
		h3 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !col_is_err(h3), 'reopen 3: ${h3}'
		assert !os.exists(delta), 'a writable open commits the log it finds'
		id3 := store_handle_of(h3) or { panic('no handle 3') }
		ms3 := store_lookup(id3) or { panic('no store 3') }
		assert store_root_count(ms3) == 602, 'reopen 3 sees 602 docs, got ${store_root_count(ms3)}'
		// the parts alone carry all 602 rows: 600 at the query's commit, one at
		// the close's, one at the open's
		mut rows := 0
		for p in ms3.col.parts {
			framed := store_columnar_read_file(store_columnar_part_path(ms3, p.n), 'parquet') or {
				panic('read: ${err}')
			}
			fdoc := cx.parse_data_bin(framed) or { panic('decode: ${err}') }
			td := store_columnar_table_of(fdoc) or { panic('no table') }
			assert td.rows.len == p.rows, 'part ${p.n} holds the rows the manifest says'
			rows += td.rows.len
		}
		assert ms3.col.parts.len == 3 && rows == 602, 'the parts carry all 602 rows, got ${rows} in ${ms3.col.parts.len}'
		store_stdlib_builtin_inner('store-close', [h3]) or { panic('close 3') }
	}
}

// ── cx-platform-store#26 slice 3: parts under a manifest (store.md §8) ─────

fn c26_doc(text string) cx.Node {
	d := cx.parse(text) or { panic('parse ${text}') }
	return d.elements[0]
}

fn c26_text(i int) string {
	return '[order [id ${i}] [amount ${i * 10}] [sku "s-${i}"]]'
}

// cx-platform-store#26 (Scope, columnar backend) over s3: col26s_open is the
// real columnar-over-s3 open from the transport seam on (store_columnar_open_s3
// builds the MemStore, reads the table, registers).
fn col26s_open(stub &ColStubS3, key string) cx.Node {
	$if cxstore_columnar ? {
		mut ms := &MemStore{
			url:             'document+s3://bucket/${key}'
			backend:         'columnar'
			model:           'document'
			encoding:        'parquet'
			compression:     'zstd'
			is_open:         true
			columnar_s3:     S3Transport(stub)
			columnar_s3_key: key
		}
		store_columnar_load_s3(mut ms) or { panic('columnar s3 load: ${err.msg()}') }
		id := store_register(ms)
		return store_handle_element(id, ms)
	}
	return store_null()
}

// col26s_objects — the table's own objects in the bucket (its lineage keys
// aside), sorted.
fn col26s_objects(stub &ColStubS3, key string) []string {
	mut out := []string{}
	for k in stub.blobs.keys() {
		if (k == key || k.starts_with(key + '.')) && !k.starts_with(key + s3_lineage_prefix) {
			out << k
		}
	}
	out.sort()
	return out
}

// col26s_named — the objects the table's manifest object names (parts and
// levels) and the manifest itself, sorted.
fn col26s_named(stub &ColStubS3, key string) []string {
	man := stub.blobs[key + '.manifest'] or { return []string{} }
	mut out := [key + '.manifest']
	for line in man.bytestr().split('\n') {
		f := line.split('\t')
		if f.len == 4 && f[0] == 'P' {
			out << '${key}.part-${f[1]}.parquet'
		} else if f.len == 3 && f[0] == 'L' {
			out << key + f[2]['t'.len..]
		}
	}
	out.sort()
	return out
}

// Scope: "a batch appends one row group … There is no whole-file rewrite per
// growth step, and memory is bounded by the batch, not the collection" — over
// s3 too. A put-docs batch PUTs its own part and level objects and then the
// manifest object (the commit point); it never re-PUTs an earlier batch's
// rows, nor one object holding the whole collection.
fn test_columnar_s3_a_batch_puts_only_its_own_rows_26() {
	$if cxstore_columnar ? {
		mut stub := &ColStubS3{}
		h := col26s_open(stub, 'orders.parquet')
		a := c26_batch(h, 0, 300, 's')
		after_a := stub.puts.clone()
		assert 'orders.parquet' !in stub.blobs, 'no whole-collection object: ${after_a}'
		assert after_a.last() == 'orders.parquet.manifest', 'the manifest object is the batch\'s last PUT (its commit point): ${after_a}'
		parts_a := after_a.filter(it.contains('.part-'))
		assert parts_a.len == 1, 'one batch = one part object: ${after_a}'
		stub.puts = []string{}
		b := c26_batch(h, 300, 300, 's')
		assert stub.puts.filter(it.contains('.part-')).len == 1, 'the second batch PUTs one part: ${stub.puts}'
		for k in stub.puts {
			assert k !in parts_a, 'the second batch re-PUT the first batch\'s part ${k}: ${stub.puts}'
			assert k != 'orders.parquet', 'the second batch rewrote the whole collection: ${stub.puts}'
		}
		assert stub.puts.last() == 'orders.parquet.manifest', 'commit point last: ${stub.puts}'
		ms := c26_ms(h)
		assert ms.doc_order.len == 0 && ms.docs.len == 0, 'a committed batch leaves nothing resident (hot tier ${ms.docs.len})'
		assert col26s_objects(stub, 'orders.parquet') == col26s_named(stub, 'orders.parquet'), 'the bucket holds exactly what the manifest names'
		cls26 := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		assert !col_is_err(cls26)

		// a fresh open over the same bucket reads both batches and their
		// aliases, holding none of their rows
		h2 := col26s_open(stub, 'orders.parquet')
		ms2 := c26_ms(h2)
		assert ms2.docs.len == 0, 'reopen holds no committed row (${ms2.docs.len})'
		for i, addr in a {
			assert c26_get(h2, addr) == c26_canon(i), 'batch 1 row ${i} after reopen'
		}
		for i, addr in b {
			r := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('orders/s${300 + i}')]) or {
				panic('resolve')
			}
			assert col_str(r) == addr, 'batch 2 alias ${i} after reopen'
		}
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

// Single-document writes over s3 commit as small parts (each PUT is O(the
// write), not O(the collection)); as the key index levels merge, the objects
// the merged-away levels were are removed, so the bucket keeps exactly what the
// manifest names.
fn test_columnar_s3_single_puts_keep_the_bucket_to_the_manifest_26() {
	$if cxstore_columnar ? {
		mut stub := &ColStubS3{}
		h := col26s_open(stub, 'ev.parquet')
		mut keys := []string{}
		for i in 0 .. 12 {
			r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[event n=${i}]')]) or {
				panic('put')
			}
			assert !col_is_err(r), 'put ${i}: ${col_err_msg(r)}'
			keys << col_str(r)
			assert 'ev.parquet' !in stub.blobs, 'put ${i} wrote a whole-collection object'
		}
		assert col26s_objects(stub, 'ev.parquet') == col26s_named(stub, 'ev.parquet'), 'stale level objects left: ${col26s_objects(stub,
			'ev.parquet')} vs ${col26s_named(stub, 'ev.parquet')}'
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		h2 := col26s_open(stub, 'ev.parquet')
		for i, k in keys {
			r := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
				panic('get')
			}
			assert col_str(r) == cx.cx_text_canonical('[event n=${i}]') or { '' }, 'put ${i} after reopen'
		}
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

// A table written as ONE object (the earlier s3 layout: the Parquet object and
// its alias sidecar) opens as before, and its first commit converts it: the
// parts and the manifest are written, then the old object and sidecar go.
fn test_columnar_s3_a_one_object_table_converts_at_its_first_commit_26() {
	$if cxstore_columnar ? {
		mut stub := &ColStubS3{}
		mut keys := []string{}
		mut bodies := []string{}
		for i in 0 .. 5 {
			t := cx.cx_text_canonical('[old n=${i}]') or { panic('canon') }
			keys << cx.cx_text_hash(t) or { panic('hash') }
			bodies << t
		}
		framed := store_columnar_frame(keys, bodies, []ColumnarFieldSpec{}, 'zstd') or {
			panic('frame')
		}
		tmp := os.join_path(os.temp_dir(), 'cxcol26s_old_${os.getpid()}.parquet')
		store_columnar_write_file(framed, tmp, 'parquet') or { panic('write: ${err.msg()}') }
		stub.blobs['old.parquet'] = os.read_bytes(tmp) or { panic('read') }
		os.rm(tmp) or {}
		stub.blobs['old.parquet.cxstore-aliases'] = 'CXSTORE-ALIASES\tv1\nA\t5\t${keys[2]}\nfirst\n'.bytes()

		h := col26s_open(stub, 'old.parquet')
		r := store_stdlib_builtin_inner('store-get-alias', [h, store_str('first')]) or {
			panic('resolve')
		}
		assert col_str(r) == keys[2], 'the one-object table\'s alias reads'
		p := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[new n=1]')]) or {
			panic('put')
		}
		assert !col_is_err(p)
		assert 'old.parquet' !in stub.blobs && 'old.parquet.cxstore-aliases' !in stub.blobs, 'the converted table\'s old object stays: ${stub.blobs.keys()}'
		assert 'old.parquet.manifest' in stub.blobs, 'converted: manifest written'
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		h2 := col26s_open(stub, 'old.parquet')
		for i, k in keys {
			g := store_stdlib_builtin_inner('store-get-doc-text', [h2, store_str(k)]) or {
				panic('get')
			}
			assert col_str(g) == bodies[i], 'old row ${i} after conversion'
		}
		g2 := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('first')]) or {
			panic('resolve')
		}
		assert col_str(g2) == keys[2], 'alias after conversion'
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

fn c26_canon(i int) string {
	return cx.cx_text_canonical(c26_text(i)) or { panic('canon') }
}

// c26_batch puts orders from..from+n-1 in ONE put-docs call, each under the
// alias orders/<tag><i>, and answers their addresses.
fn c26_batch(h cx.Node, from int, n int, tag string) []string {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. from + n {
		docs << c26_doc(c26_text(i))
		names << cx.mk_string('orders/${tag}${i}')
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('put-docs') }
	assert !col_is_err(r), 'put-docs: ${col_err_code(r)} ${col_err_msg(r)}'
	mut out := []string{}
	for it in r.element().items {
		out << it.string_value()
	}
	return out
}

fn c26_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('no handle') }
	return store_lookup(id) or { panic('no store') }
}

fn c26_open(path string, ro bool) cx.Node {
	$if cxstore_columnar ? {
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', ro, '')
		assert !col_is_err(h), 'open ${path}: ${h}'
		return h
	}
	return store_empty()
}

// c26_get answers the stored text of `key`, canonicalized (as c26_canon is).
fn c26_get(h cx.Node, key string) string {
	r := store_stdlib_builtin_inner('store-get-doc-text', [h, store_str(key)]) or {
		panic('get none')
	}
	return cx.cx_text_canonical(col_str(r)) or { panic('canon') }
}

fn c26_call(verb string, args []cx.Node) cx.Node {
	r := store_stdlib_builtin_inner(verb, args) or { panic('${verb} none') }
	assert !col_is_err(r), '${verb}: ${r}'
	return r
}

// c26_files answers the table's own files, sorted (its lineage sidecar and
// lock aside).
fn c26_files(path string) []string {
	base := os.base(path)
	mut out := []string{}
	for e in os.ls(os.dir(path)) or { []string{} } {
		if e.starts_with(base + '.') && !e.contains('.cxstore-lineage') && !e.contains('lock') {
			out << e
		}
	}
	out.sort()
	return out
}

// §8 Writes: a put-docs batch is ONE commit before the call answers — one part
// file of its rows, one level, the manifest renamed, nothing in the delta log,
// nothing of it resident; a reopen reads it without any close.
fn test_columnar_put_docs_batch_is_one_commit_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_b26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		k1 := c26_batch(h, 0, 50, 'a')
		assert ms.col.parts.len == 1 && ms.col.parts[0].rows == 50, 'one part of the batch'
		assert os.exists(path + '.manifest'), 'the manifest names it'
		assert os.exists(store_columnar_part_path(ms, ms.col.parts[0].n)), 'the part file is written'
		assert !os.exists(path + '.cxstore-delta'), 'a batch never rides in the delta log'
		assert ms.docs.len == 0 && ms.doc_order.len == 0 && ms.aliases.len == 0, 'the hot tier is empty after the commit'
		assert ms.cold != unsafe { nil } && ms.cold.levels.len == 1, 'one level'
		k2 := c26_batch(h, 50, 50, 'a')
		assert ms.col.parts.len == 2, 'a second batch is a second part'
		ro := c26_open(path, true)
		rms := c26_ms(ro)
		assert store_root_count(rms) == 100 && store_alias_count(rms) == 100, 'a reopen sees both batches'
		for i, k in k1 {
			assert c26_get(ro, k) == c26_canon(i), 'doc ${i} reads back'
			assert (store_alias(rms, 'orders/a${i}') or { '' }) == k, 'alias ${i}'
		}
		for i, k in k2 {
			assert c26_get(ro, k) == c26_canon(50 + i), 'doc ${50 + i} reads back'
		}
		c26_call('store-close', [ro])
		c26_call('store-close', [h])
		// the manifest records the encoding: a table opened as another refuses
		bad := store_columnar_open('document+file://${path}', path, 'arrow-ipc', 'zstd', true, '')
		assert col_is_err(bad) && col_err_code(bad) == 'cx-err:CXER1120', 'an encoding the manifest does not record refuses: ${bad}'
	}
}

// §8 Writes: a commit that fails before the manifest rename removes what it
// wrote and leaves the store as it was; a crash before the rename leaves files
// the next writable open removes; a crash after it leaves a log whose replay
// changes nothing.
fn test_columnar_commit_failure_and_crash_recovery_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_c26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		keys := c26_batch(h, 0, 10, 'b')
		before := c26_files(path)
		blocker := path + '.manifest.tmp.${os.getpid()}'
		os.mkdir_all(blocker) or { panic('mkdir') }
		os.write_file(os.join_path(blocker, 'x'), 'x') or { panic('blocker') }
		r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq([c26_doc(c26_text(99))])]) or {
			panic('put-docs')
		}
		assert col_is_err(r), 'a failed commit raises: ${r}'
		os.rmdir_all(blocker) or { panic('rmdir') }
		assert c26_files(path) == before, 'the failed commit removed what it wrote: ${c26_files(path)} vs ${before}'
		k99 := cx.cx_text_hash(c26_canon(99)) or { panic('hash') }
		assert !store_doc_present(ms, k99) && store_root_count(ms) == 10, 'all or nothing'
		// a single put rides in the log; keep a copy, commit, put the copy back:
		// a crash between the manifest rename and the log's removal
		k10 := col_str(c26_call('store-put-doc-text', [h, store_str(c26_text(10))]))
		c26_call('store-set-alias', [h, store_str('orders/b0'), store_str(k10)])
		log := os.read_file(path + '.cxstore-delta') or { panic('no log') }
		col_land(h)
		assert !os.exists(path + '.cxstore-delta'), 'the commit removed the log'
		c26_call('store-close', [h])
		os.write_file(path + '.cxstore-delta', log) or { panic('restore log') }
		// a crash before a rename: a dead writer's part, level and manifest temp
		for f in ['.part-77.parquet', '.level-78', '.level-79.tmp.1', '.manifest.tmp.1'] {
			os.write_file(path + f, 'x') or { panic('orphan') }
		}
		h2 := c26_open(path, false)
		ms2 := c26_ms(h2)
		for f in ['.part-77.parquet', '.level-78', '.level-79.tmp.1', '.manifest.tmp.1'] {
			assert !os.exists(path + f), 'the writable open removed the orphan ${f}'
		}
		assert !os.exists(path + '.cxstore-delta'), 'the open committed the log it found'
		assert store_root_count(ms2) == 11 && store_alias_count(ms2) == 10, 'the replay changed nothing'
		assert (store_alias(ms2, 'orders/b0') or { '' }) == k10, 'the re-pointed alias holds'
		for i, k in keys {
			assert c26_get(h2, k) == c26_canon(i), 'doc ${i} reads back'
		}
		assert c26_get(h2, k10) == c26_canon(10), 'the logged doc reads back'
		c26_call('store-close', [h2])
	}
}

// §8 Reads: get-doc, exists and the aliases look the key up in the levels,
// newest first — across parts, a removal, a re-put (it moves to the end of the
// order), an alias re-pointed and one removed; a reopen answers the same.
fn test_columnar_reads_across_parts_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_r26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		k1 := c26_batch(h, 0, 20, 'c')
		k2 := c26_batch(h, 20, 20, 'c')
		c26_call('store-delete-doc', [h, store_str(k1[3])])
		c26_call('store-delete-doc', [h, store_str(k1[5])])
		assert col_str(c26_call('store-put-doc-text', [h, store_str(c26_text(5))])) == k1[5], 'the re-put has its address'
		c26_call('store-set-alias', [h, store_str('orders/c0'), store_str(k2[0])])
		c26_call('store-delete-alias', [h, store_str('orders/c1')])
		col_land(h)
		ms := c26_ms(h)
		assert ms.col.parts.len == 3, 'the re-put is the third part'
		mut want := []string{}
		for i, k in k1 {
			if i != 3 && i != 5 {
				want << k
			}
		}
		want << k2
		want << k1[5]
		ro := c26_open(path, true)
		for hh in [h, ro] {
			m := c26_ms(hh)
			assert store_root_keys(m) == want, 'store order: the re-put at the end'
			assert store_root_count(m) == 39, 'thirty-nine live docs'
			assert !store_doc_present(m, k1[3]), 'the removed doc is gone'
			assert c26_get(hh, k1[5]) == c26_canon(5), 'the re-put reads back'
			for i, k in k2 {
				assert c26_get(hh, k) == c26_canon(20 + i), 'doc ${20 + i}'
			}
			assert (store_alias(m, 'orders/c0') or { '' }) == k2[0], 'the re-pointed alias'
			assert !store_has_alias(m, 'orders/c1'), 'the removed alias'
			assert (store_alias(m, 'orders/c2') or { '' }) == k1[2], 'an untouched alias'
			assert store_alias_count(m) == 39, 'thirty-nine aliases'
		}
		c26_call('store-close', [ro])
		c26_call('store-close', [h])
	}
}

// §8 Pushdown: a column-only scan of each part, skipping the rows a later
// level removes or re-adds, answers what the row scan answers; a part without
// the field holds no match; a part holding the field unpromoted declines.
fn test_columnar_pushdown_across_parts_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_p26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		k1 := c26_batch(h, 0, 10, 'p')
		k2 := c26_batch(h, 10, 10, 'p')
		c26_call('store-delete-doc', [h, store_str(k1[2])])
		c26_call('store-delete-doc', [h, store_str(k1[4])])
		c26_call('store-put-doc-text', [h, store_str(c26_text(4))])
		col_land(h)
		c26_call('store-put-doc-text', [h, store_str('[note [text "no amount here"]]')])
		col_land(h)
		ms := c26_ms(h)
		pd := store_columnar_query_matches(ms, '//amount') or { panic('the parts must push down') }
		mut order := []string{}
		for i, k in k1 {
			if i != 2 && i != 4 {
				order << k
			}
		}
		order << k2
		order << k1[4]
		assert pd.len == order.len, 'pushdown answers ${pd.len}, want ${order.len}'
		for i, m in pd {
			assert m.hash == order[i], 'row ${i} in store order'
		}
		rs, _, rs_ok := store_query_scan(ms, '//amount')
		assert rs_ok && rs.len == pd.len, 'the row scan answers the same count'
		for i, m in rs {
			assert m.hash == pd[i].hash && cx.cx_emit_node_str(m.node, false) == cx.cx_emit_node_str(pd[i].node, false), 'row ${i}: columns and rows agree'
		}
		pt := store_columnar_query_matches(ms, '//amount[1]') or { panic('predicate') }
		assert pt.len == order.len, 'a row-invariant predicate lowers across parts: ${pt.len}'
		// a part holding `amount` as a record: the union declines
		c26_call('store-put-doc-text', [h, store_str('[order [id 99] [amount [net 5] [tax 1]]]')])
		col_land(h)
		if _ := store_columnar_query_matches(ms, '//amount') {
			assert false, 'a part holding the field unpromoted must decline'
		}
		rq2 := c26_call('store-query', [h, store_str('//amount')])
		assert col_seq_len(rq2) == order.len + 1, 'the row scan answers'
		c26_call('store-close', [h])
	}
}

// §8 Writes: a table in the single-file layout opens and reads as before; its
// first commit converts it to its first part under a manifest and removes the
// old file and alias sidecar.
fn test_columnar_single_file_table_converts_at_first_commit_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_u26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		mut keys := []string{}
		mut bodies := []string{}
		for i in 0 .. 3 {
			keys << cx.cx_text_hash(c26_canon(i)) or { panic('hash') }
			bodies << c26_canon(i)
		}
		info := store_columnar_schema_info_of(bodies)
		framed := store_columnar_frame(keys, bodies, info.specs, 'zstd') or { panic('frame') }
		store_columnar_write_file(framed, path, 'parquet') or { panic('write') }
		os.write_file(path + '.cxstore-aliases', 'CXSTORE-ALIASES\tv1\nA\t8\t${keys[1]}\norders/1\n') or {
			panic('sidecar')
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		assert ms.col.legacy && !os.exists(path + '.manifest'), 'an open converts nothing'
		assert store_root_count(ms) == 3 && (store_alias(ms, 'orders/1') or { '' }) == keys[1], 'it reads as before'
		pd := store_columnar_query_matches(ms, '//amount') or { panic('single-file pushdown') }
		assert pd.len == 3, 'its pushdown reads its file'
		k3 := col_str(c26_call('store-put-doc-text', [h, store_str(c26_text(3))]))
		c26_call('store-close', [h])
		assert os.exists(path + '.manifest') && !os.exists(path) && !os.exists(path + '.cxstore-aliases'), 'the first commit converted it'
		h2 := c26_open(path, false)
		ms2 := c26_ms(h2)
		assert !ms2.col.legacy && ms2.col.parts.len == 1 && ms2.col.parts[0].rows == 4, 'one part of the four rows'
		for i, k in keys {
			assert c26_get(h2, k) == c26_canon(i), 'doc ${i}'
		}
		assert c26_get(h2, k3) == c26_canon(3), 'the new doc'
		assert (store_alias(ms2, 'orders/1') or { '' }) == keys[1], 'the alias'
		c26_call('store-close', [h2])
	}
}

// §8 Writes: gc rewrites the live rows into parts, one held at a time, drops
// the dead ones and removes the old files; order, documents and aliases are
// unchanged.
fn test_columnar_gc_rewrites_the_live_rows_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_g26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		mut all := []string{}
		for b in 0 .. 3 {
			all << c26_batch(h, b * 10, 10, 'g')
		}
		for i in [1, 4, 12, 17, 25] {
			c26_call('store-delete-doc', [h, store_str(all[i])])
		}
		for i in [4, 17] {
			c26_call('store-put-doc-text', [h, store_str(c26_text(i))])
		}
		c26_call('store-set-alias', [h, store_str('orders/g0'), store_str(all[29])])
		col_land(h)
		ms := c26_ms(h)
		order := store_root_keys(ms).clone()
		aliases := store_alias_map(ms).clone()
		old := ms.col.parts.map(store_columnar_part_path(ms, it.n))
		r := c26_call('store-gc', [h])
		assert col_attr(r, 'objects') == '27', 'gc reports the live docs: ${r}'
		assert ms.col.parts.len == 1 && ms.col.parts[0].rows == 27, 'one part of the 27 live rows'
		assert ms.cold.levels.len == 1, 'one level'
		for p in old {
			assert !os.exists(p), 'the old part ${p} is gone'
		}
		assert store_root_keys(ms) == order, 'the order is unchanged'
		assert store_alias_map(ms) == aliases, 'the aliases are unchanged'
		for k in order {
			assert c26_get(h, k).len > 0, 'every live doc reads back'
		}
		c26_call('store-close', [h])
		h2 := c26_open(path, true)
		assert store_root_keys(c26_ms(h2)) == order, 'a reopen reads the rewrite'
		c26_call('store-close', [h2])
	}
}

// §8 Reads: the resident memory of an open table does not grow with its rows —
// after forty commits no committed document, key or alias is held, the lineage
// has sealed every act, one part at most is decoded, and the levels merged to
// O(log) of the commits; a reopen trusts the sealed lineage.
fn test_columnar_resident_state_is_bounded_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_m26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		for b in 0 .. 40 {
			c26_batch(h, b * 25, 25, 'm')
		}
		assert store_root_count(ms) == 1000 && store_alias_count(ms) == 1000, 'a thousand docs and aliases'
		assert ms.docs.len == 0 && ms.doc_order.len == 0 && ms.aliases.len == 0, 'no committed doc or alias is resident'
		assert ms.advances.len == 0 && ms.adv_pos.len == 0, 'the lineage sealed every act'
		assert ms.alias_dirty.len == 0 && ms.doc_over_dirty.len == 0 && ms.doc_removed.len == 0
			&& ms.alias_removed.len == 0, 'no committed alias or key is held for a flush: ${ms.alias_dirty.len} alias names'
		assert ms.cold.levels.len <= 6, 'the levels merge geometrically: ${ms.cold.levels.len} for 40 commits'
		assert ms.col.cache_n == -1, 'no part decoded before a read'
		k := store_alias(ms, 'orders/m500') or { panic('alias') }
		assert c26_get(h, k) == c26_canon(500), 'a read'
		assert ms.col.cache_keys.len == 25, 'the read decoded one part'
		boot := ms.feed_boot
		c26_call('store-close', [h])
		h2 := c26_open(path, false)
		ms2 := c26_ms(h2)
		assert ms2.feed_boot == boot, 'the reopen trusts the sealed lineage (epoch kept)'
		assert store_adv_head(ms2, 'docs') == 1000, 'the docs plane head survives'
		c26_call('store-close', [h2])
	}
}

// §8 Reads (store.md, a local columnar table: "no document, key or alias of the
// committed rows is held, so it does not grow with the row count";
// cx-platform-store#26: peak RSS bounded by the batch size, not N), read on the
// collector: after a full collection the live heap grows by under 8 bytes a row
// across 100,000 more rows — what grows with the rows is the part list (one
// entry per part) and the levels' names, no per-row state.
//
// cx-platform-store#74: one reading across all the rows also counted a single
// heap step (a collector expansion, or one object kept by a stale word: 1.3 MB
// and 2.1 MB seen on box-p) as growth, and read red in 1 to 2 of 3 runs. The
// rows now go in 21 equal segments (c26_segments), each read after a full
// collection; the bound holds for the MEDIAN segment. (Three segments were
// not enough: box-2 read [2152088, 554504, -543112] with a 2 MiB step in the
// first, a ~550 KB transient live at one reading and gone at the next.) Growth per row shows in every
// segment, so the median keeps it; a one-off step lands in one segment and the
// median leaves it out. The two cases after this one keep the guard honest: a
// seeded step reads under the bound, a seeded per-row retention reads over it.
const c26_segments = 21
const c26_seg_batches = 10 // 10 batches of 500 rows = 5,000 rows a segment

// c26_settle waits for the table's in-flight put-docs merge job, if any
// (cx-platform-store#26 lever 1, store_columnar_merge_bg.v): RULING
// BAR-74-GUARD (a), 11-24 — a job holds its inputs and output (~3 MB) live
// only while in flight, a transient and not per-row growth, so the guard
// reads after it has ended; the bound (no per-row growth) is unchanged.
fn c26_settle(h cx.Node) {
	$if cxstore_columnar ? {
		id := store_handle_of(h) or { panic('no handle') }
		ms := store_lookup(id) or { panic('no store') }
		if ms.col != unsafe { nil } && ms.col.merge != unsafe { nil } {
			store_columnar_merge_wait(ms)
		}
	}
}

// c26_growth answers the live-heap growth (total_bytes after gc_collect, the
// collector's live bytes) of each of c26_segments equal segments of rows put into a
// fresh table. retain_per_row > 0 keeps that many bytes live per row put (a
// seeded per-row retention); step_bytes > 0 keeps one block of that size live
// from the middle of the first segment (a seeded one-off step).
fn c26_growth(tag string, retain_per_row int, step_bytes int) []i64 {
	mut out := []i64{}
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_h26${tag}_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		for b in 0 .. 20 {
			c26_batch(h, b * 500, 500, 'h')
		}
		mut keep := [][]u8{}
		c26_settle(h)
		gc_collect()
		mut last := i64(gc_heap_usage().total_bytes)
		assert last > 0, 'the tests run under the collector (-gc e)'
		mut b := 20
		for seg in 0 .. c26_segments {
			for k in 0 .. c26_seg_batches {
				c26_batch(h, b * 500, 500, 'h')
				b++
				if retain_per_row > 0 {
					for _ in 0 .. 500 {
						keep << []u8{len: retain_per_row}
					}
				}
				if step_bytes > 0 && seg == 0 && k == c26_seg_batches / 2 {
					keep << []u8{len: step_bytes}
				}
			}
			c26_settle(h)
			gc_collect()
			now := i64(gc_heap_usage().total_bytes)
			out << now - last
			last = now
		}
		assert keep.len >= 0
		c26_call('store-close', [h])
	}
	return out
}

fn c26_median(g []i64) i64 {
	mut s := g.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_columnar_live_heap_does_not_grow_with_the_rows_26() {
	$if cxstore_columnar ? {
		g := c26_growth('', 0, 0)
		rows := c26_seg_batches * 500
		m := c26_median(g)
		assert m < 8 * rows, 'the live heap grew by ${m} bytes over ${rows} rows in the median segment (${m / rows} a row; segments ${g})'
	}
}

// cx-platform-store#74 acceptance 1: a one-off heap step is not read as
// growth per row — a 2 MiB block kept from the first segment (the size of the
// steps seen on box-p) leaves the median segment under the bound, while the
// segment that holds it does read the step.
fn test_columnar_live_heap_a_one_off_step_is_not_per_row_growth_74() {
	$if cxstore_columnar ? {
		step := 2 * 1024 * 1024
		g := c26_growth('s', 0, step)
		rows := c26_seg_batches * 500
		m := c26_median(g)
		assert g[0] >= i64(step / 2), 'the seeded step is read in its segment (segments ${g})'
		assert m < 8 * rows, 'a one-off ${step}-byte step read as growth per row: median ${m} bytes over ${rows} rows (segments ${g})'
	}
}

// cx-platform-store#74 acceptance 2: a real per-row retention fails the bound
// — 16 bytes kept live per row put reads over 8 bytes a row in the median
// segment.
fn test_columnar_live_heap_a_seeded_per_row_retention_fails_the_bound_74() {
	$if cxstore_columnar ? {
		g := c26_growth('r', 16, 0)
		rows := c26_seg_batches * 500
		m := c26_median(g)
		assert m >= 8 * rows, 'a seeded 16-byte-a-row retention read under the bound: median ${m} bytes over ${rows} rows (segments ${g})'
	}
}

// cx-platform-store#56: a word in the program's data segment whose value lies
// inside the collector's heap keeps whatever object covers that address
// alive for the life of the process — the collector scans the data segment
// word by word and cannot tell a pointer from an integer. store_columnar_test's
// live-heap case read 1–1.8 MB against its 800 KB bound because the store's
// own `grp_append_timeout` (5 s as a Duration, 5,000,000,000 = 0x12a05f200)
// sat in the data segment while the heap was mapped at ~0x123000000–0x138000000:
// whichever 0.5–1.2 MB batch buffer the allocator placed over that address
// stayed marked through every later collection.
//
// Read in this file because this binary links the group code (and so the
// constant) beside the live-heap case. The test drops 256 MB of 1 MiB blocks
// laid over the heap's first addresses and asks the collector to reclaim every
// one; a block still allocated after two full collections is held by a word
// that is not a pointer, and the failure names the data-segment words that
// hold it.

const fr56_block = 1 << 20
const fr56_span = usize(256) << 20
const fr56_mask = u64(0x5a5a000000000000)

// fr56_drop allocates the blocks and answers their addresses, masked so this
// test's own arrays hold no pointer to them.
@[noinline]
fn fr56_drop() []u64 {
	mut addrs := []u64{cap: 320}
	$if vgc ? {
		mut blocks := [][]u8{cap: 320}
		mut top := usize(0)
		for blocks.len < 320 {
			b := []u8{len: fr56_block}
			a := usize(b.data)
			addrs << (u64(a) ^ fr56_mask)
			blocks << b
			if a + usize(fr56_block) > top {
				top = a + usize(fr56_block)
			}
			if top >= vgc_arena_lo + fr56_span {
				break
			}
		}
		blocks.clear()
	}
	return addrs
}

// fr56_holders names the data-segment words whose value lies inside [a, a + n).
fn fr56_holders(a usize, n usize) string {
	mut out := []string{}
	$if vgc ? {
		for k in 0 .. vgc_nseg {
			mut q := vgc_seg_lo[k]
			for q + 8 <= vgc_seg_hi[k] {
				w := unsafe { *(&usize(voidptr(q))) }
				if w >= a && w < a + n {
					out << 'data${k}+${q - vgc_seg_lo[k]} = ${u64(w)} (0x${u64(w).hex()})'
				}
				q += 8
			}
		}
	}
	return if out.len == 0 { 'no data-segment word' } else { out.join(', ') }
}

// fr56_stack_holders names the words of this thread's stack, in the window the
// last collection scanned, whose value lies inside [a, a + n), by their offset
// below the stack top (cx-platform-store#156: a held block named by no
// data-segment word was held by a word on the test thread's own stack).
fn fr56_stack_holders(a usize, n usize) string {
	mut out := []string{}
	$if vgc ? {
		_, lo, hi := vgc_my_stack_info()
		mut q := lo & ~usize(7)
		for q + 8 <= hi {
			w := unsafe { *(&usize(voidptr(q))) }
			if w >= a && w < a + n {
				out << 'stack top-${hi - q}'
			}
			q += 8
		}
		if out.len > 0 {
			out << 'of a ${hi - lo} B window'
		}
	}
	return if out.len == 0 { 'no stack word' } else { out.join(', ') }
}

// fr56_case drops the blocks, collects twice and asserts that every block is
// reclaimed; a held block is named with the data-segment and stack words that
// hold it. Its own frame, and every frame it calls, lies below its caller's.
@[noinline]
fn fr56_case() {
	$if vgc ? {
		addrs := fr56_drop()
		assert addrs.len > 0
		// fr56_drop's dead frames lie where the collections' frames go
		fr56_scrub()
		gc_collect()
		gc_collect()
		mut held := []string{}
		for m in addrs {
			a := usize(m ^ fr56_mask)
			if vgc_addr_status(voidptr(a)) & 1 == 1 {
				held << '0x${u64(a).hex()} by ${fr56_holders(a, usize(fr56_block))}; ${fr56_stack_holders(a,
					usize(fr56_block))}'
			}
		}
		assert held.len == 0, '${held.len} of ${addrs.len} dropped 1 MiB blocks are still allocated after two full collections (heap 0x${u64(vgc_arena_lo).hex()}..0x${u64(vgc_arena_hi).hex()}): ${held.join('; ')}'
	}
}

// fr56_reclaim runs the case on zeroed stack: fr56_scrub first zeroes the
// stack below this frame, where fr56_case's frame and every frame it calls go,
// so a slot the case has not written at a collection holds 0, not a word an
// earlier test left there (cx-platform-store#156).
@[noinline]
fn fr56_reclaim() {
	fr56_scrub()
	fr56_case()
}

// fr56_scrub zeroes 64 KB of the stack below its caller.
@[noinline]
fn fr56_scrub() u64 {
	mut z := [8192]u64{}
	unsafe { vmemset(&z[0], 0, int(sizeof(z))) }
	return fr56_sink(&z[0])
}

// fr56_sink reads the word at p, so the frame that passes it is written.
@[noinline]
fn fr56_sink(p &u64) u64 {
	return unsafe { *p }
}

// fr56_plant leaves 64 KB of stack below its caller full of words inside the
// heap's first 256 MB, each 1 KB of it spread over the whole span — what an
// earlier test's frames leave behind at the depth the next test's frames take.
@[noinline]
fn fr56_plant() u64 {
	mut z := [8192]u64{}
	$if vgc ? {
		for i in 0 .. z.len {
			z[i] = u64(vgc_arena_lo) + u64((i * 97) % 256) * u64(fr56_block) + 4096
		}
	}
	return fr56_sink(&z[0])
}

fn test_a_dropped_block_is_reclaimed_wherever_the_heap_places_it_56() {
	fr56_reclaim()
}

// cx-platform-store#156: the reclaim reads red once in a run when a frame of
// the case takes a slot an earlier test's frame left a heap word in, and the
// slot is not written before the collection — the collector scans every word
// of a live frame, so the block laid over that address stays allocated. Here
// the earlier frame is planted, so the red is not left to where the earlier
// tests' words fall.
fn test_a_dropped_block_is_reclaimed_over_an_earlier_frames_words_156() {
	fr56_plant()
	fr56_reclaim()
}

// c26_row_batch puts rows from..from+n-1 shaped as bulk-load's CSV rows
// (cx-platform-reference bulk-load load.cx doc-of) in ONE put-docs call, each
// under the alias orders/<id>
fn c26_row_batch(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[row id="${i}" [customer "cust${i % 50000}"] [total "${i % 9999}.77"] [status "pending"] [updated_at "2026-10-02T12:01:00Z"]]') or {
			panic('parse')
		}
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('put-docs') }
	assert !col_is_err(r), 'put-docs: ${col_err_code(r)} ${col_err_msg(r)}'
}

// §10.1 Memory (cx-platform-store#26): a commit that merges levels streams
// the merged level and the merged lineage segment to their files (as #17's
// background merge does), and its join tables are sized once, so a merge's
// garbage on the collector's heap stays under 3.5x the merged files — not
// each image whole in memory and copied out (at 300,000 rows the merges were
// ~4.7 KB a row of the ~15 KB a row a 10,000-row put-docs allocated). Equal
// batches: the commit that merges levels (the second while a commit merged
// pairs; the fifth since it merges five levels of a size in one pass) merges
// the earlier levels and segments with its own; its extra allocation over the
// first commit's is the merge's.
fn test_columnar_commit_merge_streams_its_image_26() {
	$if cxstore_columnar ? {
		dir := os.join_path(os.temp_dir(), 'cxcol_mg26_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 't.parquet')
		h := c26_open(path, false)
		// the merge this test reads is the commit's own: its five 8,000-row
		// levels (40,000 records) are past col_merge_bg_min, which would send
		// the group to the worker (cx-platform-store#26 lever 1) and leave the
		// commit no merge to attribute; the worker runs the same
		// cold_merge_group_to (store_columnar_merge_bg_26_test.v covers it)
		mut ms, _, ok := store_get_open(h)
		assert ok
		ms.col.merge_bg_min = max_int
		n := 8000
		mut at := [gc_total_allocated()]
		mut levels := 0
		for b in 0 .. cold_group_fanin {
			c26_row_batch(h, b * n, n)
			at << gc_total_allocated()
		}
		first := i64(at[1] - at[0])
		second := i64(at[cold_group_fanin] - at[cold_group_fanin - 1])
		mut merged := i64(0)
		for e in os.ls(dir) or { []string{} } {
			if e.contains('.level-') {
				levels++
			}
			if e.contains('.level-') || e.contains('lin') {
				merged += os.file_size(os.join_path(dir, e))
			}
		}
		assert levels == 1, 'commit ${cold_group_fanin} merged the ${cold_group_fanin} levels (${levels} level files)'
		extra := second - first
		// on 3c2428e: 56.0 MB over the first for 13.5 MB of merged files (4.1x:
		// each image whole in memory, grown by doubling, then copied out, and
		// collector maps rehashing per record); streamed with tables sized once,
		// 41.0 MB (3.0x)
		assert extra < 7 * merged / 2, 'the merging commit allocated ${extra} bytes more than the first (${second} vs ${first}); the merged level + lineage files are ${merged} bytes'
		c26_call('store-close', [h])
	}
}

// §6.1 put-docs (cx-platform-store#26): a batch's aliases land as the
// set-alias calls they replace — over a committed (cold) alias in its
// position, over a removed one as a new alias at the end, a name given twice
// at its later target — whichever lookup the batch reuses for the undo list
fn test_columnar_put_docs_aliases_over_cold_removed_and_repeated_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_ao26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		ka := c26_batch(h, 0, 20, 'k')
		assert ms.cold != unsafe { nil } && ms.aliases.len == 0, 'the first batch is committed (cold)'
		c26_call('store-delete-alias', [h, store_str('orders/k5')])
		mut docs := []cx.Node{}
		for i in 100 .. 105 {
			docs << c26_doc(c26_text(i))
		}
		names := ['orders/k0', 'orders/k5', 'orders/new1', 'orders/new1', 'orders/k1']
		r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
			cx.mk_map([sw_kv('aliases', store_seq(names.map(cx.mk_string(it))))])]) or {
			panic('put-docs')
		}
		assert !col_is_err(r), 'put-docs: ${col_err_code(r)} ${col_err_msg(r)}'
		mut kb := []string{}
		for it in r.element().items {
			kb << it.string_value()
		}
		check := fn [ka, kb] (m &MemStore) {
			assert (store_alias(m, 'orders/k0') or { '' }) == kb[0], 'a cold alias overridden'
			assert (store_alias(m, 'orders/k5') or { '' }) == kb[1], 'a removed alias set again'
			assert (store_alias(m, 'orders/new1') or { '' }) == kb[3], 'a name given twice: the later target'
			assert (store_alias(m, 'orders/k1') or { '' }) == kb[4], 'a second cold override'
			assert (store_alias(m, 'orders/k2') or { '' }) == ka[2], 'an untouched cold alias'
			assert store_alias_count(m) == 21, '20 + new1 (k5 removed and set again): ${store_alias_count(m)}'
			ns := store_alias_names(m)
			assert ns.len == 21
			for n in ns {
				assert ns.filter(it == n).len == 1, '${n} listed once'
			}
			assert ns.index('orders/k0') < ns.index('orders/k2'), 'an override keeps its position'
			assert ns.index('orders/k5') > ns.index('orders/k19'), 'a removed alias set again joins the end'
		}
		check(ms)
		before := store_alias_names(ms)
		c26_call('store-close', [h])
		ro := c26_open(path, true)
		rms := c26_ms(ro)
		check(rms)
		assert store_alias_names(rms) == before, 'the reopen lists the aliases in the same order'
		c26_call('store-close', [ro])
	}
}

// §5.1 / §8: two tables in one directory seal their lineage into segments of
// their own — neither's commit removes the other's.
fn test_columnar_tables_in_one_directory_keep_their_lineage_26() {
	$if cxstore_columnar ? {
		dir := os.join_path(os.temp_dir(), 'cxcol_d26_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic('mkdir') }
		defer {
			os.rmdir_all(dir) or {}
		}
		p1 := os.join_path(dir, 'a.parquet')
		p2 := os.join_path(dir, 'b.parquet')
		h1 := c26_open(p1, false)
		h2 := c26_open(p2, false)
		c26_batch(h1, 0, 5, 'x')
		c26_batch(h2, 0, 5, 'y')
		c26_batch(h1, 5, 5, 'x')
		b1 := c26_ms(h1).feed_boot
		b2 := c26_ms(h2).feed_boot
		c26_call('store-close', [h1])
		c26_call('store-close', [h2])
		r1 := c26_open(p1, false)
		r2 := c26_open(p2, false)
		assert c26_ms(r1).feed_boot == b1 && c26_ms(r2).feed_boot == b2, 'both lineages survive'
		assert store_adv_head(c26_ms(r1), 'docs') == 10 && store_adv_head(c26_ms(r2), 'docs') == 5, 'each its own heads'
		c26_call('store-close', [r1])
		c26_call('store-close', [r2])
	}
}

// §8 Writes: single-document records commit as a part once the log passes
// store_columnar_commit_recs — the hot tier stays bounded.
fn test_columnar_log_commits_past_the_threshold_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_t26_${os.getpid()}.parquet')
		col_rm_table(path)
		defer {
			col_rm_table(path)
		}
		h := c26_open(path, false)
		ms := c26_ms(h)
		for i in 0 .. store_columnar_commit_recs + 1 {
			c26_call('store-put-doc-text', [h, store_str('[r [n ${i}]]')])
		}
		assert ms.col.parts.len == 1 && ms.col.parts[0].rows == store_columnar_commit_recs + 1, 'the records past the threshold were committed'
		assert ms.columnar_delta_recs == 0 && ms.doc_order.len == 0, 'the hot tier restarted empty'
		c26_call('store-put-doc-text', [h, store_str('[r [n -1]]')])
		assert ms.columnar_delta_recs == 1 && ms.col.parts.len == 1, 'the next record rides in the log'
		c26_call('store-close', [h])
	}
}

// cx-platform-store#31 (store.md §8 "Writes", §10.1 W1-DUR)
fn col_rl_root() string {
	root := os.join_path(os.temp_dir(), 'cx_store_col_reclog_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn col_rl_store(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

// the device flushes made so far: F_FULLFSYNC, F_BARRIERFSYNC, fsync
fn col_rl_flushes() (u64, u64, u64) {
	return cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
}

fn col_rl_put(h cx.Node, i int) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[order id="o-${i}" [customer "c-${i}"] [total "${i}.00"]]')]) or {
		panic('put none')
	}
	assert !col_is_err(r), 'put ${i}: ${r}'
}

// a local columnar table (store.md §8): each put's delta-log append is one held
// write flushed at the commit's level; a commit lands the log as a part and
// removes it, and the next put starts a new log.
fn test_a_columnar_delta_log_is_held_flushed_and_restarted_after_a_commit() {
	$if cxstore_columnar ? {
		root := col_rl_root()
		os.mkdir_all(root) or {}
		defer {
			os.rmdir_all(root) or {}
		}
		path := os.join_path(root, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !(h.is_element() && h.element().name == 'err'), 'open: ${h}'
		mut ms := col_rl_store(h)
		n := 50
		f0, b0, s0 := col_rl_flushes()
		for i in 0 .. n {
			col_rl_put(h, i)
		}
		f1, b1, s1 := col_rl_flushes()
		f, b, s := f1 - f0, b1 - b0, s1 - s0
		$if macos {
			assert f >= u64(n), 'every default columnar commit is an F_FULLFSYNC: ${f} for ${n}'
			assert b == 0
		} $else {
			assert s >= u64(n)
		}
		_ = s
		assert os.exists(path + '.cxstore-delta')
		assert ms.rec_log.opens == 1, 'the delta log is opened once (${ms.rec_log.opens})'
		assert ms.rec_log.syncs == u64(n)
		// a commit lands the log as a part and removes it: the held descriptor goes with it
		store_persist(mut ms) or { panic('commit: ${err}') }
		assert !os.exists(path + '.cxstore-delta'), 'the commit removed the delta log'
		assert ms.rec_log.fd_now() == -1, 'no descriptor is held on the removed log'
		for i in n .. 2 * n {
			col_rl_put(h, i)
		}
		assert os.exists(path + '.cxstore-delta'), 'the next put starts a new log'
		assert ms.rec_log.opens == 2
		store_stdlib_builtin_inner('store-close', [h]) or {}
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		l := store_stdlib_builtin_inner('store-list-docs', [h2]) or { panic('list') }
		assert l.element().items.len == 2 * n, 'every acknowledged put reads back (${l.element().items.len})'
		store_stdlib_builtin_inner('store-close', [h2]) or {}
	}
}

// cx-platform-store#32 (store.md §10.1 W1-DUR): at durability `none` a commit
// makes "no device flush". A local columnar table opened at `none` takes N
// put-doc + set-alias commits with no device flush per op; and its seals make
// none either (cx-platform-store#47, §10.1 "A seal is flushed per its table's
// durability"): at `full` and `barrier` a seal flushes as it always did.

fn cdur_root() string {
	root := os.join_path(os.temp_dir(), 'cx_store_coldur_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn cdur_flushes() u64 {
	return cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
}

fn cdur_put_alias(h cx.Node, i int) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row id="r-${i}" [v "${i}"]]')]) or {
		panic('put none')
	}
	assert !col_is_err(r), 'put ${i}: ${r}'
	hash := store_arg_str(r) or { panic('put answered no hash: ${r}') }
	a := store_stdlib_builtin_inner('store-set-alias', [h, store_str('row/${i}'), store_str(hash)]) or {
		panic('set-alias none')
	}
	assert !col_is_err(a), 'set-alias ${i}: ${a}'
}

fn cdur_open(path string, level string) (cx.Node, &MemStore) {
	mut h := store_str('')
	$if cxstore_columnar ? {
		h = store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
	}
	assert !col_is_err(h), 'open: ${h}'
	if level != '' {
		if e := durability_apply(h, level) {
			panic('durability ${level}: ${e}')
		}
	}
	id := store_handle_of(h) or { panic('handle') }
	ms := store_lookup(id) or { panic('store') }
	return h, ms
}

fn test_a_none_columnar_table_makes_no_device_flush_per_put_and_alias() {
	$if cxstore_columnar ? {
		root := cdur_root()
		os.mkdir_all(root) or {}
		defer {
			os.rmdir_all(root) or {}
		}
		path := os.join_path(root, 'rows.parquet')
		h, ms := cdur_open(path, 'none')
		cdur_put_alias(h, 0) // creates the delta log (its header is the log's own)
		n := 300
		f0 := cdur_flushes()
		for i in 1 .. n {
			cdur_put_alias(h, i)
		}
		f1 := cdur_flushes()
		assert ms.col.parts.len == 0, 'no seal ran inside the loop (${ms.col.parts.len} parts)'
		assert f1 == f0, 'a none columnar table made ${f1 - f0} device flushes for ${n - 1} put-doc + set-alias commits; §10.1 none makes none'
		assert ms.rec_log.syncs == 0, 'the delta log flushed ${ms.rec_log.syncs} times at none'
		store_stdlib_builtin_inner('store-close', [h]) or {}
		// every acknowledged put and alias reads back
		h2, _ := cdur_open(path, '')
		l := store_stdlib_builtin_inner('store-list-docs', [h2]) or { panic('list') }
		assert l.element().items.len == n
		g := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('row/${n - 1}')]) or {
			panic('get-alias')
		}
		assert !col_is_err(g) && (store_arg_str(g) or { '' }) != ''
		store_stdlib_builtin_inner('store-close', [h2]) or {}
	}
}

// §10.1 (cx-platform-store#47): a delta-log commit at `none` — the seal the
// commit threshold runs, its part, level images, manifest and lineage seal —
// makes no device flush; every committed record reads back after a reopen.
fn test_a_none_columnar_seal_makes_no_device_flush_47() {
	$if cxstore_columnar ? {
		root := cdur_root() + '_seal'
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or {}
		defer {
			os.rmdir_all(root) or {}
		}
		path := os.join_path(root, 'rows.parquet')
		h, ms := cdur_open(path, 'none')
		// two records an op: the loop passes the commit threshold twice
		n := store_columnar_commit_recs + 200
		f0, b0, s0 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
		for i in 0 .. n {
			cdur_put_alias(h, i)
		}
		full, barrier, plain := cxstore.sync_count_full() - f0, cxstore.sync_count_barrier() - b0,
			cxstore.sync_count_fsync() - s0
		assert ms.col.parts.len == 2, 'two seals ran (${ms.col.parts.len} parts)'
		assert full == 0 && barrier == 0 && plain == 0, 'a none table\'s seals made ${full} F_FULLFSYNC, ${barrier} F_BARRIERFSYNC and ${plain} fsync; §10.1 none makes none'
		store_stdlib_builtin_inner('store-close', [h]) or {}
		h2, _ := cdur_open(path, '')
		l := store_stdlib_builtin_inner('store-list-docs', [h2]) or { panic('list') }
		assert l.element().items.len == n, 'every committed put reads back (${l.element().items.len} of ${n})'
		store_stdlib_builtin_inner('store-close', [h2]) or {}
	}
}

// §10.1 (cx-platform-store#47): a 3-batch put-docs load — each batch one
// commit, a seal — makes no device flush on a table at `none`; at `full` and
// at `barrier` each seal flushes as before (its part and level images plain,
// its manifest and lineage sidecar `full`: the one-flush-per-job rule); and a
// batch that names `full` on a `none` table is flushed as at `full`.
fn cdur_load(level string, batch_level string) (u64, u64, u64) {
	mut out := [u64(0), 0, 0]
	$if cxstore_columnar ? {
		root := cdur_root() + '_pd_${level}_${batch_level}'
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or {}
		defer {
			os.rmdir_all(root) or {}
		}
		path := os.join_path(root, 'orders.parquet')
		h, ms := cdur_open(path, level)
		f0, b0, s0 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
		for b in 0 .. 3 {
			mut docs := []cx.Node{}
			mut names := []cx.Node{}
			for i in b * 100 .. (b + 1) * 100 {
				docs << c26_doc(c26_text(i))
				names << cx.mk_string('orders/d${i}')
			}
			mut kv := [sw_kv('aliases', store_seq(names))]
			if batch_level != '' {
				kv << sw_kv('durability', cx.mk_string(batch_level))
			}
			r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs), cx.mk_map(kv)]) or {
				panic('put-docs')
			}
			assert !col_is_err(r), 'put-docs ${b}: ${r}'
		}
		out = [cxstore.sync_count_full() - f0, cxstore.sync_count_barrier() - b0,
			cxstore.sync_count_fsync() - s0]
		assert ms.col.parts.len == 3, 'three batches, three seals (${ms.col.parts.len} parts)'
		store_stdlib_builtin_inner('store-close', [h]) or {}
		h2, ms2 := cdur_open(path, '')
		assert store_root_count(ms2) == 300 && store_alias_count(ms2) == 300, 'every batch reads back'
		store_stdlib_builtin_inner('store-close', [h2]) or {}
	}
	return out[0], out[1], out[2]
}

fn test_a_put_docs_load_flushes_its_seals_per_its_tables_durability_47() {
	$if cxstore_columnar ? {
		nf, nb, ns := cdur_load('none', '')
		assert nf == 0 && nb == 0 && ns == 0, 'a none put-docs load made ${nf} F_FULLFSYNC, ${nb} F_BARRIERFSYNC, ${ns} fsync; §10.1 none makes none'
		for level in ['full', 'barrier'] {
			f, b, s := cdur_load(level, '')
			assert b == 0, '${level}: a seal never takes the barrier flush (${b})'
			$if macos {
				// per seal: the manifest and the lineage sidecar are the job's
				// `full` flushes, its part and level images plain
				assert f >= 3 && f <= 6, '${level}: ${f} F_FULLFSYNC for 3 seals'
				assert s >= 3, '${level}: ${s} plain fsync for 3 seals (one part each)'
			} $else {
				assert f == 0 && s >= 6, '${level}: ${s} fsync for 3 seals'
			}
		}
		// a batch naming `full` on a none table: its seal flushes as at full
		ff, fb, fs := cdur_load('none', 'full')
		assert fb == 0
		$if macos {
			assert ff >= 3 && ff <= 6 && fs >= 3, 'a full batch on a none table: ${ff} F_FULLFSYNC, ${fs} fsync'
		} $else {
			assert fs >= 6
		}
	}
}

// §5 Schema, heterogeneity, nesting (cx-platform-store#29: the schema in one
// pass, the cells read in place): the schema is the union of the top-level
// fields, a uniform scalar field promotes as one typed column and a uniform
// flat sub-record as its `name.sub` columns, a field of mixed shapes or
// repeated in one document (RULED #767) or named as a reserved column never
// promotes, a widened column (int and float) is not exact, and a row missing a
// field holds null. The one-pass derivation answers what the two-pass one did
// (spelled here as it stood at store b61647d) over the same documents, cell
// for cell.
fn test_columnar_schema_one_pass_29() {
	$if cxstore_columnar ? {
		texts := [
			'[r [a 1] [b "x"] [c [p 1] [q 2.5]]]',
			'[r [a 2.5] [b "y"] [c [p 2] [q 3]] [d true]]',
			'[r [d false] [e 1] [e 2]]',
			'[r [f 1] [e 3]]',
			'[r [f [g 1]]]',
			'[r [__cx_key "k"] [__cx_doc "d"]]',
			'[r [h k=1 "x"]]',
			'[r [i [j [l 1]]]]',
			'[r [s "t"] [u 0.01] [v 2026-10-29]]',
			'[r [s "w"] [u "0.02"]]',
			'[r]',
			'[r "bare text" 7]',
		]
		mut docs := []cx.Document{}
		for t in texts {
			docs << cx.parse(t) or { panic('parse ${t}: ${err}') }
		}
		// a scalar field named as a record's flattened path folds into that column
		for t in ['[r [m.n 1]]', '[r [m [n 2]]]'] {
			if d := cx.parse(t) {
				docs << d
			}
		}
		info := store_columnar_schema_info_docs(docs)
		got := info.specs.map('${it.name}:${it.type_name}:${it.exact}')
		// a: int then float widens (not exact); b: one string type; c.p int;
		// c.q float then int widens; d: bool; e: twice in a document; f: scalar
		// then record; the reserved names; h attributed; i deeper than one level
		for want in ['a:float:false', 'b:string:true', 'c.p:int:true', 'c.q:float:false',
			'd:bool:true'] {
			assert want in got, 'spec ${want} in ${got}'
		}
		for name in ['e', 'f', 'f.g', '__cx_key', '__cx_doc', 'h', 'i', 'i.j'] {
			assert !got.any(it.starts_with('${name}:')), '${name} never promotes: ${got}'
		}
		for name in ['a', 'b', 'c', 'd', 'e', 'f', 'h', 'i', 's', 'u', 'v', '__cx_key'] {
			assert name in info.tops, 'top-level name ${name}'
		}
		assert 'r' in info.deep && 'j' in info.deep && 'l' in info.deep && 'p' in info.deep
			&& 'a' !in info.deep, 'deep names: ${info.deep}'
		names := info.specs.map(it.name)
		mut sorted := names.clone()
		sorted.sort()
		assert names == sorted && names.len == got.len, 'one column a path, in name order'
		// the two-pass derivation, as it stood
		ref := fn (ds []cx.Document) []string {
			mut shapes := map[string]int{}
			mut seen_at := map[string]int{}
			for di, doc in ds {
				if doc.elements.len == 0 || !doc.elements[0].is_element() {
					continue
				}
				for child in doc.elements[0].element().items {
					name, shape, _, _, _ := store_columnar_child_shape(child)
					if name == '' {
						continue
					}
					if name == store_columnar_reserved_key || name == store_columnar_reserved_doc
						|| seen_at[name] == di + 1 {
						shapes[name] = 1 << col_shape_complex
						continue
					}
					seen_at[name] = di + 1
					shapes[name] = shapes[name] | (1 << shape)
				}
			}
			mut order := []string{}
			mut types := map[string]string{}
			mut exact := map[string]bool{}
			for doc in ds {
				if doc.elements.len == 0 || !doc.elements[0].is_element() {
					continue
				}
				for child in doc.elements[0].element().items {
					name, shape, leaf, sn, sv := store_columnar_child_shape(child)
					if name == '' {
						continue
					}
					mut paths := []string{}
					mut leaves := []ColumnarLeaf{}
					if shapes[name] == (1 << col_shape_scalar) && shape == col_shape_scalar {
						paths << name
						leaves << leaf
					} else if shapes[name] == (1 << col_shape_record) && shape == col_shape_record {
						for i, subn in sn {
							paths << '${name}.${subn}'
							leaves << sv[i]
						}
					}
					for i, path in paths {
						if path !in types {
							order << path
							exact[path] = true
						}
						cur := types[path]
						if !leaves[i].native || (cur != '' && cur != leaves[i].token) {
							exact[path] = false
						}
						types[path] = store_columnar_unify_type(cur, leaves[i].token)
					}
				}
			}
			order.sort()
			return order.map('${it}:${types[it]}:${exact[it]}')
		}
		assert got == ref(docs), 'one pass ${got} vs two passes ${ref(docs)}'
		// the cells: each field at its column, null where a row lacks it,
		// a text field's text, a typed field's value, a record's sub-cells
		at := store_columnar_field_index(info.specs)
		null := cx.TableCellValue(cx.NullValue{})
		for di, doc in docs {
			mut row := [cx.TableCellValue('key'), cx.TableCellValue('body')]
			store_columnar_row_cells_into(mut row, doc, info.specs, at, null)
			assert row.len == 2 + info.specs.len && row[0] == cx.TableCellValue('key'), 'row ${di} shape'
			mut want := []cx.TableCellValue{len: info.specs.len, init: null}
			if doc.elements.len > 0 && doc.elements[0].is_element() {
				for child in doc.elements[0].element().items {
					name, shape, leaf, sn, sv := store_columnar_child_shape(child)
					if shape == col_shape_scalar {
						if k := at[name] {
							want[k] = store_columnar_coerce_cell(leaf.val, info.specs[k].type_name)
						}
					} else if shape == col_shape_record {
						for i, subn in sn {
							if k := at['${name}.${subn}'] {
								want[k] = store_columnar_coerce_cell(sv[i].val,
									info.specs[k].type_name)
							}
						}
					}
				}
			}
			assert row[2..] == want, 'row ${di} (${texts[di] or { 'm.n' }}): ${row[2..]} vs ${want}'
			assert store_columnar_row_cells_at(doc, info.specs, at) == want, 'row ${di} alone'
		}
		b := store_columnar_text_cell('0.01', 'string', null)
		assert b == cx.TableCellValue('0.01') && store_columnar_text_cell('1', 'int', null) == null
	}
}

// store.md §8 Layout (cx-platform-store#29): a part's columns are built in place
// from its documents and handed to the Parquet / Arrow-IPC writer, and the file
// is byte for byte the one the CXCol data-bin path writes for the same
// documents — fields-shaped rows (text children), attribute-shaped rows (no
// promoted column), typed scalars that widen, records flattened, names that
// never promote, a document lacking a field (null), and a column with no null.
fn test_a_part_written_from_its_columns_is_the_data_bin_paths_file_29() {
	$if cxstore_columnar ? {
		mut texts := []string{}
		for i in 0 .. 300 {
			status := if i % 3 == 0 { 'paid' } else { 'open' }
			texts << "[row id='o-${i}' [customer 'c-${i % 13}'] [total '0.${i % 100:02}'] [status '${status}'] [updated_at '2026-10-31T03:${i % 60:02}:00Z']]"
			texts << "[row id='a-${i}' customer='c-${i % 13}' total='0.${i % 100:02}' status='paid']"
		}
		texts << [
			'[r [a 1] [b "x"] [c [p 1] [q 2.5]]]',
			'[r [a 2.5] [b "y"] [c [p 2] [q 3]] [d true]]',
			'[r [d false] [e 1] [e 2]]',
			'[r [f 1] [e 3]]',
			'[r [f [g 1]]]',
			'[r [__cx_key "k"] [__cx_doc "d"]]',
			'[r [h k=1 "x"]]',
			'[r [i [j [l 1]]]]',
			'[r [s "t"] [u 0.01] [v 2026-10-29] [w -7]]',
			'[r [s "w"] [u "0.02"] [w 9223372036854775807]]',
			'[r [s "café ✓"] [w 0]]',
			'[r]',
			'[r "bare text" 7]',
		]
		mut keys := []string{}
		mut docs := []cx.Document{}
		for i, t in texts {
			keys << 'key-${i}'
			docs << cx.parse(t) or { panic('parse ${t}: ${err}') }
		}
		info := store_columnar_schema_info_docs(docs)
		for want in ['customer', 'total', 'status', 'updated_at', 'a', 'c.p', 'd', 'w'] {
			assert info.specs.any(it.name == want), '${want} promotes: ${info.specs.map(it.name)}'
		}
		root := os.join_path(os.temp_dir(), 'cxcol_cols29_${os.getpid()}')
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or { panic(err) }
		defer {
			os.rmdir_all(root) or {}
		}
		for enc in ['parquet', 'arrow-ipc'] {
			for n in [texts.len, 1, 2] {
				ks := keys[keys.len - n..]
				bs := texts[texts.len - n..]
				ds := docs[docs.len - n..]
				specs := store_columnar_schema_info_docs(ds).specs
				a := os.join_path(root, 'a-${enc}-${n}')
				b := os.join_path(root, 'b-${enc}-${n}')
				framed := store_columnar_frame_docs(ks, bs, ds, specs, 'zstd') or {
					panic('frame: ${err}')
				}
				store_columnar_write_file(framed, a, enc) or { panic('data-bin write: ${err}') }
				mut t := store_columnar_columns(ks, bs, ds, specs) or { panic('columns: ${err}') }
				assert t.len() == n
				store_columnar_write_columns(mut t, b, enc) or { panic('columns write: ${err}') }
				fa := os.read_bytes(a) or { panic(err) }
				fb := os.read_bytes(b) or { panic(err) }
				assert fa == fb, '${enc} ${n} rows: the column writer file (${fb.len} B) differs from the data-bin path file (${fa.len} B)'
				ra := store_columnar_read_file(a, enc) or { panic(err) }
				rb := store_columnar_read_file(b, enc) or { panic(err) }
				assert ra == rb
			}
		}
	}
}

// cx-platform-store#29: rows whose field names repeat the previous row's in
// order find their columns by position — the schema pass and the fill make
// the string-keyed name lookups for the first row only (8 a row before)
fn test_same_shape_rows_reuse_column_positions_29() {
	$if cxstore_columnar ? {
		mut docs := []cx.Document{}
		for i in 0 .. 2500 {
			docs << cx.parse('[row [a ${i}] [b "s${i}"] [c 3.5] [d true]]') or { panic(err) }
		}
		info := store_columnar_schema_info_docs(docs)
		rows := docs // the fill reads a row where it lies (&rows[i])
		assert info.specs.map(it.name) == ['a', 'b', 'c', 'd']
		assert info.name_lookups == 4, 'schema name lookups ${info.name_lookups} for 2500 same-shape rows (want 4)'
		at := store_columnar_field_index(info.specs)
		mut cells := []ColumnarCell{len: info.specs.len}
		mut pos := ColumnarRowPos{}
		for i in 0 .. docs.len {
			store_columnar_cells_of(mut cells, &rows[i], at, mut pos)
			assert cells[0].kind == 2 && cells[0].val.int_value() == i
			assert cells[1].kind == 1 && cells[1].text == 's${i}'
		}
		assert pos.lookups == 4, 'fill lookups ${pos.lookups} for 2500 same-shape rows (want 4)'
	}
}

// cx-platform-store#29 (symbol profile 11-23): the fill reads each document
// where it lies — a 2500-row fill of same-shape rows allocates nothing a row
// (it heap-copied the 272-byte Document per call: 49 of the fields shape's
// 57 ms in the fill, and the collections that copy paid for)
fn test_cells_fill_allocates_nothing_a_row_29() {
	$if cxstore_columnar ? {
		mut docs := []cx.Document{}
		for i in 0 .. 2500 {
			docs << cx.parse('[row [a ${i}] [b "s${i}"] [c 3.5] [d true]]') or { panic(err) }
		}
		info := store_columnar_schema_info_docs(docs)
		rows := docs // the fill reads a row where it lies (&rows[i])
		at := store_columnar_field_index(info.specs)
		mut cells := []ColumnarCell{len: info.specs.len}
		mut pos := ColumnarRowPos{}
		store_columnar_cells_of(mut cells, &rows[0], at, mut pos)
		a0 := gc_total_allocated()
		assert a0 > 0, 'the tests run under the collector (-gc e)'
		for i in 0 .. docs.len {
			store_columnar_cells_of(mut cells, &rows[i], at, mut pos)
		}
		grown := gc_total_allocated() - a0
		assert grown < u64(docs.len) * 16, 'the fill allocated ${grown} B for ${docs.len} same-shape rows (want < 16 B a row)'
		assert cells[0].kind == 2 && cells[0].val.int_value() == 2499
	}
}

// cx-platform-store#29 (bdf72f2f moved the fields/attrs row 1.09 -> 1.22): the
// schema pass classified every `[name 'text']` / `[name <scalar>]` field through
// store_columnar_child_shape, whose answer carries an empty sub-name and an
// empty sub-value array; under the collector an empty array literal allocates
// its data, so that was two heap objects a field (126 B a row of this shape),
// none for the same values as attributes (which promote nothing). A part's
// schema pass over same-shape rows allocates nothing a row
fn test_schema_pass_allocates_nothing_a_row_29() {
	$if cxstore_columnar ? {
		shape := fn (n int) []cx.Document {
			mut ds := []cx.Document{}
			for i in 0 .. n {
				ds << cx.parse("[row id='o-${i}' [customer 'c-${i % 9973}'] [total '${i % 1000}.${i % 100}'] [status 'paid'] [updated_at '2026-10-25T00:00:00Z'] [n ${i}] [x 1.5] [ok true]]") or {
					panic(err)
				}
			}
			return ds
		}
		small := shape(25)
		big := shape(2500)
		_ := store_columnar_schema_info_docs(small)
		a0 := gc_total_allocated()
		assert a0 > 0, 'the tests run under the collector (-gc e)'
		s := store_columnar_schema_info_docs(small)
		a1 := gc_total_allocated()
		b := store_columnar_schema_info_docs(big)
		a2 := gc_total_allocated()
		assert s.specs.map('${it.name}:${it.type_name}:${it.exact}') == b.specs.map('${it.name}:${it.type_name}:${it.exact}')
		assert b.specs.map('${it.name}:${it.type_name}:${it.exact}') == ['customer:string:true', 'n:int:true',
			'ok:bool:true', 'status:string:true', 'total:string:true', 'updated_at:string:true', 'x:float:false']
		per := (i64(a2 - a1) - i64(a1 - a0)) / (big.len - small.len)
		assert per < 16, 'the schema pass allocated ${per} B a row more for ${big.len} rows than for ${small.len} (want < 16 B a row)'
		// every scalar kind's token and nativeness are leaf_of's
		for txt in ['[r [a 1]]', '[r [a 1.5]]', '[r [a true]]', "[r [a 'x']]", '[r [a 1.50d]]',
			'[r [a 2026-10-25]]', '[r [a null]]', '[r [a 12345678901234567890123]]'] {
			d := cx.parse(txt) or { continue }
			leaf := d.elements[0].element().items[0].element().items[0]
			if leaf.is_scalar_node() {
				tok, nat := store_columnar_leaf_token(leaf.scalar_node())
				l := store_columnar_leaf_of(leaf.scalar_node())
				assert tok == l.token && nat == l.native, '${txt}: ${tok}/${nat} vs ${l.token}/${l.native}'
			}
		}
	}
}

// a row that changes shape (order, a missing or extra name, a non-column)
// still lands every value in its own column
fn test_shape_changes_keep_cells_in_their_columns_29() {
	$if cxstore_columnar ? {
		texts := ['[r [a 1] [b 2]]', '[r [b 3] [a 4]]', '[r [a 5] [z [q 1] [w 2] [e [f 1]]] [b 6]]',
			'[r [b 7]]', '[r [a 8] [b 9] [c 10]]', '[r [a 11] [b 12] [c 13]]']
		mut docs := []cx.Document{}
		for t in texts {
			docs << cx.parse(t) or { panic(err) }
		}
		info := store_columnar_schema_info_docs(docs)
		rows := docs // the fill reads a row where it lies (&rows[i])
		names := info.specs.map(it.name)
		assert names == ['a', 'b', 'c'], '${names}'
		at := store_columnar_field_index(info.specs)
		mut cells := []ColumnarCell{len: info.specs.len}
		mut pos := ColumnarRowPos{}
		want := [[i64(1), 2, -1], [i64(4), 3, -1], [i64(5), 6, -1], [i64(-1), 7, -1],
			[i64(8), 9, 10], [i64(11), 12, 13]]
		for i in 0 .. docs.len {
			store_columnar_cells_of(mut cells, &rows[i], at, mut pos)
			for k in 0 .. 3 {
				if want[i][k] < 0 {
					assert cells[k].kind == 0, 'row ${i} col ${names[k]} absent'
				} else {
					assert cells[k].kind == 2 && cells[k].val.int_value() == want[i][k], 'row ${i} col ${names[k]}'
				}
			}
		}
	}
}

// ── cx-platform-store#26: a put-docs batch's parts, written while its aliases stage ──
// A commit's part writer was its longest leg, and the caller waited for it
// once its own work was done (ColPartsOut wait 336 of put-docs' 4,194
// calling-thread samples, w26 2M on box-2, store 691c668). A large put-docs
// batch with aliases now starts the writer when its documents are staged,
// before its first alias (store_columnar_parts_early), and its commit takes
// the parts. The part is the one a commit writes itself, byte for byte; a
// batch whose release fails leaves no part file behind; a small batch, or one
// with no aliases, starts no writer.

fn pe26_row(i int) cx.Node {
	t := '[row id=\'${i}\' [customer \'c${i % 9973}\'] [total \'${(i * 37) % 100000}.${i % 100}\'] [status \'paid\']]'
	d := cx.parse(t) or { panic('parse ${t}') }
	return d.elements[0]
}

fn pe26_put(h cx.Node, from int, n int, aliases bool) cx.Node {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		docs << pe26_row(i)
		names << cx.mk_string('orders/${i}')
	}
	mut args := [h, store_seq(docs)]
	if aliases {
		args << cx.mk_map([sw_kv('aliases', store_seq(names))])
	}
	return store_stdlib_builtin_inner('store-put-docs', args) or { panic('put-docs') }
}

fn pe26_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('no handle') }
	return store_lookup(id) or { panic('no store') }
}

fn test_a_put_docs_batch_writes_its_part_while_its_aliases_stage_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_pe26_${os.getpid()}.parquet')
		ref := os.join_path(os.temp_dir(), 'cxcol_pe26r_${os.getpid()}.parquet')
		col_rm_table(path)
		col_rm_table(ref)
		defer {
			col_rm_table(path)
			col_rm_table(ref)
		}
		n := 2 * store_put_docs_prep_par_min
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !col_is_err(h), 'open: ${h}'
		mut ms := pe26_ms(h)
		// the reference: the same batches on a table whose commits write
		// their parts themselves
		hr := store_columnar_open('document+file://${ref}', ref, 'parquet', 'zstd', false, '')
		assert !col_is_err(hr), 'open: ${hr}'
		mut mr := pe26_ms(hr)
		mr.col.early_off = true
		// (a) a large batch with aliases: one writer started, its commit took
		// the part, and the part is the reference's, byte for byte
		assert !col_is_err(pe26_put(h, 0, n, true))
		assert !col_is_err(pe26_put(hr, 0, n, true))
		assert ms.col.early_started == 1
		assert ms.col.early_used == 1
		assert ms.col.early_th.len == 0
		assert mr.col.early_started == 0
		assert ms.col.parts.len == 1 && mr.col.parts.len == 1
		assert ms.col.parts[0].rows == n
		assert ms.col.parts[0].n == mr.col.parts[0].n
		assert ms.col.schemas == mr.col.schemas
		pa := os.read_bytes(store_columnar_part_path(ms, ms.col.parts[0].n)) or { panic('part') }
		pb := os.read_bytes(store_columnar_part_path(mr, mr.col.parts[0].n)) or { panic('part') }
		assert pa.len > 0 && pa == pb, 'the part written while the aliases staged is the commit\'s own'
		for i in [0, 1, n / 2, n - 1] {
			key := store_stdlib_builtin_inner('store-get-alias', [h, store_str('orders/${i}')]) or {
				panic('alias')
			}
			assert !col_is_err(key), 'alias orders/${i}: ${key}'
			txt := col_str(store_stdlib_builtin_inner('store-get-doc-text', [h, key]) or {
				panic('get')
			})
			assert txt.contains('c${i % 9973}'), 'row ${i}: ${txt}'
		}
		// (b) a batch whose release fails before its commit: the writer is
		// joined, its file goes, and the table is as it was
		next0 := ms.col.next
		ms.fail_flush_once = true
		r := pe26_put(h, n, n, true)
		assert col_is_err(r), 'the injected flush failure refuses the batch: ${r}'
		assert ms.col.early_started == 2
		assert ms.col.early_used == 1
		assert ms.col.early_th.len == 0
		assert ms.col.parts.len == 1
		assert !os.exists(store_columnar_part_path(ms, next0)), 'the refused batch left its part file'
		// (c) the same batch again commits, through a writer of its own
		assert !col_is_err(pe26_put(h, n, n, true))
		assert ms.col.early_started == 3
		assert ms.col.early_used == 2
		assert ms.col.parts.len == 2
		assert ms.col.parts[1].rows == n
		// (d) a small batch, and a large one with no aliases, start no writer
		assert !col_is_err(pe26_put(h, 2 * n, 16, true))
		assert !col_is_err(pe26_put(h, 3 * n, n, false))
		assert ms.col.early_started == 3
		assert ms.col.parts.len == 4
		_ := store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
		_ := store_stdlib_builtin_inner('store-close', [hr]) or { panic('close') }
		// (e) every row reads after a reopen
		h2 := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', true, '')
		assert !col_is_err(h2), 'reopen: ${h2}'
		for i in [0, n - 1, n, 2 * n - 1, 2 * n + 15] {
			key := store_stdlib_builtin_inner('store-get-alias', [h2, store_str('orders/${i}')]) or {
				panic('alias')
			}
			assert !col_is_err(key), 'alias orders/${i}: ${key}'
		}
		_ := store_stdlib_builtin_inner('store-close', [h2]) or { panic('close') }
	}
}

fn C.setrlimit(resource i32, rlp voidptr) i32

// https://github.com/cx-home/cx-platform-store/issues/220: a journal append on a local columnar
// table whose delta-log write fails is held (CXER1116, seq=, held=true), and its records reach
// the table with the next commit: a later append's delta write (`short`: the failed write was cut
// off 40 bytes in, and the log's writer cuts that part back), or a put-docs batch's part.
fn test_a_held_append_lands_with_the_next_delta_write_or_batch_220() {
	$if cxstore_columnar ? {
		code.caps_set_all()
		for arm in ['short', 'batch'] {
			root := os.join_path(os.temp_dir(), 'cxcol_held220_${arm}_${os.getpid()}')
			os.rmdir_all(root) or {}
			os.mkdir_all('${root}/a') or { panic(err) }
			url := 'document+file://${root}/a/t.parquet?encoding=parquet'
			j := held220_open(url)
			for i in 1 .. 6 {
				r := held220_append(j, i)
				assert !col_is_err(r), '${arm} append ${i}: ${code.render_canonical(r)}'
			}
			jj, _, _ := jrn_get_open(j)
			mut ms := store_lookup(jj.store_id) or { panic('store') }
			assert store_columnar_is_local(ms), ms.backend
			delta := store_col_root(ms) + store_columnar_delta_suffix
			s5 := os.file_size(delta)
			assert s5 > 0, 'no delta log at ${delta}'
			os.signal_ignore(.xfsz)
			mut rl := [2]u64{}
			assert C.getrlimit(i32(C.RLIMIT_FSIZE), voidptr(&rl[0])) == 0
			was := rl[0]
			rl[0] = s5 + 40
			assert C.setrlimit(i32(C.RLIMIT_FSIZE), voidptr(&rl[0])) == 0
			r6 := held220_append(j, 6)
			s6 := os.file_size(delta)
			rl[0] = was
			assert C.setrlimit(i32(C.RLIMIT_FSIZE), voidptr(&rl[0])) == 0
			t6 := code.render_canonical(r6)
			assert t6.contains('CXER1116') && t6.contains('seq=6') && t6.contains('held=true'), '${arm}: ${t6}'
			mut want := 7
			if arm == 'short' {
				r7 := held220_append(j, 7)
				assert !col_is_err(r7), 'the seventh: ${code.render_canonical(r7)}'
			} else {
				want = 6
				docs := store_seq([cx.parse('[keep [x 1]]') or { panic('parse') }.elements[0],
					cx.parse('[keep [x 2]]') or { panic('parse') }.elements[0]])
				p := store_stdlib_builtin('store-put-docs', [
					jrn_store_handle(jj.store_id), docs]) or { panic('put-docs') }
				assert !col_is_err(p), 'the batch: ${code.render_canonical(p)}'
			}
			// the table as a crash here would leave it
			os.cp_all('${root}/a', '${root}/c', true) or { panic(err) }
			v := held220_verify('document+file://${root}/c/t.parquet?encoding=parquet')
			rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
			w := held220_verify(url)
			eprintln('CF220 columnar ${arm}: delta ${s5} B, after the failed sixth ${s6} B | copy ${v} | closed ${w}')
			assert !col_is_err(rc), 'the close: ${code.render_canonical(rc)}'
			assert v.contains('valid=true') && v.contains('checked-to=${want}'), '${arm}, the copy: ${v}'
			assert w.contains('valid=true') && w.contains('checked-to=${want}'), '${arm}, reopen: ${w}'
			os.rmdir_all(root) or {}
		}
	}
}

fn held220_open(url string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t17'),
		cx.mk_map([]cx.MapEntry{})]) or { panic('open ${url}') }
	assert !col_is_err(j), 'open ${url}: ${code.render_canonical(j)}'
	return j
}

fn held220_append(j cx.Node, i int) cx.Node {
	ev := (cx.parse('[delta [id "a-${i}"] [amount ${i}]]') or { panic('parse') }).elements[0]
	return journal_stdlib_builtin('journal-append', [j, ev,
		cx.mk_map([cx.mk_entry('actor', cx.mk_string('s')), cx.mk_entry('authority', cx.mk_string('b'))])]) or {
		panic('append ${i}')
	}
}

fn held220_verify(url string) string {
	j := held220_open(url)
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([]cx.MapEntry{})]) or {
		panic('verify')
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return code.render_canonical(r)
}
