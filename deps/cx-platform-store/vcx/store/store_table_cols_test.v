module store

import arrow
import code { caps_set_all, render_canonical }
import cx
import os
import crypto.sha256

// store_table_cols_test.v — a table document's columns beside its text (store.md §11.1, owner
// decision 100 (a), cx-core-data#83 row 5; the column object is columnar.md §4.8's). Written from
// the section: a document whose value holds a shaped record list stores one column object and its
// digest at put on mem://, the pack substrate and the flat document model; its key is unchanged;
// get-doc answers its value with the lists mapped from their columns (read in place); a corrupt
// or missing column object or a corrupt digest refuses CXER1120 naming the key while the text
// still reads; verify checks both; delete removes the columns; a document with no list the column
// form takes stores none; an encrypted store keeps none; two handles on one root share them.
// The column digest is taken in pieces (store.md §11.1 "The digest in pieces"): 1 MiB pieces, each
// its own sha2-256, the digest over the file length, the piece size and the pieces' digests; a P
// line names it, a K line (the form written before) one pass over the whole file.

fn tc_list(rows int, seed int) &cx.ShapedRecordList {
	sh := cx.mk_map_shape_strings(['id', 'x', 'name', 'ok']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for i in 0 .. rows {
		x := if i % 7 == 3 { cx.mk_null() } else { cx.mk_float(f64(i * seed) * 0.5) }
		nm := if i % 11 == 5 { cx.mk_null() } else { cx.mk_string('n${(i * seed) % 13}') }
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i) * 1000003 - i64(seed)), x, nm,
			cx.mk_bool(i % 3 == 0)]))
	}
	return b.finish()
}

fn tc_doc(rows int, seed int) cx.Node {
	return cx.mk_map([
		cx.mk_entry('rows', cx.mk_shaped_record_list('__cx_seq__', tc_list(rows, seed))),
		cx.mk_entry('n', cx.mk_int(i64(seed))),
	])
}

fn tc_attr(n cx.Node, name string) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == name {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

fn tc_code(n cx.Node) string {
	if n.is_element() && n.element().name == 'err' {
		return tc_attr(n, 'code')
	}
	return ''
}

fn tc_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} answered none') }
}

fn tc_str(n cx.Node) string {
	return if n.is_scalar_node() { cx.scalar_value_str_public(n.scalar_node().value) } else { '' }
}

fn tc_open(url string, auth map[string]string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, auth)
	assert tc_code(h) == '', 'open ${url}: ${tc_attr(h, 'message')}'
	return h
}

fn tc_ms(h cx.Node) &MemStore {
	ms, _, ok := store_get_open(h)
	assert ok
	return ms
}

// tc_want is the canonical form of the value a document's text parses to — what get-doc
// answered before columns (store.md §11.1: the value read is that value).
fn tc_want(v cx.Node) string {
	return tc_canon(store_tc_parse(render_canonical(v)) or { panic(err) })
}

fn tc_canon(n cx.Node) string {
	return cx.cx_node_canonical(n) or { panic(err) }
}

// tc_rows_in_place asserts the value's `rows` is a shaped record list whose columns are read in
// place from the column object (no list parsed from text).
fn tc_rows_in_place(v cx.Node, what string) {
	mut found := false
	for i in 0 .. v.map_len() {
		e := v.map_entry_at(i)
		if l := e.value.shaped_record_list() {
			found = true
			for ch in l.chunks {
				for j in 0 .. ch.col_count() {
					assert ch.col(j).is_foreign(), '${what}: a column of rows was not read from the column object'
				}
			}
		}
	}
	assert found, '${what}: rows did not come back as a shaped record list'
}

struct TcKind {
	name string
	url  string
	auth map[string]string
	disk bool
}

fn tc_kinds(base string) []TcKind {
	return [
		TcKind{
			name: 'mem'
			url:  'mem://tc-${os.getpid()}-${base.len}'
		},
		TcKind{
			name: 'pack'
			url:  'file://${base}/pack'
			disk: true
		},
		TcKind{
			name: 'flat'
			url:  'file://${base}/flat'
			auth: {
				'model': 'document'
			}
			disk: true
		},
	]
}

