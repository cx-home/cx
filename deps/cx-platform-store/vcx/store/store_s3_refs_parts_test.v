module store

import code { render_canonical }
import cx
import cxstore
import os

// cx-platform-store#110 slice S2: the s3 refs manifest is a base + one part
// per commit (+ a segment every 256 commits), so the bytes one commit PUTs do
// not depend on how many entries the store holds. A journal append stores two
// docs (the entry, the head) and sets two aliases (entry/<seq>, head), one
// flush; the transport keeps every key and counts every request on the refs
// keys (`.cxstore-manifest`, `.cxstore-refs/…`).

@[heap]
struct S2Tr {
mut:
	blobs       map[string][]u8
	ref_put     int
	ref_bytes   i64
	ref_get     int
	ref_del     int
	lists       int
	fail_refs   bool   // PUTs on .cxstore-refs/ answer 500 (a crash before the part)
	no_delete   bool   // DELETEs answer 500 and keep the key (a crash before a purge)
	deny_get    string // a GET of this key answers deny_status
	deny_status int
	get_keys    []string // the refs keys GET, in order
}

fn s2_is_ref(key string) bool {
	return key == '.cxstore-manifest' || key.starts_with('.cxstore-refs/')
}

fn (t &S2Tr) fetch(method string, key string) (int, []u8, bool) {
	mut mt := unsafe { &S2Tr(t) }
	if method == 'GET' && s2_is_ref(key) {
		mt.ref_get++
		mt.get_keys << key
	}
	if key == t.deny_get {
		return t.deny_status, []u8{}, true
	}
	if v := t.blobs[key] {
		return 200, if method == 'GET' {
			v
		} else {
			[]u8{}
		}, true
	}
	return 404, []u8{}, true
}

fn (mut t S2Tr) store(key string, body []u8) (int, bool) {
	if s2_is_ref(key) {
		if t.fail_refs && key.starts_with('.cxstore-refs/') {
			return 500, true
		}
		t.ref_put++
		t.ref_bytes += body.len
	}
	t.blobs[key] = body.clone()
	return 200, true
}

fn (mut t S2Tr) remove(key string) (int, bool) {
	if s2_is_ref(key) {
		t.ref_del++
	}
	if t.no_delete {
		return 500, true
	}
	t.blobs.delete(key)
	return 204, true
}

fn (t &S2Tr) keys() []string {
	mut mt := unsafe { &S2Tr(t) }
	mt.lists++
	return t.blobs.keys()
}

fn (t &S2Tr) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

fn (mut t S2Tr) reset() {
	t.ref_put = 0
	t.ref_bytes = 0
	t.ref_get = 0
	t.ref_del = 0
	t.lists = 0
	t.get_keys = []
}

fn (t &S2Tr) refs_keys() []string {
	mut out := []string{}
	for k, _ in t.blobs {
		if k.starts_with('.cxstore-refs/') {
			out << k
		}
	}
	out.sort()
	return out
}

fn s2_store(tr &S2Tr, read_only bool) &MemStore {
	return &MemStore{
		url:         's3://bucket/prefix'
		backend:     's3'
		is_open:     true
		read_only:   read_only
		obj_backend: cxstore.ObjectBackend(&S3ObjectBackend{
			transport: S3Transport(tr)
		})
	}
}

fn s2_doc(mut ms MemStore, text string) string {
	pdoc := cx.parse(text) or { panic('parse: ${err.msg()}') }
	c := render_canonical(pdoc.elements[0])
	cdoc := cx.parse(c) or { panic('reparse: ${err.msg()}') }
	h := cx.cx_text_hash(c) or { panic('hash: ${err.msg()}') }
	root := cxstore.store_document(mut ms.obj_sink, cdoc, cxstore.default_fanout)
	if h !in ms.obj_roots {
		ms.obj_roots[h] = root
		ms.doc_order << h
	}
	return h
}

