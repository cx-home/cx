module store

import code { caps_set_all, render_canonical }
import cx
import cxstore
import os
import crypto.sha256

// store_index_unreadable_212_test.v — https://github.com/cx-home/cx-platform-store/issues/212
// P2 (DESIGN-212 rule 1; held at design-store216d's read of 25833747, 07:15 ET 12-17): the
// active log's index keeps hashes, its keys are read from the log. When they cannot be read
// (a test switch fails every key read), the KEK rotation and the erase's durable purge — each
// folds ONE pack from the durable key list — answer an error, and the store's directory is
// byte for byte what it was. With the reads back, the rotation runs.

const ixu_kek_a = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'
const ixu_kek_b = 'ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100'

fn ixu_attr(n cx.Node, name string) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == name {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// ixu_snapshot — every file under `dir`: its path and its bytes' digest
fn ixu_snapshot(dir string) map[string]string {
	mut out := map[string]string{}
	files := os.walk_ext(dir, '', hidden: true)
	for p in files {
		b := os.read_bytes(p) or { []u8{} }
		out[p] = sha256.sum(b).hex()
	}
	return out
}

fn test_rotation_and_purge_stop_when_the_log_keys_cannot_be_read_212() {
	if !cxstore.li_hash_on() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_ixu212_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.setenv('CX_STORE_KEK_tenant_a', ixu_kek_a, true)
	os.setenv('CX_STORE_KEK_tenant_b', ixu_kek_b, true)
	defer {
		cxstore.li_fail_reads_set(false)
		os.unsetenv('CX_STORE_KEK_tenant_a')
		os.unsetenv('CX_STORE_KEK_tenant_b')
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	mut auth := map[string]string{}
	auth['encrypt-key-id'] = 'tenant_a'
	h := store_open_impl('file://${dir}', '', '', false, true, auth)
	id := ixu_attr(h, 'handle').int()
	mut ms := store_lookup(id) or { panic('handle ${id} not registered') }
	for i in 0 .. 5 {
		c := render_canonical(cx.parse('[order [id ${i}] [customer [name "Acme ${i}"]]]') or {
			panic('parse')
		}.elements[0])
		hx := cx.cx_text_hash(c) or { panic('hash') }
		store_put_canonical(mut ms, hx, c) or { panic(err) }
	}
	store_persist(mut ms) or { panic(err) }
	assert ms.obj_pack.active_count() > 0, 'no object is in the active log: the test reads nothing'
	before := ixu_snapshot(dir)
	cxstore.li_fail_reads_set(true)
	mut failed := false
	store_rotate_cxpack(mut ms, 'tenant_b') or { failed = true }
	assert failed, 'the rotation answered done with the log keys unreadable'
	// (the key id moves only on an empty key list, which an unreadable log no longer gives)
	assert ixu_snapshot(dir) == before, 'the failed rotation changed the store directory'
	if _ := ms.obj_pack.durable_keys() {
		assert false, 'the durable key list answered with the log keys unreadable'
	}
	purge := [sha256.sum('a key no store holds'.bytes())]
	failed = false
	store_erase_purge_durable(mut ms, purge) or { failed = true }
	assert failed, 'the durable purge answered done with the log keys unreadable'
	assert ixu_snapshot(dir) == before, 'the failed purge changed the store directory'
	cxstore.li_fail_reads_set(false)
	rep := store_rotate_cxpack(mut ms, 'tenant_b') or {
		panic('rotation with the reads back: ${err.msg()}')
	}
	assert rep.rewrapped > 0, 'the rotation after the failed one re-wrapped nothing: the first moved the key id'
	store_stdlib_builtin_inner('store-close', [h]) or {}
}