fn test_a_table_document_reads_its_lists_through_its_columns() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc1_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(3000, 1)
	want := tc_want(v)
	addr := cx.cx_text_hash(render_canonical(v)) or { panic(err) }
	for k in tc_kinds(base) {
		h := tc_open(k.url, k.auth)
		pr := tc_call('store-put-doc', [h, v])
		assert tc_code(pr) == '', '${k.name} put: ${tc_attr(pr, 'message')}'
		key := tc_str(pr)
		assert key == addr, '${k.name}: the address changed (${key} vs ${addr})'
		mut ms := tc_ms(h)
		assert store_tc_digest(mut ms, key) != none, '${k.name}: no columns were stored'
		got := tc_call('store-get-doc', [h, store_str(key)])
		assert tc_code(got) == '', '${k.name}: ${tc_attr(got, 'message')}'
		assert tc_canon(got) == want, '${k.name}: the value read is not the value put'
		tc_rows_in_place(got, k.name)
		// the text stays the anchor: get-doc-text answers it, and it hashes to the key
		txt := tc_str(tc_call('store-get-doc-text', [h, store_str(key)]))
		assert (cx.cx_text_hash(txt) or { '' }) == key, '${k.name}: get-doc-text'
		tc_call('store-close', [h])
		if k.disk {
			h2 := tc_open(k.url, k.auth)
			got2 := tc_call('store-get-doc', [h2, store_str(key)])
			assert tc_code(got2) == '', '${k.name} reopened: ${tc_attr(got2, 'message')}'
			assert tc_canon(got2) == want, '${k.name} reopened: the value read is not the value put'
			tc_rows_in_place(got2, '${k.name} reopened')
			tc_call('store-close', [h2])
		}
	}
}

fn test_a_document_without_a_taken_list_stores_no_columns() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc2_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cx.mk_map([cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_string('x'))])
	for k in tc_kinds(base) {
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, plain]))
		mut ms := tc_ms(h)
		assert store_tc_digest(mut ms, key) == none, '${k.name}: columns stored for a document with no list'
		got := tc_call('store-get-doc', [h, store_str(key)])
		assert tc_canon(got) == tc_want(plain), k.name
		if k.disk {
			assert !os.exists(os.join_path(ms.root, '.cxstore-cols')), '${k.name}: a column directory for no columns'
		}
		tc_call('store-close', [h])
	}
}

fn tc_obj_file(root string) string {
	for f in os.ls(os.join_path(root, '.cxstore-cols')) or { []string{} } {
		if f.ends_with('.cxcol') {
			return os.join_path(root, '.cxstore-cols', f)
		}
	}
	return ''
}

fn test_a_corrupt_or_missing_column_object_or_digest_refuses_and_the_text_still_reads() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc3_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(500, 3)
	for k in tc_kinds(base) {
		if !k.disk {
			continue
		}
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, v]))
		root := tc_ms(h).root
		tc_call('store-close', [h])
		obj := tc_obj_file(root)
		assert obj != '', '${k.name}: no column file'
		good := os.read_bytes(obj) or { panic(err) }
		log := os.join_path(root, '.cxstore-cols', 'digests')
		good_log := os.read_file(log) or { panic(err) }
		mut cases := map[string]fn (){}
		cases['a flipped byte in the column object'] = fn [obj, good] () {
			mut b := good.clone()
			mid := b.len / 2
			b[mid] = b[mid] ^ u8(0x5a)
			os.write_file_array(obj, b) or { panic(err) }
		}
		cases['a missing column object'] = fn [obj] () {
			os.rm(obj) or { panic(err) }
		}
		cases['a corrupt recorded digest'] = fn [log, good_log] () {
			i := good_log.last_index(' ') or { panic('log') }
			c := if good_log[i + 10] == `0` { '1' } else { '0' }
			os.write_file(log, good_log[..i + 10] + c + good_log[i + 11..]) or { panic(err) }
		}
		cases['an unknown digest algorithm'] = fn [log, good_log] () {
			line := good_log.trim_right('\n')
			os.write_file(log, line.all_before_last(' ') + ' sha3-999:' + line.all_after_last(':') + '\n') or { panic(err) }
		}
		for what, damage in cases {
			damage()
			h2 := tc_open(k.url, k.auth)
			got := tc_call('store-get-doc', [h2, store_str(key)])
			assert tc_code(got) == 'cx-err:CXER1120', '${k.name}, ${what}: ${tc_canon(got)#[..120]}'
			assert tc_attr(got, 'message').contains(key), '${k.name}, ${what}: the refusal does not name the key'
			txt := tc_str(tc_call('store-get-doc-text', [h2, store_str(key)]))
			assert (cx.cx_text_hash(txt) or { '' }) == key, '${k.name}, ${what}: the text no longer reads'
			if k.name == 'pack' {
				vr := tc_call('store-verify', [h2])
				assert tc_code(vr) == 'cx-err:CXER1120', '${k.name}, ${what}: verify passed'
				assert tc_attr(vr, 'message').contains(key), '${k.name}, ${what}: verify does not name the key'
			}
			tc_call('store-close', [h2])
			os.write_file_array(obj, good) or { panic(err) }
			os.write_file(log, good_log) or { panic(err) }
		}
		h3 := tc_open(k.url, k.auth)
		got := tc_call('store-get-doc', [h3, store_str(key)])
		assert tc_canon(got) == tc_want(v), '${k.name}: restored'
		if k.name == 'pack' {
			vr := tc_call('store-verify', [h3])
			assert tc_code(vr) == '', '${k.name}: verify of an intact store: ${tc_attr(vr, 'message')}'
		}
		tc_call('store-close', [h3])
	}
}