fn s2_append(mut ms MemStore, seq int) {
	eh := s2_doc(mut ms, '[entry [seq ${seq}] [tenant "t"] [payload "${'x'.repeat(1000)}-${seq}"]]')
	store_alias_set_local(mut ms, 'entry/t/${seq}', eh)
	hh := s2_doc(mut ms, '[head [seq ${seq}] [hash "${eh}"]]')
	store_alias_set_local(mut ms, 'head/t', hh)
	store_s3_flush(mut ms) or { panic('flush ${seq}: ${err.msg()}') }
}

// s2_state is the live refs state a reopen must reproduce: docs in order with
// their roots, aliases in order with their docs, erased tombstones in order.
fn s2_state(ms &MemStore) string {
	mut out := []string{}
	for h in store_root_keys(ms) {
		r := store_root(ms, h) or { []u8{} }
		out << 'D ${h} ${r.hex()}'
	}
	for a in store_alias_names(ms) {
		d := store_alias(ms, a) or { '' }
		out << 'A ${a} ${d}'
	}
	// cx-platform-store#115 S3: an open leaves tombstones unread; the read
	// of erased state fetches each (store_erased_tomb), so compare that
	mut m := unsafe { &MemStore(ms) }
	for h in ms.erased_order.clone() {
		t := store_erased_tomb(mut m, h) or { 'UNREADABLE ${err.msg()}' }
		out << 'E ${h} ${t}'
	}
	return out.join('\n')
}

fn s2_reopen(tr &S2Tr, read_only bool) &MemStore {
	mut ms := s2_store(tr, read_only)
	store_s3_load(mut ms) or { panic('reopen: ${err.msg()}') }
	return ms
}

fn s2_commits() int {
	n := os.getenv('S110_COMMITS').int()
	return if n > 0 { n } else { 1000 }
}

// The bar of slice S2: the bytes a commit PUTs on the refs keys at 1,000 (and
// with S110_COMMITS=10000 at 10,000) entries are within 64 B of commit 100 —
// only the seq digits may differ — and the request count is the same.
fn test_s3_commit_refs_bytes_do_not_grow_with_the_store() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	mut points := [100, 1000]
	if s2_commits() >= 10000 {
		points << 10000
	}
	mut seq := 0
	mut first_bytes := i64(-1)
	mut first_put := 0
	for p in points {
		for seq < p - 1 {
			seq++
			s2_append(mut ms, seq)
		}
		if p % 256 == 0 {
			panic('a read point must not be a segment commit')
		}
		tr.reset()
		seq++
		s2_append(mut ms, seq)
		println('[s110-s2] commit ${seq}: refs PUT ${tr.ref_put} (${tr.ref_bytes} B), GET ${tr.ref_get}, DELETE ${tr.ref_del}')
		if first_bytes < 0 {
			first_bytes = tr.ref_bytes
			first_put = tr.ref_put
		}
		assert tr.ref_put == 1, 'commit ${seq} PUT ${tr.ref_put} refs keys: a commit PUTs one part'
		assert tr.ref_put == first_put
		assert tr.ref_get == 0, 'commit ${seq} read ${tr.ref_get} refs keys'
		d := tr.ref_bytes - first_bytes
		assert d <= 64 && d >= -64, 'commit ${seq} PUT ${tr.ref_bytes} B on refs keys, commit 100 PUT ${first_bytes} B: a commit must PUT its delta only (cx-platform-store#110)'
	}
}

