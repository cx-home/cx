module store

import os
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import sync.stdatomic
import time

// store_flushlean_2037_test.v — cx-private#2037 P32X (the 1-writer append's flush
// side). (b) The journal's alias write to a local store is made directly
// (jrn_store_set_alias_local): it writes what the store-set-alias builtin writes —
// every file of the store byte-identical, the same aliases on a reopen — and
// every case the builtin answers otherwise (absent target, an address not in the
// canonical shape, a computation/ name, a read-only handle) is left to the builtin,
// so the journal's answer is the builtin's.

fn fl2_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn fl2_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn fl2_put(h cx.Node, text string) string {
	r := fl2_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn fl2_files(dir string) map[string]string {
	mut out := map[string]string{}
	for p in os.walk_ext(dir, '') {
		if os.is_file(p) {
			out[p[dir.len..]] = os.read_file(p) or { '' }
		}
	}
	return out
}

fn fl2_run(tag string, local bool) (map[string]string, map[string]string) {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_flushlean_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms := fl2_ms(h)
	id := store_handle_of(h) or { panic('handle') }
	mut docs := []string{}
	for i in 0 .. 40 {
		docs << fl2_put(h, '[doc n=${i} body="${'x'.repeat(i)}"]')
	}
	mut names := []string{}
	for i in 0 .. 300 {
		name := 'j/t/s${i % 7}/e${i}'
		names << name
		target := docs[(i * 13) % docs.len]
		if local {
			st, f := jrn_store_set_alias_local(id, name, target)
			assert st == 1, 'the local write took ${name} (st=${st} fault=${f})'
		} else {
			r := fl2_call('store-set-alias', [h, store_str(name), store_str(target)])
			assert !is_err_value(r), render_canonical(r)
		}
		if i % 50 == 49 {
			// heads move: the same name set again
			if local {
				st, _ := jrn_store_set_alias_local(id, 'j/t/head', target)
				assert st == 1
			} else {
				fl2_call('store-set-alias', [h, store_str('j/t/head'), store_str(target)])
			}
		}
	}
	_ = ms
	fl2_call('store-close', [h])
	files := fl2_files(dir)
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms2 := fl2_ms(h2)
	mut al := map[string]string{}
	for n in names {
		al[n] = store_alias(ms2, n) or { '' }
	}
	al['j/t/head'] = store_alias(ms2, 'j/t/head') or { '' }
	fl2_call('store-close', [h2])
	return files, al
}

fn test_the_local_alias_write_writes_what_the_builtin_writes_2037() {
	fa, aa := fl2_run('loc', true)
	fb, ab := fl2_run('blt', false)
	fc, _ := fl2_run('blt2', false)
	assert fb.keys() == fc.keys(), 'two builtin runs write the same files'
	for k, v in fb {
		if fc[k] != v {
			// a file two builtin runs write differently (a boot id, a time) is no
			// evidence either way
			continue
		}
		assert fa[k] == v, 'file ${k}: the local write differs from the builtin (${fa[k].len} vs ${v.len} B)'
	}
	assert fa.keys() == fb.keys(), 'same file set: ${fa.keys()} vs ${fb.keys()}'
	assert aa == ab
	assert aa['j/t/head'] != ''
	assert aa.len == 301
}

fn test_every_refused_alias_write_is_the_builtin_s_answer_2037() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_flushlean_ref_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	id := store_handle_of(h) or { panic('handle') }
	doc := fl2_put(h, '[doc n=1]')
	absent := 'sha2-256:' + '0'.repeat(64)
	for target in [absent, doc.to_upper(), 'sha2-256:abc', doc[9..], 'sha2-512:' + '0'.repeat(128)] {
		st, _ := jrn_store_set_alias_local(id, 'x/y', target)
		assert st == 0, '${target}: left to the builtin'
		want := fl2_call('store-set-alias', [h, store_str('x/y'), store_str(target)])
		assert is_err_value(want), '${target}: the builtin refuses it'
		got := jrn_store_set_alias(id, 'x/y', target) or { panic('${target}: the journal reports the refusal') }
		assert render_canonical(got) == render_canonical(want)
	}
	st, _ := jrn_store_set_alias_local(id, 'computation/x', doc)
	assert st == 0
	assert store_alias(fl2_ms(h), 'x/y') == none
	// the canonical address writes, through the journal's call
	assert jrn_store_set_alias(id, 'x/y', doc) == none
	assert store_alias(fl2_ms(h), 'x/y') or { '' } == doc
	fl2_call('store-close', [h])
	st2, _ := jrn_store_set_alias_local(id, 'x/z', doc)
	assert st2 == 0, 'a closed handle is the builtin\'s'
}