fn test_delete_removes_the_columns_and_an_old_version_reads_through_its_own() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc4_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v1 := tc_doc(200, 5)
	v2 := tc_doc(300, 7)
	for k in tc_kinds(base) {
		h := tc_open(k.url, k.auth)
		k1 := tc_str(tc_call('store-put-doc', [h, v1]))
		tc_call('store-set-alias', [h, store_str('t'), store_str(k1)])
		k2 := tc_str(tc_call('store-put-doc', [h, v2]))
		tc_call('store-set-alias', [h, store_str('t'), store_str(k2)])
		// the old version reads through its own columns
		old := tc_call('store-get-doc', [h, store_str(k1)])
		assert tc_canon(old) == tc_want(v1), '${k.name}: old version'
		tc_rows_in_place(old, '${k.name} old version')
		mut ms := tc_ms(h)
		obj1 := if k.disk { store_tc_obj_path(ms, store_tc_digest(mut ms, k1) or { '' }) } else { '' }
		assert tc_str(tc_call('store-delete-doc', [h, store_str(k1)])) == 'true'
		assert store_tc_digest(mut ms, k1) == none, '${k.name}: the digest outlived its document'
		if k.disk {
			assert !os.exists(obj1), '${k.name}: the column object outlived its document'
		}
		assert store_tc_digest(mut ms, k2) != none, '${k.name}: the other document lost its columns'
		tc_call('store-close', [h])
		if k.disk {
			h2 := tc_open(k.url, k.auth)
			mut ms2 := tc_ms(h2)
			assert store_tc_digest(mut ms2, k1) == none, '${k.name} reopened: the removal did not persist'
			tc_rows_in_place(tc_call('store-get-doc', [h2, store_str(k2)]), '${k.name} reopened')
			tc_call('store-close', [h2])
		}
	}
}

fn test_two_handles_on_one_root_share_the_columns() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc5_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(400, 9)
	ha := tc_open('file://${base}/pack', map[string]string{})
	hb := tc_open('file://${base}/pack', map[string]string{})
	key := tc_str(tc_call('store-put-doc', [ha, v]))
	got := tc_call('store-get-doc', [hb, store_str(key)])
	assert tc_canon(got) == tc_want(v)
	tc_rows_in_place(got, 'the second handle')
	tc_call('store-close', [ha])
	tc_call('store-close', [hb])
}