// Every 256th commit PUTs one segment of the last 256 parts in place of its
// part, at most 256 x the mean part, and DELETEs nothing: no commit sends a
// request the others do not (the fold purges the covered parts).
fn test_s3_segment_commit_is_bounded_and_folds_its_parts() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	mut part_bytes := i64(0)
	mut parts := 0
	for seq in 1 .. 512 {
		tr.reset()
		s2_append(mut ms, seq)
		if seq > 1 && seq < 256 {
			part_bytes += tr.ref_bytes
			parts++
		}
	}
	mean := part_bytes / parts
	tr.reset()
	s2_append(mut ms, 512) // the 511th commit after the base: part 511
	tr.reset()
	s2_append(mut ms, 513) // part 512 = the second segment's commit
	println('[s110-s2] segment commit: refs PUT ${tr.ref_put} (${tr.ref_bytes} B), DELETE ${tr.ref_del}; mean part ${mean} B')
	assert tr.ref_put == 1
	assert tr.ref_bytes <= 256 * (mean + 8), 'segment ${tr.ref_bytes} B over 256 x ${mean} B'
	assert tr.ref_del == 0, 'a commit DELETEs nothing'
	keys := tr.refs_keys()
	segs := keys.filter(it.contains('/s-'))
	println('[s110-s2] refs keys: ${keys.len} (segments ${segs})')
	// commit 1 PUT the base; parts 1..511 but 256 / 512, whose segments
	// took their places
	assert segs.len == 2, '${segs}'
	assert keys.len == 2 + 510, '${keys.len} keys'
}

// A reopen after many commits (S110_COMMITS, default 1,000; the design's read
// is 10,000) equals the live store: docs, aliases, erased — with deletes,
// alias removals and an erase among the commits — and writes nothing on a
// read-only open.
fn test_s3_reopen_after_commits_equals_the_live_store() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	n := s2_commits()
	for seq in 1 .. n + 1 {
		s2_append(mut ms, seq)
		if seq % 97 == 0 {
			store_alias_remove(mut ms, 'entry/t/${seq - 3}')
			store_s3_flush(mut ms) or { panic(err.msg()) }
		}
		if seq % 211 == 0 {
			h := s2_doc(mut ms, '[gone [seq ${seq}]]')
			store_s3_flush(mut ms) or { panic(err.msg()) }
			store_delete_local(mut ms, h)
			store_s3_flush(mut ms) or { panic(err.msg()) }
		}
		if seq == n / 2 {
			h := s2_doc(mut ms, '[pii [seq ${seq}]]')
			store_s3_flush(mut ms) or { panic(err.msg()) }
			store_erase_doc_local(mut ms, h, '[erased [root "x"] [by "test"]]')
			store_s3_flush(mut ms) or { panic(err.msg()) }
		}
	}
	live := s2_state(ms)
	tr.reset()
	ro := s2_reopen(tr, true)
	assert tr.ref_put == 0 && tr.ref_del == 0, 'a read-only open wrote ${tr.ref_put} / deleted ${tr.ref_del}'
	assert s2_state(ro) == live
	assert ro.erased_order.len == 1
	// a writable reopen continues where the live store stopped
	mut rw := s2_reopen(tr, false)
	assert s2_state(rw) == live
	for seq in n + 1 .. n + 300 {
		s2_append(mut rw, seq)
	}
	live2 := s2_state(rw)
	ro2 := s2_reopen(tr, true)
	assert s2_state(ro2) == live2
}

// A crash between the object PUTs and the part PUT reopens to the previous
// commit: the part is the commit point.
fn test_s3_crash_before_the_part_reopens_to_the_previous_commit() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	for seq in 1 .. 41 {
		s2_append(mut ms, seq)
	}
	before := s2_state(ms)
	tr.fail_refs = true
	eh := s2_doc(mut ms, '[entry [seq 41]]')
	store_alias_set_local(mut ms, 'entry/t/41', eh)
	store_s3_flush(mut ms) or {
		assert err.msg().contains('manifest'), err.msg()
		tr.fail_refs = false
		ro := s2_reopen(tr, true)
		assert s2_state(ro) == before
		// the session retries the same delta once the bucket answers
		store_s3_flush(mut ms) or { panic('retry: ${err.msg()}') }
		ro2 := s2_reopen(tr, true)
		assert s2_state(ro2) == s2_state(ms)
		assert s2_state(ro2) != before
		return
	}
	assert false, 'the flush must fail when the part PUT fails'
}

