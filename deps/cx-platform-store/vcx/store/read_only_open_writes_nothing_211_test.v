module store

// https://github.com/cx-home/cx-platform-store/issues/211 done-when 2: a read-only
// open, its reads and its close change no file of the store, whatever a live
// writer or a kill left in it. Each state below is made by a writer through the
// real open path; every file is recorded (bytes, inode, modification time: a
// rewrite with the same bytes counts) before a read-only handle opens, reads
// every document and alias and closes, and compared after. The states with a
// partial record at the end of the active log were red before the fix.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const row_kek = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'

fn row_root(tag string) string {
	r := os.join_path(os.temp_dir(), 'cx_row211_${tag}_${os.getpid()}')
	os.rmdir_all(r) or {}
	return r
}

fn row_open(url string, read_only bool, key string) cx.Node {
	caps_set_all()
	mut auth := map[string]string{}
	if key != '' {
		auth['encrypt-key-id'] = key
	}
	h := store_open_impl(url, '', '', read_only, true, auth)
	assert !is_err_value(h), 'open ${url} read-only=${read_only}: ${render_canonical(h)}'
	return h
}

fn row_call(name string, args []cx.Node) cx.Node {
	r := store_stdlib_builtin_inner(name, args) or { panic('${name} answered none') }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return r
}

fn row_put(h cx.Node, from int, n int) []string {
	mut hs := []string{}
	for i in from .. from + n {
		doc := cx.parse('[rec [id ${i}] [v "value ${i}"]]') or { panic('parse') }
		p := row_call('store-put-doc', [h, doc.elements[0]])
		hx := p.scalar_node().value.string_value()
		row_call('store-set-alias', [h, cx.mk_string('name-${i}'), cx.mk_string(hx)])
		hs << hx
	}
	return hs
}

// row_files — every file and directory under the root: path -> size, inode, mtime, bytes
fn row_files(root string) map[string]string {
	mut m := map[string]string{}
	mut todo := [root]
	for todo.len > 0 {
		d := todo.pop()
		for e in os.ls(d) or { []string{} } {
			p := os.join_path(d, e)
			if os.is_dir(p) {
				m[p[root.len..]] = 'dir'
				todo << p
				continue
			}
			st := os.stat(p) or { panic(err) }
			b := os.read_bytes(p) or { panic(err) }
			m[p[root.len..]] = '${b.len} bytes, inode ${st.inode}, mtime ${st.mtime}, ${cx.cx_text_hash(b.hex()) or {
				panic(err)
			}}'
		}
	}
	return m
}

// row_tail — the head of an append in progress at the end of `path`: a 32-byte
// key and a 4,096-byte body announced, 100 bytes there
fn row_tail(path string) {
	assert os.exists(path), '${path} is not there: the state was not made'
	mut b := os.read_bytes(path) or { panic(err) }
	b << [u8(0), 0, 0, 32, 0, 0, 16, 0]
	b << []u8{len: 92, init: 0x41}
	os.write_file_array(path, b) or { panic(err) }
}

fn row_same(what string, before map[string]string, after map[string]string) {
	for p, b in before {
		assert p in after, '${what}: the read-only open removed ${p}'
		assert after[p] == b, '${what}: the read-only open changed ${p}: ${b} -> ${after[p]}'
	}
	for p, _ in after {
		assert p in before, '${what}: the read-only open made ${p}'
	}
}

// row_read_only — the read: a read-only handle opens beside whatever is there,
// answers every document and alias, and closes; no file of the store changed
fn row_read_only(what string, url string, root string, key string, hs []string) {
	before := row_files(root)
	assert before.len > 0, '${what}: the state is empty'
	h := row_open(url, true, key)
	for i, hx in hs {
		t := row_call('store-get-doc-text', [h, cx.mk_string(hx)])
		assert t.scalar_node().value.string_value().contains('value ${i}'), '${what}: document ${i}'
		a := row_call('store-get-alias', [h, cx.mk_string('name-${i}')])
		assert render_canonical(a).contains(hx), '${what}: alias ${i}: ${render_canonical(a)}'
	}
	row_same('${what} (open)', before, row_files(root))
	row_call('store-close', [h])
	sfilt_bg_wait()
	row_same('${what} (close)', before, row_files(root))
}

fn test_a_pack_store_beside_its_live_writer() {
	root := row_root('pack')
	defer {
		os.rmdir_all(root) or {}
	}
	w := row_open('file://${root}', false, '')
	hs := row_put(w, 0, 20)
	row_read_only('pack', 'file://${root}', root, '', hs)
	row_tail(os.join_path(root, '.cxpack-active'))
	row_read_only('pack, a partial append', 'file://${root}', root, '', hs)
}