fn test_an_encrypted_store_keeps_no_columns() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc6_${os.getpid()}')
	os.rmdir_all(base) or {}
	os.setenv('CX_STORE_KEK_tc6', '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
		true)
	defer {
		os.rmdir_all(base) or {}
		os.unsetenv('CX_STORE_KEK_tc6')
	}
	v := tc_doc(100, 11)
	h := tc_open('file://${base}/enc', {
		'encrypt-key-id': 'tc6'
	})
	pr := tc_call('store-put-doc', [h, v])
	assert tc_code(pr) == '', 'encrypted put: ${tc_attr(pr, 'message')}'
	key := tc_str(pr)
	mut ms := tc_ms(h)
	assert store_tc_digest(mut ms, key) == none, 'columns stored in plaintext beside an encrypted store'
	assert !os.exists(os.join_path(ms.root, '.cxstore-cols'))
	eg := tc_call('store-get-doc', [h, store_str(key)])
	assert tc_code(eg) == '' && (cx.cx_text_hash(render_canonical(eg)) or { '' }) == key, 'encrypted read'
	tc_call('store-close', [h])
}

fn tc_u64(b []u8) u64 {
	mut n := u64(0)
	for i in 0 .. 8 {
		n |= u64(b[i]) << (8 * i)
	}
	return n
}

// store.md §11.1 "Where the columns live" + columnar.md §4.8 "The text outside the lists": on the
// pack substrate the column file carries the document's outside text (its length's top bit set),
// not the whole text, so the read's digest runs over the columns and a few bytes of text; on the
// flat document model it carries no text; a file in the whole-text form (top bit clear, written
// before the rule) still reads, through its columns, and verifies.
fn test_the_column_file_holds_the_text_outside_its_lists_and_a_whole_text_file_still_reads() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc7_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(2000, 13)
	text := render_canonical(v)
	for k in tc_kinds(base) {
		if !k.disk {
			continue
		}
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, v]))
		root := tc_ms(h).root
		tc_call('store-close', [h])
		path := tc_obj_file(root)
		assert path != '', '${k.name}: no column file'
		file := os.read_bytes(path) or { panic(err) }
		n := tc_u64(file)
		if k.name == 'flat' {
			assert n == 0, 'flat: the column file carries text (${n})'
			continue
		}
		assert n >> 63 == 1, 'pack: the column file is not in the outside-text form'
		tl := int(n & ~(u64(1) << 63))
		obj := file[8 + tl..].clone()
		want_out := arrow.table_doc_outside(text, obj) or { panic(err) }
		assert file[8..8 + tl].bytestr() == want_out, 'pack: the text the file carries is not the outside text'
		assert tl * 50 < text.len, 'pack: the file carries ${tl} bytes of a ${text.len}-byte text'
		// a file in the whole-text form, as written before the rule, still reads and verifies
		mut old := []u8{cap: 8 + text.len + obj.len}
		for i in 0 .. 8 {
			old << u8(u64(text.len) >> (8 * i))
		}
		old << text.bytes()
		old << obj
		h2 := tc_open(k.url, k.auth)
		mut ms := tc_ms(h2)
		// written before the digest in pieces: a K line, one pass over the whole file (store.md §11.1)
		digest := 'sha2-256:' + sha256.sum256(old).hex()
		os.write_file_array(store_tc_obj_path(ms, digest), old) or { panic(err) }
		mut lf := os.open_append(os.join_path(root, '.cxstore-cols', 'digests')) or { panic(err) }
		lf.write_string('K ${key} ${digest}\n') or { panic(err) }
		lf.close()
		tc_call('store-close', [h2])
		h3 := tc_open(k.url, k.auth)
		mut ms3 := tc_ms(h3)
		assert (store_tc_digest(mut ms3, key) or { '' }) == digest, 'pack: the whole-text file is not the recorded one'
		got := tc_call('store-get-doc', [h3, store_str(key)])
		assert tc_code(got) == '', 'pack, whole-text file: ${tc_attr(got, 'message')}'
		assert tc_canon(got) == tc_want(v), 'pack, whole-text file: the value read is not the value put'
		tc_rows_in_place(got, 'pack, whole-text file')
		vr := tc_call('store-verify', [h3])
		assert tc_code(vr) == '', 'pack, whole-text file: verify: ${tc_attr(vr, 'message')}'
		tc_call('store-close', [h3])
	}
}