// A headerless base (a store written before S2: one snapshot with A records
// and alias-name objects) opens, upgrades once at its first open-for-write
// and continues; a read-only open does not upgrade it.
fn test_s3_headerless_base_opens_upgrades_once_and_continues() {
	mut tr := &S2Tr{}
	mut old := s2_store(tr, false)
	for seq in 1 .. 30 {
		eh := s2_doc(mut old, '[entry [seq ${seq}]]')
		store_alias_set_local(mut old, 'entry/t/${seq}', eh)
	}
	mut be := old.obj_backend or { panic('no backend') }
	cxstore.persist_objects(mut be, old.obj_sink) or { panic(err.msg()) }
	for a in old.alias_order {
		be.put_object(a.bytes()) or { panic(err.msg()) }
	}
	tr.blobs['.cxstore-manifest'] = store_graph_snapshot_lines(old).join('\n').bytes()
	want := s2_state(old)
	tr.reset()
	ro := s2_reopen(tr, true)
	assert tr.ref_put == 0
	assert s2_state(ro) == want
	assert !tr.blobs['.cxstore-manifest'].bytestr().starts_with('CXS3REFS2')
	tr.reset()
	mut rw := s2_reopen(tr, false)
	assert tr.ref_put == 1, 'the upgrade PUTs the base once'
	assert tr.blobs['.cxstore-manifest'].bytestr().starts_with('CXS3REFS2\t')
	assert s2_state(rw) == want
	for seq in 30 .. 40 {
		s2_append(mut rw, seq)
	}
	live := s2_state(rw)
	tr.reset()
	mut rw2 := s2_reopen(tr, false)
	assert tr.ref_put == 0, 'a headered base is not upgraded again'
	assert s2_state(rw2) == live
}

// A headered base makes the pre-change loader (the shared replay over the
// whole manifest) fail with its malformed-line error: an older binary can
// never open a newer store on a stale base.
fn test_s3_headered_base_fails_the_pre_change_loader() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	for seq in 1 .. 5 {
		s2_append(mut ms, seq)
	}
	base := tr.blobs['.cxstore-manifest'].bytestr()
	assert base.starts_with('CXS3REFS2\t')
	mut fresh := s2_store(tr, true)
	getter := store_graph_getter(fresh)
	store_graph_replay(mut fresh, getter, base, 's3 old') or {
		assert err.msg().contains('malformed manifest line (2 fields)'), err.msg()
		return
	}
	assert false, 'the pre-change loader must refuse a headered base'
}

// Open after 100,000 commits (stubbed keys: 390 segments + 160 parts in the
// generation) reads at most 1 base + 391 segment + 255 part GETs on refs
// keys and LISTs nothing.
fn test_s3_open_after_100000_commits_reads_bounded_refs_keys() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	s2_append(mut ms, 1) // the headered base, generation 1
	base := tr.blobs['.cxstore-manifest'].bytestr()
	gen := base.all_before('\n').all_after('\t').i64()
	for k in 0 .. 390 {
		tr.blobs[s3_refs_seg_key(gen, i64(k) * 256 + 1, i64(k + 1) * 256)] = []u8{}
	}
	for s in 99841 .. 100001 {
		tr.blobs[s3_refs_part_key(gen, i64(s))] = []u8{}
	}
	tr.reset()
	ro := s2_reopen(tr, true)
	println('[s110-s2] open after 100,000 commits: refs GET ${tr.ref_get}, LIST ${tr.lists}')
	assert tr.ref_get <= 1 + 391 + 255, '${tr.ref_get} GETs'
	assert tr.lists == 0
	assert ro.s3_refs.seq == 100000
}