fn test_a_compacted_pack_store_with_a_later_log() {
	root := row_root('compact')
	defer {
		os.rmdir_all(root) or {}
	}
	w := row_open('file://${root}', false, '')
	mut hs := row_put(w, 0, 20)
	mut ms, _, ok := store_get_open(w)
	assert ok
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	hs << row_put(w, 20, 5)
	row_tail(os.join_path(root, '.cxpack-active'))
	row_read_only('compacted pack, a partial append', 'file://${root}', root, '', hs)
}

fn test_a_seal_a_kill_cut_short() {
	root := row_root('sealing')
	defer {
		os.rmdir_all(root) or {}
	}
	w := row_open('file://${root}', false, '')
	hs := row_put(w, 0, 20)
	row_call('store-close', [w])
	os.mv(os.join_path(root, '.cxpack-active'), os.join_path(root, '.cxpack-sealing')) or {
		panic(err)
	}
	row_read_only('a sealing log', 'file://${root}', root, '', hs)
	row_tail(os.join_path(root, '.cxpack-sealing'))
	row_read_only('a sealing log, a partial record', 'file://${root}', root, '', hs)
}

fn test_an_encrypted_pack_store() {
	root := row_root('enc')
	os.setenv('CX_STORE_KEK_row_a', row_kek, true)
	defer {
		os.rmdir_all(root) or {}
		os.unsetenv('CX_STORE_KEK_row_a')
	}
	w := row_open('file://${root}', false, 'row_a')
	hs := row_put(w, 0, 20)
	row_read_only('encrypted pack', 'file://${root}', root, 'row_a', hs)
	row_tail(os.join_path(root, '.cxpack-active'))
	row_read_only('encrypted pack, a partial append', 'file://${root}', root, 'row_a', hs)
}

fn test_an_object_per_key_store() {
	root := row_root('obj')
	os.setenv('CX_STORE_KEK_row_a', row_kek, true)
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(root + '_e') or {}
		os.unsetenv('CX_STORE_KEK_row_a')
	}
	url := 'file://${root}?encoding=object-per-key'
	w := row_open(url, false, '')
	hs := row_put(w, 0, 20)
	assert os.exists(os.join_path(root, 'objects')), 'not an object-per-key store'
	row_read_only('object-per-key', url, root, '', hs)
	eurl := 'file://${root}_e?encoding=object-per-key'
	e := row_open(eurl, false, 'row_a')
	ehs := row_put(e, 0, 20)
	row_read_only('encrypted object-per-key', eurl, root + '_e', 'row_a', ehs)
}

fn test_a_document_index_with_a_torn_tail() {
	root := row_root('doc')
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'document+file://${root}'
	w := row_open(url, false, '')
	hs := row_put(w, 0, 20)
	row_read_only('document index', url, root, '', hs)
	idx := os.join_path(root, store_index_name)
	mut b := os.read_bytes(idx) or { panic(err) }
	b << 'D\tsha2-256:${'0'.repeat(64)}\t4096\n[rec'.bytes()
	os.write_file_array(idx, b) or { panic(err) }
	row_read_only('document index, a partial append', url, root, '', hs)
}

fn test_a_journal_store_with_run_records() {
	root := row_root('jrn')
	defer {
		os.rmdir_all(root) or {}
	}
	caps_set_all()
	g_jrn_run_lane = true
	url := 'file://${root}'
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('journal-open')
	}
	assert !is_err_value(j), render_canonical(j)
	for i in 0 .. 40 {
		ev := (cx.parse('[placed [order ${i}]]') or { panic('parse') }).elements[0]
		r := journal_stdlib_builtin('journal-append', [j, ev,
			cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')), cx.mk_entry('authority', cx.mk_string('g'))])]) or {
			panic('append')
		}
		assert !is_err_value(r), render_canonical(r)
	}
	for tail in [false, true] {
		if tail {
			row_tail(os.join_path(root, '.cxpack-active'))
		}
		what := if tail { 'journal, a partial append' } else { 'journal' }
		before := row_files(root)
		rd := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme'),
			cx.mk_map([cx.mk_entry('read-only', cx.mk_string('true'))])]) or { panic('open') }
		assert !is_err_value(rd), '${what}: ${render_canonical(rd)}'
		v := journal_stdlib_builtin('journal-verify', [rd, cx.mk_map([]cx.MapEntry{})]) or {
			panic('verify')
		}
		assert !is_err_value(v), '${what}: ${render_canonical(v)}'
		row_same('${what} (open, verify)', before, row_files(root))
		journal_stdlib_builtin('journal-close', [rd]) or { panic('close') }
		row_same('${what} (close)', before, row_files(root))
	}
}