// store.md §11.1 "The read": the value answered holds nothing of the column file — a later change
// or removal of the file never changes a value already read (the read may map the file).
fn test_a_value_read_through_its_columns_holds_nothing_of_the_column_file() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc7_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(4000, 11)
	want := tc_want(v)
	for k in tc_kinds(base) {
		if !k.disk {
			continue
		}
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, v]))
		root := tc_ms(h).root
		tc_call('store-close', [h])
		obj := tc_obj_file(root)
		assert obj != '', '${k.name}: no column file'
		good := os.read_bytes(obj) or { panic(err) }
		h2 := tc_open(k.url, k.auth)
		got := tc_call('store-get-doc', [h2, store_str(key)])
		assert tc_code(got) == '', '${k.name}: ${tc_attr(got, 'message')}'
		tc_rows_in_place(got, k.name)
		// overwrite the file's bytes in place (its pages change under any mapping of it), then
		// remove it: the value already read reads the same
		mut f := os.open_file(obj, 'r+') or { panic(err) }
		f.write([]u8{len: good.len, init: u8(0xa5)}) or { panic(err) }
		f.close()
		assert tc_canon(got) == want, '${k.name}: the value read changed with its column file'
		os.rm(obj) or { panic(err) }
		assert tc_canon(got) == want, '${k.name}: the value read changed when its column file went'
		tc_call('store-close', [h2])
		// and the damaged file still refuses on the next read
		os.write_file_array(obj, []u8{len: good.len, init: u8(0xa5)}) or { panic(err) }
		hb := tc_open(k.url, k.auth)
		bad := tc_call('store-get-doc', [hb, store_str(key)])
		tc_call('store-close', [hb])
		assert tc_code(bad) == 'cx-err:CXER1120', '${k.name}: a damaged column file read'
		os.write_file_array(obj, []u8{}) or { panic(err) }
		he := tc_open(k.url, k.auth)
		empty := tc_call('store-get-doc', [he, store_str(key)])
		tc_call('store-close', [he])
		assert tc_code(empty) == 'cx-err:CXER1120', '${k.name}: an empty column file read'
		assert tc_attr(empty, 'message').contains(key), '${k.name}: the refusal does not name the key'
		os.write_file_array(obj, good) or { panic(err) }
		h3 := tc_open(k.url, k.auth)
		again := tc_call('store-get-doc', [h3, store_str(key)])
		assert tc_canon(again) == want, '${k.name}: restored'
		tc_call('store-close', [h3])
	}
}

// tc_pieces_digest is store.md §11.1 "The digest in pieces", computed here from the section's text:
// the file cut into 1,048,576-byte pieces (the last holds what is left; an empty file is one empty
// piece), each piece's sha2-256, and the sha2-256 of the file's length and the piece size (u64,
// little-endian) followed by the pieces' 32-byte digests in file order.
fn tc_pieces_digest(b []u8) string {
	piece := 1048576
	mut h := []u8{}
	for v in [u64(b.len), u64(piece)] {
		for i in 0 .. 8 {
			h << u8(v >> (8 * i))
		}
	}
	mut i := 0
	for {
		end := if i + piece < b.len { i + piece } else { b.len }
		h << sha256.sum256(b[i..end])
		i = end
		if i >= b.len {
			break
		}
	}
	return 'sha2-256:' + sha256.sum256(h).hex()
}

// tc_wide_doc is a table document whose column file runs past three pieces at few rows: each row
// an id and a 64-byte text.
fn tc_wide_doc(rows int) cx.Node {
	sh := cx.mk_map_shape_strings(['id', 'note']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for i in 0 .. rows {
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i) * 7919), cx.mk_string('${i:08}'.repeat(8))]))
	}
	return cx.mk_map([
		cx.mk_entry('rows', cx.mk_shaped_record_list('__cx_seq__', b.finish())),
	])
}