// The fold: at an open-for-write whose generation holds more than fold_at
// segments, a new base is PUT under generation + 1 and the old generation's
// keys are deleted; the store reopens equal and continues.
fn test_s3_fold_at_open_for_write() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	for seq in 1 .. 600 {
		s2_append(mut ms, seq)
	}
	live := s2_state(ms)
	assert tr.refs_keys().len > 2
	mut rw := s2_store(tr, false)
	rw.s3_refs.fold_at = 1
	tr.reset()
	store_s3_load(mut rw) or { panic(err.msg()) }
	assert tr.ref_put == 1, 'the fold PUTs one base'
	assert tr.refs_keys().len == 0, 'old generation left: ${tr.refs_keys()}'
	assert s2_state(rw) == live
	for seq in 600 .. 620 {
		s2_append(mut rw, seq)
	}
	ro := s2_reopen(tr, true)
	assert s2_state(ro) == s2_state(rw)
}

fn s2_open_err(tr &S2Tr) string {
	mut ro := s2_store(tr, true)
	store_s3_load(mut ro) or { return err.msg() }
	return ''
}

// Only a genuine 404 ends a probe: a 403 where the log ends, or a 500 on a
// part in the middle, fails the open with the s3 fail error (#213) — never
// a shorter log.
fn test_s3_probe_ends_only_on_a_404() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	for seq in 1 .. 10 {
		s2_append(mut ms, seq) // the base, then parts 1..8
	}
	gen := tr.blobs['.cxstore-manifest'].bytestr().all_before('\n').all_after('\t').i64()
	assert s2_open_err(tr) == ''
	tr.deny_get = s3_refs_part_key(gen, 9)
	tr.deny_status = 403
	e1 := s2_open_err(tr)
	assert e1.contains('auth rejected'), 'a 403 at the end of the log: ${e1}'
	tr.deny_get = s3_refs_part_key(gen, 4)
	tr.deny_status = 500
	e2 := s2_open_err(tr)
	assert e2.contains('transport failure'), 'a 500 inside the log: ${e2}'
	tr.deny_get = s3_refs_seg_key(gen, 1, 256)
	tr.deny_status = 403
	e3 := s2_open_err(tr)
	assert e3.contains('auth rejected'), 'a 403 on the first segment probe: ${e3}'
}

// A crash between the fold's new base PUT and its purge reopens on the new
// base alone: no key of the older generation is read.
fn test_s3_crash_before_the_fold_purge_reads_only_the_new_generation() {
	mut tr := &S2Tr{}
	mut ms := s2_store(tr, false)
	for seq in 1 .. 600 {
		s2_append(mut ms, seq)
	}
	live := s2_state(ms)
	old_keys := tr.refs_keys()
	mut rw := s2_store(tr, false)
	rw.s3_refs.fold_at = 1
	tr.no_delete = true
	store_s3_load(mut rw) or { panic(err.msg()) }
	tr.no_delete = false
	assert tr.refs_keys() == old_keys, 'the purge was to fail'
	tr.reset()
	ro := s2_reopen(tr, true)
	assert s2_state(ro) == live
	old_pfx := s3_refs_gen_prefix(1)
	assert ro.s3_refs.gen == 2
	assert tr.get_keys.filter(it.starts_with(old_pfx)).len == 0, 'read the old generation: ${tr.get_keys}'
	// the writer goes on in the new generation beside the stragglers
	for seq in 600 .. 900 {
		s2_append(mut rw, seq)
	}
	assert s2_state(s2_reopen(tr, true)) == s2_state(rw)
}

// design-store110a 03:15 (d): on an ENCRYPTED s3 store (enc_key_id set, the
// EncryptingWrapper) no refs key — base, part or segment — holds an alias
// NAME, as bytes or as hex: journal alias names carry the tenant
// (entry/<tenant>/<seq>). The records stay A / X (the name's object_name
// hash) and the name objects go through the wrapper (an AEAD envelope), as
// before this change. The commit's refs bytes and requests stay flat there
// too.
const s2_enc_kek = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'

