module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import crypto.sha256
import os

// cx-platform-store#176 (design-store151n, open item 3): the delete-doc miss path must find a
// laned payload wherever a reader finds it. The run directory holds only streams with runs
// not yet sealed (#151 P6 jrn-dir-window): a seal lets a wholly sealed stream go, and a
// reopen leaves it out; its runs are then listed by its list alias (cx-journal/runs/…). A
// miss scan over the directory's streams alone does not see such a stream: delete-doc of its
// payload answered `deleted false` and the payload stayed (a false "not found" — the delete
// silently did not erase).

fn em_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn em_append(j cx.Node, stream string, i int) string {
	ev := (cx.parse('[turn i="${i}" s="${stream}"]') or { panic('parse') }).elements[0]
	kv := [cx.mk_entry('actor', cx.mk_string('u')), cx.mk_entry('authority', cx.mk_string('g')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none'))]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(kv)]) or {
		panic('append ${stream}')
	}
	assert !is_err_value(r) && r.is_element(), 'append ${stream}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn em_sid(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	return jj.store_id
}

fn em_seal(j cx.Node) {
	mut ms := store_lookup(em_sid(j)) or { panic('store') }
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	ok := store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	assert ok, 'the seal did not run'
}

fn em_dir_len(j cx.Node) int {
	dir := jrn_run_dir(em_sid(j), true)
	dir.mu.rlock()
	n := dir.streams.len
	dir.mu.runlock()
	return n
}

fn em_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(em_sid(j)),
		cx.mk_string(addr)]) or { panic('delete') }
	return render_canonical(r)
}

// em_has — 1: seq of stream reads with its event, 0: event-less, '-': no entry
fn em_has(j cx.Node, stream string, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq)), cx.mk_string(stream)]) or {
		return 'x'
	}
	if !r.is_element() || r.element().name != 'entry' {
		return '-'
	}
	return if jrn_entry_event(*r.element()).is_element() { '1' } else { '0' }
}

fn em_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn test_delete_doc_finds_a_payload_of_a_stream_the_directory_let_go() {
	root := os.join_path(os.temp_dir(), 'cx_em176_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case makes
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := em_open(url)
	mut a := []string{}
	mut b := []string{}
	for i in 1 .. 4 {
		a << em_append(j, 'a', i)
		b << em_append(j, 'b', i)
	}
	assert jrun_frame_of(em_sid(j), 'acme', 'a', 2) != none, 'the lane holds a#2'
	em_seal(j)
	assert em_dir_len(j) == 0, 'the seal let both streams go'
	em_close(j)
	// a reopened store: its directory holds no stream (no unsealed run in the log)
	j2 := em_open(url)
	assert em_dir_len(j2) == 0
	d1 := em_delete(j2, a[1])
	assert d1 == 'true', 'delete-doc of a#2 (a stream wholly sealed, out of the directory): ${d1}'
	assert em_has(j2, 'a', 2) == '0', 'a#2 reads erased'
	assert em_has(j2, 'a', 1) == '1' && em_has(j2, 'a', 3) == '1', 'its siblings stay'
	assert em_delete(j2, a[1]) == 'false', 'a second delete answers false'
	assert em_delete(j2, 'sha2-256:' + 'cd'.repeat(32)) == 'false', 'an absent address'
	// a stream that came back into the directory with an append (its list holds seqs 1..3)
	em_append(j2, 'b', 4)
	assert em_dir_len(j2) == 1
	d2 := em_delete(j2, b[0])
	assert d2 == 'true', 'delete-doc of b#1 (in the list of a stream back in the directory): ${d2}'
	assert em_has(j2, 'b', 1) == '0'
	em_close(j2)
	j3 := em_open(url)
	assert em_has(j3, 'a', 2) == '0' && em_has(j3, 'b', 1) == '0', 'both stay erased after a reopen'
	assert em_has(j3, 'b', 2) == '1' && em_has(j3, 'b', 4) == '1'
	em_close(j3)
}

// the filter key of a payload is its address's first 4 bytes, at every length around the
// SHA-256 block and padding edges (a key that differs would answer a false "not found")
fn test_the_filter_key_is_the_payload_address_prefix() {
	mut s := ''
	for n in 0 .. 300 {
		k := jrun_miss_key(jrun_payload_addr(s)) or { panic('no key') }
		assert jrun_miss_key_of(s) == k, 'length ${n}'
		s += 'a[ =0z'[n % 6].ascii_str()
	}
}

// a sidecar entry reads back as a filter that answers "maybe" for every key it was made of
fn test_a_sidecar_round_trips_its_runs_keys() {
	for n in [1, 2, 7, 300, 4096] {
		mut keys := []u32{}
		mut x := u32(2463534242)
		for _ in 0 .. n {
			x ^= x << 13
			x ^= x >> 17
			x ^= x << 5
			keys << x
		}
		e := JrunMissEnt{'sha2-256:' + 'ab'.repeat(32), &JrunMissF{
			first_seq: 5
			count:     n
			keys:      keys
		}}
		raw := jrun_miss_side_encode([e, JrunMissEnt{'other:key', e.f}])
		// the seal's path (each run encoded into one buffer as it finishes, the blob built
		// once) writes the same bytes
		mut ks := keys.clone()
		ks.sort()
		mut enc := []u8{}
		enc << u8(7) // a buffer that already holds another run's bytes
		jrun_miss_side_enc_run(mut enc, ks)
		r1 := JrunSideRaw{e.key, 5, n, 1, enc.len - 1}
		r2 := JrunSideRaw{'other:key', 5, n, 1, enc.len - 1}
		assert jrun_miss_side_blob([r1, r2], enc) == raw, 'n=${n}: the seal path writes other bytes'
		back := jrun_miss_side_decode(raw) or { panic(err) }
		assert back.len == 2 && back[0].key == e.key && back[1].key == 'other:key'
		assert back[0].f.first_seq == 5 && back[0].f.count == n && back[1].f.count == n
		for k in keys {
			assert back[0].f.has(k), 'n=${n} key ${k}'
			assert back[1].f.has(k), 'n=${n} key ${k} (second entry)'
		}
		// an absent key answers "maybe" about once in 2^12 (cx-platform-store#180: one bucket
		// decoded, the same answer as the whole run's)
		mut fp := 0
		for _ in 0 .. 20000 {
			x ^= x << 13
			x ^= x >> 17
			x ^= x << 5
			if back[0].f.has(x) && x !in keys {
				fp++
			}
		}
		assert fp <= 30, 'n=${n}: ${fp} of 20,000 absent keys answered maybe'
		println('SIDECAR-176: ${n} keys -> ${raw.len} B')
	}
}

// the filter key (whichever SHA-256 step this machine takes) is the digest's first word, at every length
// around the block and padding edges, on any machine (cx-platform-store#180)
fn test_the_filter_key_is_the_sha256_digests_first_word() {
	mut s := ''
	for n in 0 .. 300 {
		d := sha256.sum256(s.bytes())
		want := (u32(d[0]) << 24) | (u32(d[1]) << 16) | (u32(d[2]) << 8) | u32(d[3])
		assert jrun_miss_key_of(s) == want, 'length ${n}'
		s += 'a[ =0z'[n % 6].ascii_str()
	}
}