fn test_the_column_digest_is_taken_in_pieces_and_a_whole_file_digest_still_reads() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc8_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	// an empty file is one empty piece; a file of exactly one piece is one piece, not two
	assert tc_pieces_digest([]u8{}) != tc_pieces_digest([u8(0)])
	v := tc_wide_doc(40000)
	want := tc_want(v)
	for k in tc_kinds(base) {
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, v]))
		if !k.disk {
			mut ms := tc_ms(h)
			d := store_tc_digest(mut ms, key) or { panic('${k.name}: no columns were stored') }
			file := ms.tc_mem[d] or { panic('${k.name}: no column file') }
			assert file.len > 2 * 1048576, '${k.name}: the column file is ${file.len} bytes, under three pieces'
			assert d == tc_pieces_digest(file), '${k.name}: the column digest is not the digest in pieces'
			got := tc_call('store-get-doc', [h, store_str(key)])
			assert tc_canon(got) == want, '${k.name}: the value read'
			tc_call('store-close', [h])
			continue
		}
		root := tc_ms(h).root
		tc_call('store-close', [h])
		obj := tc_obj_file(root)
		assert obj != '', '${k.name}: no column file'
		good := os.read_bytes(obj) or { panic(err) }
		assert good.len > 2 * 1048576, '${k.name}: the column file is ${good.len} bytes, under three pieces'
		log := os.join_path(root, '.cxstore-cols', 'digests')
		good_log := os.read_file(log) or { panic(err) }
		pd := tc_pieces_digest(good)
		wd := 'sha2-256:' + sha256.sum256(good).hex()
		assert good_log == 'P ${key} ${pd}\n', '${k.name}: the log line is ${good_log.trim_space()}, want P ${key} ${pd}'
		assert os.file_name(obj) == pd.all_after(':') + '.cxcol', '${k.name}: the file is not named by its digest'
		wobj := os.join_path(os.dir(obj), wd.all_after(':') + '.cxcol')
		// a byte changed in the first, a middle or the last piece refuses
		for at in [7, good.len / 2, good.len - 3] {
			mut b := good.clone()
			b[at] = b[at] ^ u8(0x21)
			os.write_file_array(obj, b) or { panic(err) }
			h2 := tc_open(k.url, k.auth)
			got := tc_call('store-get-doc', [h2, store_str(key)])
			assert tc_code(got) == 'cx-err:CXER1120', '${k.name}, byte ${at} changed: ${tc_canon(got)#[..120]}'
			assert tc_attr(got, 'message').contains(key), '${k.name}, byte ${at}: the refusal does not name the key'
			tc_call('store-close', [h2])
		}
		os.write_file_array(obj, good) or { panic(err) }
		// a K line (the form written before) names one pass over the whole file and still reads
		os.mv(obj, wobj) or { panic(err) }
		os.write_file(log, 'K ${key} ${wd}\n') or { panic(err) }
		h3 := tc_open(k.url, k.auth)
		got3 := tc_call('store-get-doc', [h3, store_str(key)])
		assert tc_canon(got3) == want, '${k.name}: a whole-file digest on a K line: ${tc_canon(got3)#[..120]}'
		tc_rows_in_place(got3, '${k.name}, K line')
		tc_call('store-close', [h3])
		// the line kind decides the form: a P line naming the whole-file digest refuses, and a K
		// line naming the digest in pieces refuses
		os.write_file(log, 'P ${key} ${wd}\n') or { panic(err) }
		h4 := tc_open(k.url, k.auth)
		got4 := tc_call('store-get-doc', [h4, store_str(key)])
		assert tc_code(got4) == 'cx-err:CXER1120', '${k.name}: a P line over the whole-file digest read'
		tc_call('store-close', [h4])
		os.mv(wobj, obj) or { panic(err) }
		os.write_file(log, 'K ${key} ${pd}\n') or { panic(err) }
		h5 := tc_open(k.url, k.auth)
		got5 := tc_call('store-get-doc', [h5, store_str(key)])
		assert tc_code(got5) == 'cx-err:CXER1120', '${k.name}: a K line over the digest in pieces read'
		tc_call('store-close', [h5])
		os.write_file(log, good_log) or { panic(err) }
		h6 := tc_open(k.url, k.auth)
		got6 := tc_call('store-get-doc', [h6, store_str(key)])
		assert tc_canon(got6) == want, '${k.name}: restored'
		tc_rows_in_place(got6, '${k.name}, restored')
		if k.name == 'pack' {
			vr := tc_call('store-verify', [h6])
			assert tc_code(vr) == '', '${k.name}: verify of an intact store: ${tc_attr(vr, 'message')}'
		}
		tc_call('store-close', [h6])
	}
}