fn s2_enc_store(tr &S2Tr, read_only bool) &MemStore {
	s3be := &S3ObjectBackend{
		transport: S3Transport(tr)
	}
	kms := store_kek_kms('tenant1', '') or { panic('kms: ${err.msg()}') }
	return &MemStore{
		url:         's3://bucket/prefix'
		backend:     's3'
		is_open:     true
		read_only:   read_only
		enc_key_id:  'tenant1'
		obj_backend: cxstore.ObjectBackend(cxstore.new_encrypting_wrapper(s3be, 'tenant1', kms))
	}
}

fn s2_enc_reopen(tr &S2Tr, read_only bool) &MemStore {
	mut ms := s2_enc_store(tr, read_only)
	store_s3_load(mut ms) or { panic('reopen: ${err.msg()}') }
	return ms
}

// s2_refs_names lists every refs key whose body holds one of the names, as
// bytes or as hex.
fn s2_refs_names(tr &S2Tr, names []string) []string {
	mut out := []string{}
	for k, v in tr.blobs {
		if !s2_is_ref(k) {
			continue
		}
		s := v.bytestr()
		for n in names {
			if s.contains(n) || s.contains(n.bytes().hex()) {
				out << '${k} holds ${n}'
			}
		}
	}
	out.sort()
	return out
}

fn test_s3_encrypted_store_writes_no_alias_name_into_the_refs_keys() {
	os.setenv('CX_STORE_KEK_tenant1', s2_enc_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	names := ['entry/t/', 'head/t']
	mut tr := &S2Tr{}
	mut ms := s2_enc_store(tr, false)
	store_s3_load(mut ms) or { panic('fresh open: ${err.msg()}') }
	mut first_bytes := i64(-1)
	mut first_put := 0
	for seq in 1 .. 600 {
		tr.reset()
		s2_append(mut ms, seq)
		if seq % 97 == 0 {
			store_alias_remove(mut ms, 'entry/t/${seq - 3}')
			store_s3_flush(mut ms) or { panic(err.msg()) }
		}
		if seq == 100 || seq == 500 {
			println('[s110-s2] encrypted commit ${seq}: refs PUT ${tr.ref_put} (${tr.ref_bytes} B), GET ${tr.ref_get}, DELETE ${tr.ref_del}')
			if first_bytes < 0 {
				first_bytes = tr.ref_bytes
				first_put = tr.ref_put
			}
			assert tr.ref_put == 1 && tr.ref_put == first_put
			assert tr.ref_get == 0 && tr.ref_del == 0
			d := tr.ref_bytes - first_bytes
			assert d <= 64 && d >= -64, 'encrypted commit ${seq} PUT ${tr.ref_bytes} B, commit 100 ${first_bytes} B'
		}
	}
	segs := tr.refs_keys().filter(it.contains('/s-'))
	assert segs.len >= 1, 'no segment commit: ${segs}'
	leak := s2_refs_names(tr, names)
	assert leak.len == 0, 'alias names in plaintext at rest: ${leak#[..4]} (${leak.len})'
	live := s2_state(ms)
	// a fold at open-for-write: the new base holds no name either
	mut rw := s2_enc_store(tr, false)
	rw.s3_refs.fold_at = 1
	tr.reset()
	store_s3_load(mut rw) or { panic(err.msg()) }
	assert tr.ref_put == 1, 'the fold PUTs one base'
	assert tr.refs_keys().len == 0, 'old generation left: ${tr.refs_keys()}'
	assert s2_state(rw) == live
	for seq in 600 .. 620 {
		s2_append(mut rw, seq)
	}
	leak2 := s2_refs_names(tr, names)
	assert leak2.len == 0, 'alias names in plaintext at rest after the fold: ${leak2#[..4]} (${leak2.len})'
	ro := s2_enc_reopen(tr, true)
	assert s2_state(ro) == s2_state(rw)
	// the name objects stay envelopes: no object key holds a name either
	for k, v in tr.blobs {
		if k.starts_with('objects/') {
			assert !v.bytestr().contains('entry/t/'), 'plaintext name in ${k}'
		}
	}
}