// the flush delta's lean records write a digest's hex as hex() does
fn test_the_lean_delta_hex_is_hex_2037() {
	mut o := GdOut{
		lean: true
	}
	mut want := ''
	for n in [0, 1, 2, 15, 16, 31, 32, 33, 64] {
		mut b := []u8{len: n}
		for i in 0 .. n {
			b[i] = u8((i * 37 + n * 11) % 256)
		}
		o.add_hex3('R', 'k${n}', b)
		o.add_hex2('A', b, 'v${n}')
		want += 'R\tk${n}\t${b.hex()}\nA\t${b.hex()}\tv${n}\n'
	}
	assert o.buf.bytestr() == want
	assert o.n == 18
}

fn fl2_sb_put(mut ms MemStore, i int) {
	doc := cx.parse('[e [n ${i}]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	store_alias_set_local(mut ms, 'e/${i}', h)
	store_cxpack_flush(mut ms) or { panic('flush ${i}: ${err.msg()}') }
}

// (c) the leaders' device flushes share the open log's descriptor: one dup a
// log, each leader's hold let go after its flush, the last hold closing it
fn test_the_leaders_share_one_sync_descriptor_a_log_2037() {
	root := os.join_path(os.temp_dir(), 'cx_flushlean_sync_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		pack_seal: 100000
		bg_ckpt:   true
	}
	fl2_sb_put(mut ms, 0) // opens the log
	assert ms.obj_pack.take_sync_ref() == unsafe { nil }, 'no flush owed: no descriptor'
	ms.obj_pack.set_defer_sync(true)
	fl2_sb_put(mut ms, 1)
	ms.obj_pack.set_defer_sync(false)
	s1 := ms.obj_pack.take_sync_ref()
	assert s1 != unsafe { nil }
	assert s1.holds() == 2, 'the backend and this leader'
	ms.obj_pack.set_defer_sync(true)
	fl2_sb_put(mut ms, 2)
	ms.obj_pack.set_defer_sync(false)
	s2 := ms.obj_pack.take_sync_ref()
	assert voidptr(s2) == voidptr(s1), 'the same log: the same descriptor'
	assert s1.holds() == 3
	f0 := cxstore.sync_count_full() + cxstore.sync_count_fsync()
	assert cxstore.active_log_fsync_ref(s1, .full, ms.obj_pack.log_dev(s1.fd))
	assert cxstore.active_log_fsync_ref(s2, .full, 0)
	assert cxstore.sync_count_full() + cxstore.sync_count_fsync() == f0 + 2, 'each leader made its device flush'
	assert s1.holds() == 1, 'the backend keeps its hold'
	ms.obj_pack.sync_drop()
	assert s1.holds() == 0, 'the last hold let go (the descriptor closed)'
	// a later owed flush dups the log again
	ms.obj_pack.set_defer_sync(true)
	fl2_sb_put(mut ms, 3)
	ms.obj_pack.set_defer_sync(false)
	s3 := ms.obj_pack.take_sync_ref()
	assert s3 != unsafe { nil } && voidptr(s3) != voidptr(s1)
	assert cxstore.active_log_fsync_ref(s3, .full, 0)
	ms.obj_pack.release()
	assert s3.holds() == 0
}

fn fl2_entry(mut ms MemStore, n int) string {
	doc := cx.parse('[entry [n ${n}] [pad "${'p'.repeat(n % 13)}"]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	store_alias_set_local(mut ms, 'e/${n % 23}', h)
	return h
}

fn fl2_files_in(dir string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		if os.is_file(os.join_path(dir, e)) {
			out << e
		}
	}
	return out
}

fn fl2_copy_dir(src string, dst string) {
	os.rmdir_all(dst) or {}
	os.cp_all(src, dst, true) or { panic('copy ${src}: ${err.msg()}') }
}

// every doc and alias of `ms` reads back from a store opened over `dir`
fn fl2_reads_back(ms &MemStore, dir string, keys []string, what string) {
	mut cr := &MemStore{
		url:       'file://${dir}'
		backend:   'cxpack'
		root:      dir
		is_open:   true
		read_only: true
	}
	cr.refs_floor = 12
	store_cxpack_load(mut cr) or { panic('${what}: reopen: ${err.msg()}') }
	assert store_root_count(cr) == keys.len, '${what}: reopened ${store_root_count(cr)} docs of ${keys.len}'
	for k in keys {
		assert store_root(cr, k) or { []u8{} } == store_root(ms, k) or { []u8{} }, '${what}: doc ${k}'
	}
	for i in 0 .. 23 {
		a := 'e/${i}'
		assert store_alias(cr, a) or { '' } == store_alias(ms, a) or { '' }, '${what}: alias ${a}'
	}
}

// (c) the adopt's file sweep runs on its own thread, so an image taken while it
// runs is a state a crash can now leave (before, the sweep ended inside the
// append): after an adopt, for each prefix of the sweep's unlink list (none gone,
// one, ..., all) a copy of the directory opens and every doc and alias reads
// back; and an exit with the sweep not yet run reopens clean, its leftovers swept
// by the reopened store's next checkpoint
fn test_an_image_taken_while_the_adopt_s_sweep_runs_reopens_whole_2037() {
	// the sweep runs on its own thread from the off-lock adopt (a job made with
	// CX_2037_LEADIO on: CkptJob.ul); under the old defaults (LEADIO=0) the adopt
	// sweeps inline and there is no sweep to hold — pinned on here, put back after
	was_leadio := os.getenv('CX_2037_LEADIO')
	os.setenv('CX_2037_LEADIO', '1', true)
	defer {
		if was_leadio == '' {
			os.unsetenv('CX_2037_LEADIO')
		} else {
			os.setenv('CX_2037_LEADIO', was_leadio, true)
		}
	}
	root := os.join_path(os.temp_dir(), 'cx_flushlean_sweep_${os.getpid()}')
	kroot := root + '-k'
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(kroot) or {}
		for i in 0 .. 64 {
			os.rmdir_all('${kroot}${i}') or {}
		}
	}
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	ms.refs_floor = 12
	mut keys := []string{}
	mut n := 0
	for _ in 0 .. 20 {
		keys << fl2_entry(mut ms, n)
		n++
	}
	store_cxpack_flush(mut ms) or { panic(err) }
	ms.bg_ckpt = true
	// two checkpoints adopted and swept as before: the stack holds levels to retire
	for _ in 0 .. 3 {
		for _ in 0 .. 20 {
			keys << fl2_entry(mut ms, n)
			n++
		}
		store_cxpack_flush(mut ms) or { panic(err) }
		store_ckpt_join(mut ms)
	}
	// the next job runs to its end, then its adopt's sweep is held at its gate
	mut tries := 0
	for ms.ckpt_job == unsafe { nil } && tries < 40 {
		for _ in 0 .. 20 {
			keys << fl2_entry(mut ms, n)
			n++
		}
		store_cxpack_flush(mut ms) or { panic(err) }
		tries++
	}
	assert ms.ckpt_job != unsafe { nil }, 'a background checkpoint started'
	for stdatomic.load_u64(&ms.ckpt_job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	stdatomic.store_u64(&g_ckpt_sweep_gate, 1)
	store_ckpt_poll(mut ms) // the adopt; its sweep spawned and held
	assert ms.ckpt_job == unsafe { nil }, 'adopted'
	assert stdatomic.load_u64(&ms.ckpt_sweeps) == 1, 'the sweep is under way, held'
	before := fl2_files_in(root)
	fl2_copy_dir(root, kroot) // the image at the adopt: nothing swept
	stdatomic.store_u64(&g_ckpt_sweep_gate, 0)
	store_ckpt_sweep_wait(ms)
	after := fl2_files_in(root)
	mut gone := []string{}
	for f in before {
		if f !in after {
			gone << f
		}
	}
	assert gone.len >= 1, 'the adopt retired files for its sweep (before ${before.len}, after ${after.len})'
	// every prefix of the unlink list, in the sweep's order (the listing's)
	for k in 0 .. gone.len + 1 {
		d := '${kroot}${k}'
		fl2_copy_dir(kroot, d)
		for f in gone[..k] {
			os.rm(os.join_path(d, f)) or { panic('rm ${f}: ${err.msg()}') }
		}
		fl2_reads_back(ms, d, keys, 'image with ${k} of ${gone.len} swept')
	}
	// an exit with the sweep not run: the held image, reopened as a writer
	ex := '${kroot}x'
	fl2_copy_dir(kroot, ex)
	rh := store_open_impl('file://${ex}', '', '', false, true, map[string]string{})
	mut re := fl2_ms(rh)
	re.refs_floor = 12
	assert store_root_count(re) == keys.len, 'exit image: reopened ${store_root_count(re)} docs of ${keys.len}'
	for k in keys {
		assert store_root(re, k) or { []u8{} } == store_root(ms, k) or { []u8{} }
	}
	// its next checkpoint sweeps what the exit left (or the files are ignored)
	re.bg_ckpt = true
	mut m := n
	for re.ckpt_job == unsafe { nil } && m < n + 800 {
		fl2_entry(mut re, m)
		m++
		if m % 20 == 0 {
			store_cxpack_flush(mut re) or { panic(err) }
		}
	}
	store_cxpack_flush(mut re) or { panic(err) }
	store_ckpt_join(mut re)
	left := fl2_files_in(ex)
	mut kept := 0
	for f in gone {
		if f in left {
			kept++
		}
	}
	fl2_call('store-close', [rh])
	eprintln('[p32x sweep] retired ${gone.len} files; prefixes 0..${gone.len} reopen whole; exit image reopens whole, its next checkpoint left ${kept} of them')
	assert kept == 0, '${kept} of the exit image\'s leftovers outlived its next checkpoint'
}