// area A3 (cx-platform-store#126, #111's class): a table document's columns are kept BY KEY. A
// refs-set that replaces the key's root with another document's (store_ref_advance_local, the
// live funnel) must drop them: get-doc of the key then answers what a store with no columns
// answers on the same refs — the key is the table document's address and its root holds
// another document, so the read refuses E_STORE_INTEGRITY_MISMATCH (it never answers the old
// document from its columns) — live, and after a reopen. A read view swapped in
// (store_swap_read_view, a head-fresh reopen) brings the view's own column digests.
fn tc_root_of(h cx.Node, key string) []u8 {
	mut ms := tc_ms(h)
	store_lock_enter(mut ms)
	r := (store_root(ms, key) or { panic('no root of ${key}') }).clone()
	store_lock_exit(mut ms)
	return r
}

fn tc_get(h cx.Node, key string) string {
	got := tc_call('store-get-doc', [h, store_str(key)])
	if tc_code(got) != '' {
		return 'ERR ${tc_attr(got, 'message')}'
	}
	return tc_canon(got)
}

fn test_a_replaced_root_drops_the_key_columns() {
	base := os.join_path(os.temp_dir(), 'cx_store_tc_rep_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	v := tc_doc(300, 7)
	plain := cx.mk_map([cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_string('replaced'))])
	for k in tc_kinds(base) {
		if k.name == 'flat' {
			continue // the document model keeps no object roots: no refs-set replaces one
		}
		h := tc_open(k.url, k.auth)
		key := tc_str(tc_call('store-put-doc', [h, v]))
		mut ms := tc_ms(h)
		assert store_tc_digest(mut ms, key) != none, '${k.name}: precondition: columns stored'
		assert tc_get(h, key) == tc_want(v), '${k.name}: precondition: the table document reads'
		// another document's root, then the key advanced to it (as a remote refs-set does)
		pk := tc_str(tc_call('store-put-doc', [h, plain]))
		store_ref_advance_local(mut ms, key, tc_root_of(h, pk))
		got := tc_get(h, key)
		ok := got.starts_with('ERR E_STORE_INTEGRITY_MISMATCH')
		println('TC-REPLACE ${k.name} live: ${if ok { 'EQUAL' } else { 'UNEQUAL: ' + got#[..160] }}')
		assert ok, '${k.name}: a replaced root: get-doc answers the old table document (${got#[..160]})'
		store_persist(mut ms) or { panic('persist: ${err.msg()}') }
		tc_call('store-close', [h])
		if k.disk {
			h2 := tc_open(k.url, k.auth)
			again := tc_get(h2, key)
			ok2 := again.starts_with('ERR E_STORE_INTEGRITY_MISMATCH')
			println('TC-REPLACE ${k.name} reopened: ${if ok2 { 'EQUAL' } else { 'UNEQUAL: ' + again#[..160] }}')
			assert ok2, '${k.name}: a replaced root, reopened: get-doc answers ${again#[..160]}'
			tc_call('store-close', [h2])
		}
	}
	// the view swap: a kept handle that read the table document at the key, then a view where
	// the key holds the plain document's root
	h := tc_open('file://${base}/kept', map[string]string{})
	key := tc_str(tc_call('store-put-doc', [h, v]))
	assert tc_get(h, key) == tc_want(v), 'swap: precondition'
	nv := tc_open('file://${base}/view', map[string]string{})
	tc_call('store-put-doc', [nv, v])
	pk := tc_str(tc_call('store-put-doc', [nv, plain]))
	tc_call('store-put-doc', [h, plain])
	mut nms := tc_ms(nv)
	store_ref_advance_local(mut nms, key, tc_root_of(nv, pk))
	mut ms := tc_ms(h)
	store_lock_enter(mut ms)
	store_swap_read_view(mut ms, mut nms)
	store_lock_exit(mut ms)
	got := tc_get(h, key)
	ok := got.starts_with('ERR E_STORE_INTEGRITY_MISMATCH')
	println('TC-REPLACE view swap: ${if ok { 'EQUAL' } else { 'UNEQUAL: ' + got#[..160] }}')
	assert ok, 'a view swap: get-doc answers ${got#[..160]}'
	// the key's own document again (the view's put of the table document at its own root)
	pk2 := tc_str(tc_call('store-put-doc', [h, plain]))
	assert tc_get(h, pk2) == tc_want(plain), 'a view swap: the plain document reads at its own key'
}
