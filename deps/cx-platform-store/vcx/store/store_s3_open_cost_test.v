module store

import code {
	caps_set_all,
}

import cx
import cxstore
import os
import strings
import sync
import time

// cx-platform-store#115: what a fresh session's OPEN of an s3 journal costs
// must not grow with the entries stored, beyond the refs log's own base +
// segments + parts. This test writes journal-shaped commits (the entry doc
// under its entry/<seq> alias, the head doc under the head alias, one flush)
// through the real verbs over an in-memory transport that counts every
// request, then opens the bucket in a fresh MemStore through the real load
// path (store_s3_load + store_register) and reads the open's requests by
// class: objects/, .cxstore-lineage/, the refs keys, LIST calls, and the
// most GETs any one key received.
//
// Points: 100 and 1,000 commits (S115_COMMITS=10000 adds the 10,000th).
//
// This file asserts the objects/ side: an open fetches no object, a read
// fetches its own doc's objects and no more, and what the open used to catch
// (a corrupt object, a denied or failed fetch) is the read's error, each as
// its cause. The lineage keys, the LIST and the total are printed here and
// asserted by the lineage log's own test.

@[heap]
struct OpenCountTransport {
mut:
	blobs    map[string][]u8
	counting bool
	get_obj  int
	get_lin  int
	get_refs int
	get_else int
	lin_byte int // bytes of the .cxstore-lineage/ bodies fetched (cx-platform-store#135)
	head     int
	put      int
	lists    int
	per_key  map[string]int
	answer   map[string]int // key -> the status a GET of it answers (0 = no answer)
}

fn (t &OpenCountTransport) fetch(method string, key string) (int, []u8, bool) {
	mut mt := unsafe { &OpenCountTransport(t) }
	match method {
		'HEAD' {
			if t.counting {
				mt.head++
			}
			return if key in t.blobs { 200 } else { 404 }, []u8{}, true
		}
		'GET' {
			if st := t.answer[key] {
				return st, []u8{}, st != 0
			}
			if t.counting {
				if key.starts_with('objects/') {
					mt.get_obj++
				} else if key.starts_with('.cxstore-lineage/') {
					mt.get_lin++
					mt.lin_byte += (t.blobs[key] or { []u8{} }).len
				} else if key.starts_with('.cxstore-refs/') || key == '.cxstore-manifest' {
					mt.get_refs++
				} else {
					mt.get_else++
				}
				mt.per_key[key]++
			}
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

fn (mut t OpenCountTransport) store(key string, body []u8) (int, bool) {
	if t.counting {
		t.put++
	}
	t.blobs[key] = body.clone()
	return 200, true
}

fn (mut t OpenCountTransport) remove(key string) (int, bool) {
	t.blobs.delete(key)
	return 204, true
}

fn (t &OpenCountTransport) keys() []string {
	if t.counting {
		mut mt := unsafe { &OpenCountTransport(t) }
		mt.lists++
	}
	return t.blobs.keys()
}

// cx-platform-store#119: the LIST that says whether it answered (counted as keys())
fn (t &OpenCountTransport) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

fn (mut t OpenCountTransport) start() {
	t.counting = true
	t.get_obj = 0
	t.get_lin = 0
	t.get_refs = 0
	t.get_else = 0
	t.lin_byte = 0
	t.head = 0
	t.put = 0
	t.lists = 0
	t.per_key = map[string]int{}
}

fn s115_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn s115_open(t &OpenCountTransport, read_only bool) cx.Node {
	return s115_open_at(t, read_only, 0)
}

// s115_open_at opens with the fold bound lowered to fold_at segments /
// rollups (0 = the product's s3_refs_fold_segs; cx-platform-store#168)
fn s115_open_at(t &OpenCountTransport, read_only bool, fold_at int) cx.Node {
	caps_set_all()
	mut ms := &MemStore{
		s3_refs:     S3RefsState{
			fold_at: fold_at
		}
		url:         's3://bucket/open'
		backend:     's3'
		encoding:    'cxbin'
		compression: 'none'
		read_only:   read_only
		is_open:     true
		op_lock:     sync.new_mutex()
		obj_backend: cxstore.ObjectBackend(&S3ObjectBackend{
			transport: S3Transport(t)
		})
	}
	store_s3_load(mut ms) or { panic('s3 load: ${err.msg()}') }
	id := store_register(ms)
	return store_handle_element(id, ms)
}

fn s115_ms(n cx.Node) &MemStore {
	mut id := 0
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'handle' {
				id = cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return store_lookup(id) or { panic('handle ${id} not registered') }
}

fn s115_put(h cx.Node, text string) string {
	r := s115_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

// s115_append is one journal append: two docs, two aliases, ONE flush. It
// returns the entry doc's address.
fn s115_append(h cx.Node, seq int, payload string) string {
	mut ms := s115_ms(h)
	store_flush_hold(mut ms)
	eh := s115_put(h, '[entry [seq ${seq}] [tenant "t"] [payload "${payload}-${seq}"]]')
	s115_call('store-set-alias', [h, store_str('entry/t/${seq}'), store_str(eh)])
	hh := s115_put(h, '[head [seq ${seq}] [hash "${eh}"]]')
	s115_call('store-set-alias', [h, store_str('head/t'), store_str(hh)])
	store_flush_release(mut ms) or { panic('flush ${seq}: ${err.msg()}') }
	return eh
}

// s135_phase prints one wall line of a phase (cx-platform-store#135): printing
// only, it asserts nothing
fn s135_phase(name string, sw time.StopWatch) {
	s115_note('[s135 phase] ${name} ${f64(sw.elapsed().microseconds()) / 1000.0:.3f}')
}

fn s115_err_code(n cx.Node) string {
	if n.is_element() && n.element().name == 'err' {
		return n.element().attr('code')
	}
	return ''
}

struct OpenCost {
	n        int
	mode     string
	keys     int
	get_obj  int
	get_lin  int
	get_refs int
	get_else int
	lists    int
	head     int
	put      int
	max_key  int
	twice    int
}

fn (c OpenCost) total() int {
	return c.get_obj + c.get_lin + c.get_refs + c.get_else
}

fn s115_measure(mut tr OpenCountTransport, n int, read_only bool) OpenCost {
	tr.start()
	sw := time.new_stopwatch()
	h := s115_open(tr, read_only)
	s135_phase('plaintext open ${if read_only { 'read-only' } else { 'for-write' }} after ${n} commits',
		sw)
	tr.counting = false
	mut mx := 0
	mut twice := 0
	for _, v in tr.per_key {
		if v > mx {
			mx = v
		}
		if v > 1 {
			twice++
		}
	}
	c := OpenCost{
		n:        n
		mode:     if read_only { 'read-only' } else { 'for-write' }
		keys:     tr.blobs.len
		get_obj:  tr.get_obj
		get_lin:  tr.get_lin
		get_refs: tr.get_refs
		get_else: tr.get_else
		lists:    tr.lists
		head:     tr.head
		put:      tr.put
		max_key:  mx
		twice:    twice
	}
	s115_call('store-close', [h])
	println('[s115] open ${c.mode} after ${c.n} commits (${c.keys} keys): GET ${c.total()} = objects ${c.get_obj} + lineage ${c.get_lin} + refs ${c.get_refs} + other ${c.get_else} | LIST calls ${c.lists} | HEAD ${c.head} PUT ${c.put} | most GETs of one key ${c.max_key}, keys read more than once ${c.twice}')
	return c
}

fn test_s3_open_fetches_no_object() {
	mut tr := &OpenCountTransport{}
	payload := 'x'.repeat(1000)
	mut points := [100, 1000]
	if os.getenv('S115_COMMITS') == '10000' {
		points << 10000
	}
	mut costs := []OpenCost{}
	mut reads := []int{}
	mut seq := 0
	mut mid := ''
	mut h := s115_open(tr, false)
	for p in points {
		mut sw := time.new_stopwatch()
		for seq < p {
			seq++
			eh := s115_append(h, seq, payload)
			if seq == 50 {
				mid = eh
			}
		}
		s135_phase('plaintext appends to ${seq}', sw)
		s115_call('store-close', [h])
		// read-only first: it writes nothing, so the for-write open that
		// follows reads the same bucket
		costs << s115_measure(mut tr, seq, true)
		costs << s115_measure(mut tr, seq, false)
		// one read after a fresh open: the entry written at commit 50
		sw = time.new_stopwatch()
		h = s115_open(tr, true)
		s135_phase('plaintext open read-only (lookup) after ${seq} commits', sw)
		tr.start()
		sw = time.new_stopwatch()
		got := s115_call('store-get-doc-text', [h, store_str(mid)])
		s135_phase('plaintext lookup of entry 50 after ${seq} commits', sw)
		tr.counting = false
		assert s115_err_code(got) == '', 'read of entry 50 after ${seq} commits: ${got}'
		println('[s115] read of one entry after ${seq} commits: objects GET ${tr.get_obj}, other GET ${tr.get_lin +
			tr.get_refs + tr.get_else}, LIST calls ${tr.lists}')
		assert tr.get_lin + tr.get_refs + tr.get_else == 0 && tr.lists == 0, 'a read asks only for objects'
		reads << tr.get_obj
		s115_call('store-close', [h])
		sw = time.new_stopwatch()
		h = s115_open(tr, false)
		s135_phase('plaintext open for-write (next appends) after ${seq} commits', sw)
	}
	for c in costs {
		assert c.get_obj == 0, 'open ${c.mode} after ${c.n} commits sent ${c.get_obj} GETs on objects/: no object is fetched before a read asks for it (cx-platform-store#115)'
	}
	for i, r in reads {
		assert r > 0, 'the read fetched its objects'
		assert r == reads[0], 'a read of the same entry sent ${r} object GETs after ${points[i]} commits, ${reads[0]} after ${points[0]}: a read fetches its own doc and no more'
	}
}

// What the open's pre-check used to catch is now the read's error, each as
// its cause: a corrupt object is CXER1120 at the read of ITS doc and no
// other; a denied fetch is CXER1131 and a fetch with no answer CXER1101
// (store_s3_fail_err, #213) — never corruption, never absence.
fn test_s3_object_faults_are_the_reads_error_not_the_opens() {
	mut tr := &OpenCountTransport{}
	mut h := s115_open(tr, false)
	mut hashes := []string{}
	for seq in 1 .. 6 {
		hashes << s115_append(h, seq, 'p')
	}
	bad := hashes[2]
	root := s115_ms(h).obj_roots[bad] or { panic('no root') }
	key := s3_obj_key(root)
	good_bytes := tr.blobs[key].clone()
	s115_call('store-close', [h])

	// corrupt: the bytes no longer hash to the key
	tr.blobs[key] = 'corrupted'.bytes()
	h = s115_open(tr, true)
	for hh in hashes {
		got := s115_call('store-get-doc-text', [h, store_str(hh)])
		if hh == bad {
			assert s115_err_code(got) == 'cx-err:CXER1120', 'read of the corrupted doc: ${got}'
		} else {
			assert s115_err_code(got) == '', 'read of an intact doc beside the corrupted one: ${got}'
		}
	}
	s115_call('store-close', [h])
	tr.blobs[key] = good_bytes

	// denied, throttled, no answer: the open still succeeds, the read says why
	for st, want in {
		403: 'cx-err:CXER1131'
		0:   'cx-err:CXER1101'
	} {
		tr.answer[key] = st
		h = s115_open(tr, true)
		got := s115_call('store-get-doc-text', [h, store_str(bad)])
		assert s115_err_code(got) == want, 'read of a doc whose object fetch answered ${st}: ${got}'
		got2 := s115_call('store-get-doc', [h, store_str(bad)])
		assert s115_err_code(got2) == want, 'get-doc of a doc whose object fetch answered ${st}: ${got2}'
		ok := s115_call('store-get-doc-text', [h, store_str(hashes[0])])
		assert s115_err_code(ok) == '', 'read of another doc while one key answers ${st}: ${ok}'
		s115_call('store-close', [h])
		tr.answer.delete(key)
	}
	h = s115_open(tr, true)
	back := s115_call('store-get-doc-text', [h, store_str(bad)])
	assert s115_err_code(back) == '', 'the doc reads again once its object answers: ${back}'
	s115_call('store-close', [h])
}

// ── cx-platform-store#115 S3: encrypted stores, erased tombstones ──────────
//
// An ENCRYPTED store keeps A / X alias records (the name's hash; the name is
// an AEAD envelope under objects/) and every store keeps E records naming a
// tombstone object. The open reads neither: a lookup by name hashes the name
// (no GET), a listing of names fetches each live name once, a read of erased
// state fetches that one tombstone. A wrong KEK still fails the OPEN — by one
// sealed check value beside the marker (outside objects/), not by a doc.

const s115_kek = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'
const s115_check_key = '.cxstore-encryption-check'
const s115_bad_kek = 'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff'

fn s115_open_enc(t &OpenCountTransport, read_only bool, key_id string) !cx.Node {
	caps_set_all()
	s3be := &S3ObjectBackend{
		transport: S3Transport(t)
	}
	mut ob := cxstore.ObjectBackend(s3be)
	if key_id != '' {
		kms := store_kek_kms(key_id, '')!
		ob = cxstore.ObjectBackend(cxstore.new_encrypting_wrapper(s3be, key_id, kms))
	}
	mut ms := &MemStore{
		url:         's3://bucket/open'
		backend:     's3'
		encoding:    'cxbin'
		compression: 'none'
		read_only:   read_only
		is_open:     true
		op_lock:     sync.new_mutex()
		enc_key_id:  key_id
		obj_backend: ob
	}
	store_s3_load(mut ms)!
	id := store_register(ms)
	return store_handle_element(id, ms)
}

// s115_note prints a measured line and, with S115_OUT set, appends it there
// (a passing suite run swallows stdout; the READY quotes this file)
fn s115_note(line string) {
	println(line)
	out := os.getenv('S115_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn s115_enc(t &OpenCountTransport, read_only bool) cx.Node {
	return s115_open_enc(t, read_only, 'tenant1') or { panic('encrypted s3 load: ${err.msg()}') }
}

fn s115_str(n cx.Node) string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	return ''
}

fn s115_alias_count(n cx.Node) int {
	if n.is_element() && n.element().name != 'err' {
		return n.element().items.filter(it.is_element()).len
	}
	return -1
}

fn s115_name_key(name string) string {
	return s3_obj_key(cxstore.object_name(name.bytes()))
}

// objects/ GET = 0 at an encrypted open (read-only and for-write) at 100 and
// 10,000 commits; a lookup by name sends no GET of a name object; a listing
// fetches each live name once and answers every alias.
fn test_s3_encrypted_open_fetches_no_object() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	mut tr := &OpenCountTransport{}
	mut points := [100]
	if os.getenv('S115_COMMITS') == '10000' {
		points << 10000
	}
	mut seq := 0
	mut mid := ''
	mut h := s115_enc(tr, false)
	for p in points {
		mut sw := time.new_stopwatch()
		for seq < p {
			seq++
			eh := s115_append(h, seq, 'p')
			if seq == 50 {
				mid = eh
			}
		}
		s135_phase('encrypted appends to ${seq}', sw)
		s115_call('store-close', [h])
		for ro in [true, false] {
			tr.start()
			sw = time.new_stopwatch()
			hh := s115_enc(tr, ro)
			s135_phase('encrypted open ${if ro { 'read-only' } else { 'for-write' }} after ${seq} commits',
				sw)
			tr.counting = false
			s115_note('[s115 S3] encrypted open ${if ro { 'read-only' } else { 'for-write' }} after ${seq} commits: objects GET ${tr.get_obj}, refs ${tr.get_refs}, lineage ${tr.get_lin}, other ${tr.get_else}, PUT ${tr.put}')
			assert tr.get_obj == 0, 'encrypted open (${ro}) after ${seq} commits sent ${tr.get_obj} GETs on objects/ (cx-platform-store#115 S3)'
			s115_call('store-close', [hh])
		}
		sw = time.new_stopwatch()
		h = s115_enc(tr, true)
		s135_phase('encrypted open read-only (lookups) after ${seq} commits', sw)
		tr.start()
		sw = time.new_stopwatch()
		got := s115_call('store-get-alias', [h, store_str('entry/t/50')])
		head := s115_call('store-get-alias', [h, store_str('head/t')])
		miss := s115_call('store-get-alias', [h, store_str('entry/t/0')])
		s135_phase('encrypted lookups by name after ${seq} commits', sw)
		tr.counting = false
		s115_note('[s115 S3] lookups by name after ${seq} commits: objects GET ${tr.get_obj}')
		assert s115_str(got) == mid, 'alias entry/t/50 after an encrypted open: ${got}'
		assert s115_str(head) != '', 'alias head/t after an encrypted open: ${head}'
		assert s115_str(miss) == '', 'an absent alias stays absent: ${miss}'
		assert tr.get_obj == 0, 'a lookup by name sent ${tr.get_obj} GETs of name objects'
		tr.start()
		sw = time.new_stopwatch()
		txt := s115_call('store-get-doc-text', [h, store_str(mid)])
		s135_phase('encrypted lookup of entry 50 after ${seq} commits', sw)
		tr.counting = false
		assert s115_err_code(txt) == '' && s115_str(txt).contains('[seq 50]'), 'read of entry 50: ${txt}'
		tr.start()
		sw = time.new_stopwatch()
		all := s115_call('store-list-aliases', [h])
		s135_phase('encrypted listing of names after ${seq} commits', sw)
		tr.counting = false
		s115_note('[s115 S3] listing of names after ${seq} commits: objects GET ${tr.get_obj}, aliases ${s115_alias_count(all)}')
		assert s115_alias_count(all) == seq + 1, 'listing answers every alias: ${s115_alias_count(all)} of ${seq + 1}'
		assert tr.get_obj == seq + 1, 'a listing fetches each live name once: ${tr.get_obj} GETs for ${seq + 1} names'
		s115_call('store-close', [h])
		sw = time.new_stopwatch()
		h = s115_enc(tr, false)
		s135_phase('encrypted open for-write (next appends) after ${seq} commits', sw)
	}
	s115_call('store-close', [h])
	// no name in any key or in a refs body at rest
	for k, v in tr.blobs {
		assert !k.contains('entry/t/') && !k.contains('head/t'), 'a name in a key: ${k}'
		if k == '.cxstore-manifest' || k.starts_with('.cxstore-refs/') {
			assert !v.bytestr().contains('entry/t/'), 'a name in ${k}'
		}
	}
}

// The KEK is checked at the open by ONE GET outside objects/; a wrong KEK
// fails the open with no object fetched. A store written before the check
// value existed verifies by ONE doc object, and an open-for-write writes it.
fn test_s3_encrypted_kek_check_value() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	mut tr := &OpenCountTransport{}
	mut h := s115_enc(tr, false)
	for seq in 1 .. 6 {
		s115_append(h, seq, 'k')
	}
	s115_call('store-close', [h])
	check := tr.blobs[s115_check_key] or { panic('a fresh encrypted store writes its check value') }
	assert !check.bytestr().contains('keyed'), 'the check value is sealed'
	assert (tr.blobs[s3_encryption_marker_key] or { []u8{} }).bytestr() == 'keyed', 'the marker bytes stay keyed'

	// wrong KEK, check value present: the open fails, no object fetched
	os.setenv('CX_STORE_KEK_tenant1', s115_bad_kek, true)
	for ro in [true, false] {
		tr.start()
		if _ := s115_open_enc(tr, ro, 'tenant1') {
			assert false, 'a wrong KEK must fail the open (read-only ${ro})'
		}
		tr.counting = false
		assert tr.get_obj == 0, 'the wrong-KEK open fetched ${tr.get_obj} objects'
		assert tr.put == 0, 'the wrong-KEK open wrote ${tr.put} keys'
	}

	// a store without the check value: one object GET verifies the KEK
	tr.blobs.delete(s115_check_key)
	tr.start()
	if _ := s115_open_enc(tr, true, 'tenant1') {
		assert false, 'a wrong KEK must fail the open of a store without a check value'
	}
	tr.counting = false
	assert tr.get_obj == 1, 'without a check value the open verifies by ONE object: ${tr.get_obj}'
	assert s115_check_key !in tr.blobs, 'a failed open writes no check value'
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	tr.start()
	h = s115_enc(tr, true)
	tr.counting = false
	s115_note('[s115 S3] read-only open without a check value: objects GET ${tr.get_obj}, other GET ${tr.get_else}, PUT ${tr.put}')
	assert tr.get_obj == 1, 'read-only open without a check value: ${tr.get_obj} object GETs'
	assert s115_check_key !in tr.blobs, 'a read-only open writes nothing'
	s115_call('store-close', [h])
	tr.start()
	h = s115_enc(tr, false)
	tr.counting = false
	s115_note('[s115 S3] for-write open without a check value: objects GET ${tr.get_obj}, other GET ${tr.get_else}, PUT ${tr.put}')
	assert tr.get_obj == 1, 'for-write open without a check value: ${tr.get_obj} object GETs'
	assert s115_check_key in tr.blobs, 'an open-for-write writes the check value'
	s115_call('store-close', [h])
	tr.start()
	h = s115_enc(tr, true)
	tr.counting = false
	s115_note('[s115 S3] read-only open with the check value: objects GET ${tr.get_obj}, other GET ${tr.get_else} (marker + check value)')
	assert tr.get_obj == 0, 'with the check value written the open fetches no object: ${tr.get_obj}'
	s115_call('store-close', [h])

	// a check value that does not authenticate (tampered) fails the open
	mut bad := (tr.blobs[s115_check_key] or { panic('no check') }).clone()
	bad[bad.len - 1] ^= 0x01
	tr.blobs[s115_check_key] = bad
	if _ := s115_open_enc(tr, true, 'tenant1') {
		assert false, 'a tampered check value must fail the open'
	}
	// a denied check-value read is the open's auth error, not a KEK verdict
	tr.blobs.delete(s115_check_key)
	tr.answer[s115_check_key] = 403
	if _ := s115_open_enc(tr, true, 'tenant1') {
		assert false, 'a denied check-value read must fail the open'
	} else {
		assert err.msg().contains('403'), 'a denied check-value read names its status: ${err.msg()}'
	}
	tr.answer.delete(s115_check_key)
}

// A store holding erased docs opens with objects/ GET = 0 (plaintext and
// encrypted); a read of an erased doc fetches its one tombstone and answers
// it; a fault on that fetch is the read's cause.
fn test_s3_erased_open_fetches_no_object() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	for key_id in ['', 'tenant1'] {
		mut tr := &OpenCountTransport{}
		mut h := s115_open_enc(tr, false, key_id) or { panic(err) }
		mut hashes := []string{}
		for seq in 1 .. 21 {
			hashes << s115_append(h, seq, 'e')
		}
		mut ms := s115_ms(h)
		mut tombs := map[string]string{}
		for i in [3, 7, 11] {
			tomb := '[erased [root "r${i}"] [by "test"] [seq ${i}]]'
			tombs[hashes[i]] = tomb
			assert store_erase_doc_local(mut ms, hashes[i], tomb)
		}
		store_s3_flush(mut ms) or { panic(err) }
		s115_call('store-close', [h])
		for ro in [true, false] {
			tr.start()
			hh := s115_open_enc(tr, ro, key_id) or { panic(err) }
			tr.counting = false
			s115_note('[s115 S3] open (${if key_id == '' { 'plaintext' } else { 'encrypted' }}, ${if ro { 'read-only' } else { 'for-write' }}) of a store holding 3 erased docs: objects GET ${tr.get_obj}')
			assert tr.get_obj == 0, 'open (${key_id}, ro ${ro}) of a store holding erased docs sent ${tr.get_obj} object GETs'
			s115_call('store-close', [hh])
		}
		h = s115_open_enc(tr, true, key_id) or { panic(err) }
		erased := hashes[7]
		tr.start()
		got := s115_call('store-get-doc-text', [h, store_str(erased)])
		tr.counting = false
		assert s115_str(got).contains('[seq 7]'), 'get-doc-text of an erased doc answers its tombstone: ${got}'
		s115_note('[s115 S3] read of one erased doc (${if key_id == '' { 'plaintext' } else { 'encrypted' }}): objects GET ${tr.get_obj}')
		assert tr.get_obj == 1, 'a read of erased state fetches its one tombstone: ${tr.get_obj}'
		node := s115_call('store-get-doc', [h, store_str(hashes[3])])
		assert node.is_element() && node.element().name == 'erased', 'get-doc of an erased doc: ${node}'
		live := s115_call('store-get-doc-text', [h, store_str(hashes[4])])
		assert s115_err_code(live) == '' && s115_str(live).contains('[seq 5]'), 'a live doc beside erased ones: ${live}'
		s115_call('store-close', [h])

		tkey := s3_obj_key(cxstore.object_name(tombs[hashes[11]].bytes()))
		for st, want in {
			403: 'cx-err:CXER1131'
			429: 'cx-err:CXER1132'
			503: 'cx-err:CXER1101'
			0:   'cx-err:CXER1101'
		} {
			tr.answer[tkey] = st
			h = s115_open_enc(tr, true, key_id) or { panic('open with a tombstone fetch answering ${st}: ${err.msg()}') }
			bad := s115_call('store-get-doc-text', [h, store_str(hashes[11])])
			assert s115_err_code(bad) == want, 'erased read whose tombstone fetch answered ${st} (${key_id}): ${bad}'
			bad2 := s115_call('store-get-doc', [h, store_str(hashes[11])])
			assert s115_err_code(bad2) == want, 'get-doc of erased state whose fetch answered ${st} (${key_id}): ${bad2}'
			ok := s115_call('store-get-doc-text', [h, store_str(hashes[3])])
			assert s115_str(ok).contains('[seq 3]'), 'another tombstone reads while one answers ${st}: ${ok}'
			s115_call('store-close', [h])
			tr.answer.delete(tkey)
		}
		// a corrupt tombstone object is corruption at its read
		good := tr.blobs[tkey].clone()
		tr.blobs[tkey] = 'corrupted'.bytes()
		h = s115_open_enc(tr, true, key_id) or { panic(err) }
		cor := s115_call('store-get-doc-text', [h, store_str(hashes[11])])
		assert s115_err_code(cor) == 'cx-err:CXER1120', 'a corrupt tombstone object (${key_id}): ${cor}'
		s115_call('store-close', [h])
		tr.blobs[tkey] = good

		// a for-write open, a fold of the base and a reopen keep every tombstone
		h = s115_open_enc(tr, false, key_id) or { panic(err) }
		mut wms := s115_ms(h)
		mut cbe := store_s3_concrete(mut wms) or { panic('no s3 backend') }
		store_s3_refs_put_base(mut wms, mut cbe) or { panic(err) }
		s115_call('store-close', [h])
		h = s115_open_enc(tr, true, key_id) or { panic(err) }
		for eh, tomb in tombs {
			t := s115_call('store-get-doc-text', [h, store_str(eh)])
			assert s115_str(t) == tomb, 'tombstone after a base fold (${key_id}): ${t}'
		}
		all := s115_call('store-list-aliases', [h])
		assert s115_alias_count(all) == 21, 'aliases after a base fold (${key_id}): ${s115_alias_count(all)}'
		s115_call('store-close', [h])
	}
}

// A listing of names on an encrypted store reads each name object; a fault
// on one is the listing's cause, never a shorter list. Lookups by name do
// not read it.
fn test_s3_encrypted_name_listing_faults() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	mut tr := &OpenCountTransport{}
	mut h := s115_enc(tr, false)
	mut hashes := []string{}
	for seq in 1 .. 6 {
		hashes << s115_append(h, seq, 'n')
	}
	s115_call('store-close', [h])
	nkey := s115_name_key('entry/t/3')
	assert nkey in tr.blobs, 'the encrypted store holds the name object'
	for st, want in {
		403: 'cx-err:CXER1131'
		429: 'cx-err:CXER1132'
		503: 'cx-err:CXER1101'
		0:   'cx-err:CXER1101'
	} {
		tr.answer[nkey] = st
		h = s115_enc(tr, true)
		got := s115_call('store-get-alias', [h, store_str('entry/t/3')])
		assert s115_str(got) == hashes[2], 'a lookup by name reads no name object (fetch answers ${st}): ${got}'
		all := s115_call('store-list-aliases', [h])
		assert s115_err_code(all) == want, 'a listing whose name fetch answered ${st}: ${all}'
		s115_call('store-close', [h])
		tr.answer.delete(nkey)
	}
	good := tr.blobs[nkey].clone()
	mut bad := good.clone()
	bad[bad.len - 1] ^= 0x01
	tr.blobs[nkey] = bad
	h = s115_enc(tr, true)
	cor := s115_call('store-list-aliases', [h])
	assert s115_err_code(cor) == 'cx-err:CXER1120', 'a listing over a corrupt name object: ${cor}'
	s115_call('store-close', [h])
	tr.blobs[nkey] = good

	// a write after an open sees every alias: set, remove, reopen, list
	h = s115_enc(tr, false)
	s115_call('store-delete-alias', [h, store_str('entry/t/2')])
	s115_call('store-set-alias', [h, store_str('extra'), store_str(hashes[0])])
	s115_call('store-close', [h])
	h = s115_enc(tr, true)
	all := s115_call('store-list-aliases', [h])
	assert s115_alias_count(all) == 6, 'aliases after a delete and a set past a lazy open: ${s115_alias_count(all)}'
	gone := s115_call('store-get-alias', [h, store_str('entry/t/2')])
	assert s115_str(gone) == '', 'a deleted alias stays deleted: ${gone}'
	ex := s115_call('store-get-alias', [h, store_str('extra')])
	assert s115_str(ex) == hashes[0], 'a new alias: ${ex}'
	s115_call('store-close', [h])
}

// ── cx-platform-store#115 S3: the object wire's erased guard ───────────────
//
// The open leaves an E record's tombstone unread, so the erased roots it
// names are not known until something reads them. The object wire
// (objects-get / objects-have, store_xsp_serve.v) must never serve the bytes
// of an erased doc's former root: it reads the tombstones first, and when a
// tombstone answers 403 or nothing it refuses (objects-get: an error, no
// bytes; objects-have: MISSING) — fail-closed, never the root's bytes. Driven
// through the real verb dispatch on an established connection.

fn s115_wire(h cx.Node) (&StoreXspServer, int) {
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
	srv.next_conn++
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:          id
		out:         chan &SxOutFrame{cap: 1024}
		open:        true
		established: true
		principal:   'did:key:s115'
		mount:       'main'
	}
	return srv, id
}

fn s115_wire_call(mut srv StoreXspServer, conn int, req_text string) string {
	doc := cx.parse(req_text) or { panic('req parse: ${err.msg()}') }
	mut c := srv.conns[conn] or { panic('conn') }
	sx_dispatch_verb_locked(mut srv, mut c, 1, doc.elements[0].element())
	mut outp := ''
	for {
		mut b := []u8{}
		if !sx_out_try_pop(c, mut b) {
			break
		}
		outp += b.bytestr() + '\n'
	}
	return outp
}

fn s115_mh(digest []u8) string {
	return (cx.cx_multihash_encode('sha2-256', digest) or { panic('mh') }).hex()
}

fn test_s3_erased_guard_object_wire_fails_closed() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	for key_id in ['', 'tenant1'] {
		kind := if key_id == '' { 'plaintext' } else { 'encrypted' }
		mut tr := &OpenCountTransport{}
		mut h := s115_open_enc(tr, false, key_id) or { panic(err) }
		mut hashes := []string{}
		for seq in 1 .. 7 {
			hashes << s115_append(h, seq, 'w')
		}
		mut ms := s115_ms(h)
		doomed := hashes[2]
		live := hashes[4]
		eroot := (store_root(ms, doomed) or { panic('no root for ${doomed}') }).clone()
		lroot := (store_root(ms, live) or { panic('no root for ${live}') }).clone()
		tomb := store_erase_tombstone(doomed, eroot, '2026-12-03T00:00:00Z', 'test', 'test',
			's115')
		assert store_erase_doc_local(mut ms, doomed, tomb)
		store_s3_flush(mut ms) or { panic(err) }
		s115_call('store-close', [h])
		// the erased root's bytes await reclamation: still in the bucket, so
		// only the guard keeps them off the wire
		assert s3_obj_key(eroot) in tr.blobs, '${kind}: the erased root object is still stored'
		emh := s115_mh(eroot)
		lmh := s115_mh(lroot)
		get_e := '[objects-get [o h::bytes=0x${emh}]]'
		get_both := '[objects-get [o h::bytes=0x${emh}] [o h::bytes=0x${lmh}]]'
		have_e := '[objects-have [o h::bytes=0x${emh}]]'

		// control: the tombstone answers — erased=true, never bytes; the live
		// root is served beside it; objects-have counts the erased root MISSING
		h = s115_open_enc(tr, true, key_id) or { panic(err) }
		assert s115_ms(h).erased_lazy.len == 1, '${kind}: the open leaves the tombstone unread'
		mut srv, conn := s115_wire(h)
		ok := s115_wire_call(mut srv, conn, get_both)
		assert ok.contains('erased=true'), '${kind}: objects-get of an erased root: ${ok}'
		assert ok.count('[bytes::bytes') == 1, '${kind}: only the live root is served: ${ok}'
		hv := s115_wire_call(mut srv, conn, have_e)
		assert hv.contains(emh), '${kind}: objects-have counts an erased root MISSING: ${hv}'
		s115_call('store-close', [h])

		// the tombstone answers 403 / nothing / 503: the guard cannot be read,
		// the wire refuses — no bytes of the erased root, objects-have MISSING
		tkey := s3_obj_key(cxstore.object_name(tomb.bytes()))
		assert tkey in tr.blobs, '${kind}: tombstone object stored'
		for st in [403, 0, 503] {
			tr.answer[tkey] = st
			h = s115_open_enc(tr, true, key_id) or {
				panic('${kind}: open with a tombstone answering ${st}: ${err.msg()}')
			}
			mut srv2, conn2 := s115_wire(h)
			g := s115_wire_call(mut srv2, conn2, get_e)
			s115_note('[s115 S3] ${kind} objects-get of an erased root, tombstone answering ${st}: ${g.trim_space()}')
			assert !g.contains('[bytes::bytes'), '${kind}: objects-get served bytes with the tombstone answering ${st}: ${g}'
			assert !g.contains('get-result'), '${kind}: objects-get answered a result with the tombstone answering ${st}: ${g}'
			assert g.contains('CXER1101'), '${kind}: objects-get refuses (CXER1101) with the tombstone answering ${st}: ${g}'
			gb := s115_wire_call(mut srv2, conn2, get_both)
			assert !gb.contains('[bytes::bytes'), '${kind}: objects-get of erased + live served bytes with the tombstone answering ${st}: ${gb}'
			hh := s115_wire_call(mut srv2, conn2, have_e)
			assert hh.contains(emh), '${kind}: objects-have answers the erased root MISSING with the tombstone answering ${st}: ${hh}'
			s115_call('store-close', [h])
			tr.answer.delete(tkey)
		}
	}
}

// cx-platform-store#135 (DESIGN-135 S3): one content written twice through
// the same transport — plaintext and encrypted, the same payload, the same
// commits — then a read-only open of each, best of 3, alternating. The bar:
// the encrypted open within 2.0x of the plaintext one at 10,000 commits
// (S115_COMMITS=10000). At the default 100 commits the opens are too short
// to rate: the line is printed, nothing asserted.
fn s135_open_ms(mut tr OpenCountTransport, encrypted bool) (f64, int, int) {
	tr.start()
	sw := time.new_stopwatch()
	h := if encrypted { s115_enc(tr, true) } else { s115_open(tr, true) }
	ms := f64(sw.elapsed().microseconds()) / 1000.0
	tr.counting = false
	s115_call('store-close', [h])
	return ms, tr.get_lin, tr.lin_byte
}

fn test_s3_encrypted_open_within_2x() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	n := if os.getenv('S115_COMMITS') == '10000' { 10000 } else { 100 }
	payload := 'p'
	mut tp := &OpenCountTransport{}
	mut te := &OpenCountTransport{}
	// one store at a time (the two share the bucket url)
	hp := s115_open(tp, false)
	for seq in 1 .. n + 1 {
		s115_append(hp, seq, payload)
	}
	s115_call('store-close', [hp])
	he := s115_enc(te, false)
	for seq in 1 .. n + 1 {
		s115_append(he, seq, payload)
	}
	s115_call('store-close', [he])
	mut best_p := f64(-1)
	mut best_e := f64(-1)
	mut lin_p := 0
	mut lin_e := 0
	mut lb_p := 0
	mut lb_e := 0
	for _ in 0 .. 3 {
		mp, gp, bp := s135_open_ms(mut tp, false)
		me, ge, be := s135_open_ms(mut te, true)
		if best_p < 0 || mp < best_p {
			best_p = mp
		}
		if best_e < 0 || me < best_e {
			best_e = me
		}
		lin_p, lb_p = gp, bp
		lin_e, lb_e = ge, be
	}
	ratio := if best_p > 0 { best_e / best_p } else { f64(0) }
	s115_note('[s135] open after ${n} commits: plaintext ${best_p:.3f} encrypted ${best_e:.3f} ratio ${ratio:.2f}')
	s115_note('[s135] lineage fetched by one open after ${n} commits: plaintext ${lin_p} GETs ${lb_p} bytes, encrypted ${lin_e} GETs ${lb_e} bytes')
	if n == 10000 {
		assert ratio <= 2.0, 'an encrypted read-only open after ${n} commits takes ${best_e:.3f} ms, ${ratio:.2f}x the plaintext open (${best_p:.3f} ms); the bar is 2.0x (cx-platform-store#135)'
	}
}

// cx-platform-store#168: the open-for-write that folds the lineage after
// 10,000 commits took 123 s on x86-64 and 46 s on arm64 against a read-only
// open of 0.5 s / 0.34 s: store_s3_lineage_full_bytes built the full object's
// body by `+=`, a copy of the whole text so far per record. One store, n
// commits, the read-only open best of 3, then the one open-for-write that
// folds (it must fold: the lineage moves to the next generation). The bar:
// the folding open within 2.0x of the read-only open at 10,000 commits
// (S115_COMMITS=10000). At the default 200 commits the fold bound is lowered
// to 2 rollups so the fold runs; its time is printed, nothing rated.
fn test_s3_fold_open_within_2x() {
	big := os.getenv('S115_COMMITS') == '10000'
	n := if big { 10000 } else { 200 }
	fold_at := if big { 0 } else { 2 }
	payload := 'p'
	mut tr := &OpenCountTransport{}
	mut h := s115_open_at(tr, false, fold_at)
	for seq in 1 .. n + 1 {
		s115_append(h, seq, payload)
	}
	s115_call('store-close', [h])
	mut best_r := f64(-1)
	mut gen0 := i64(0)
	for _ in 0 .. 3 {
		sw := time.new_stopwatch()
		h = s115_open_at(tr, true, fold_at)
		mr := f64(sw.elapsed().microseconds()) / 1000.0
		gen0 = s115_ms(h).lineage_gen
		s115_call('store-close', [h])
		if best_r < 0 || mr < best_r {
			best_r = mr
		}
	}
	tr.start()
	sw := time.new_stopwatch()
	h = s115_open_at(tr, false, fold_at)
	mw := f64(sw.elapsed().microseconds()) / 1000.0
	tr.counting = false
	gen1 := s115_ms(h).lineage_gen
	full := (tr.blobs[s3_lineage_full_key(s3_lineage_prefix, gen1)] or { []u8{} }).len
	s115_call('store-close', [h])
	ratio := if best_r > 0 { mw / best_r } else { f64(0) }
	s115_note('[s168] open after ${n} commits: read-only ${best_r:.3f} for-write (folds) ${mw:.3f} ratio ${ratio:.2f} | generation ${gen0} -> ${gen1}, full object ${full} B, PUT ${tr.put}')
	assert gen1 > gen0, 'the open-for-write after ${n} commits (fold bound ${fold_at}) folds the lineage: generation ${gen0} -> ${gen1}'
	assert full > 0, 'the fold PUTs generation ${gen1}\'s full object'
	if big {
		assert ratio <= 2.0, 'the open-for-write that folds the lineage after ${n} commits takes ${mw:.3f} ms, ${ratio:.2f}x the read-only open (${best_r:.3f} ms); the bar is 2.0x (cx-platform-store#168)'
	}
}

// cx-platform-store#168: the full object's body, one buffer, is the text the
// record-by-record `+=` wrote: header, epoch, floors in key order, every act
// (an aliases-plane act's position `<pos>:<plane pos>`, an empty root, names
// and hashes of every length).
fn s168_full_text_ref(ms &MemStore) string {
	mut outp := '${store_lineage_header}\n'
	outp += store_lineage_epoch_record(ms.feed_boot)
	mut fkeys := ms.adv_floor.keys()
	fkeys.sort()
	for k in fkeys {
		fl := ms.adv_floor[k] or { continue }
		hd := ms.adv_pos[k] or { i64(0) }
		outp += store_lineage_floor_record(k, fl, hd)
	}
	for a in ms.advances {
		outp += store_lineage_act_record_text(a)
	}
	return outp
}

fn test_s3_lineage_full_bytes_unchanged() {
	mut ms := &MemStore{
		feed_boot: 'boot-168'
	}
	assert store_s3_lineage_full_bytes(ms).bytestr() == s168_full_text_ref(ms), 'an empty lineage'
	ms.adv_floor['docs'] = 3
	ms.adv_pos['docs'] = 1200
	ms.adv_floor['refs\tmain'] = 0
	ms.adv_pos['refs\tmain'] = 7
	ms.adv_floor['aliases'] = -1
	for i in 0 .. 500 {
		mut a := StoreAdvance{
			plane: ['docs', 'refs', 'aliases'][i % 3]
			kind:  ['insert', 'retract', 'advance'][i % 3]
			name:  if i % 3 == 0 { '' } else { 'name-${i}-' + 'n'.repeat(i % 17) }
			hash:  if i % 3 == 1 { '' } else { 'h${i * 7919}' }
			root:  if i % 4 == 3 { []u8{} } else { [u8(i), 0, 255, u8(i >> 2), 16] }
			pos:   i64(i) * 1000003 - 5
		}
		if a.plane == 'aliases' && i % 2 == 0 {
			a.ppos = i
		}
		ms.advances << a
	}
	got := store_s3_lineage_full_bytes(ms).bytestr()
	want := s168_full_text_ref(ms)
	assert got.len == want.len, 'the full body is ${got.len} B, the record-by-record text ${want.len} B'
	assert got == want, 'the full body is byte-for-byte the record-by-record text'
}

// s168_fold_open_ms: n commits, then five rounds over the same unfolded
// bucket (its keys restored before each), each round a read-only open then
// the open-for-write that folds, best of 5 of each. Alternating the two keeps
// a load swing on the box from landing on one of them only (a best of 3 of
// each in turn read the ratio of the two growths 0.74-1.12 on box-2, 12-08).
// Returns (folding ms, read-only ms, gen0, gen1).
fn s168_fold_open_ms(n int, fold_at int) (f64, f64, i64, i64) {
	mut tr := &OpenCountTransport{}
	mut h := s115_open_at(tr, false, fold_at)
	for seq in 1 .. n + 1 {
		s115_append(h, seq, 'p')
	}
	s115_call('store-close', [h])
	unfolded := tr.blobs.clone()
	mut best := f64(-1)
	mut best_r := f64(-1)
	mut gen0 := i64(0)
	mut gen1 := i64(0)
	for _ in 0 .. 5 {
		tr.blobs = unfolded.clone()
		sr := time.new_stopwatch()
		h = s115_open_at(tr, true, fold_at)
		mr := f64(sr.elapsed().microseconds()) / 1000.0
		gen0 = s115_ms(h).lineage_gen
		s115_call('store-close', [h])
		if best_r < 0 || mr < best_r {
			best_r = mr
		}
		sw := time.new_stopwatch()
		h = s115_open_at(tr, false, fold_at)
		m := f64(sw.elapsed().microseconds()) / 1000.0
		g := s115_ms(h).lineage_gen
		s115_call('store-close', [h])
		if best < 0 || m < best {
			best = m
		}
		if gen1 == 0 || g < gen1 {
			gen1 = g
		}
	}
	return best, best_r, gen0, gen1
}

// cx-platform-store#168, the ruling's second clause (DISPATCHER DECIDE-1
// 21:10 ET 12-08, replacing 20:09's flat 10x): the folding open-for-write's
// growth from 1,000 to 10,000 commits is <= 1.10x the read-only open's growth
// over the same two points, same run, same box. The read-only open folds
// nothing, so its growth is the whole open's (the collector's share grows with
// the heap); the clause grades the fold alone. Like for like: the folding
// open after 1,000 commits has its fold bound lowered so it folds there too.
// Rated at S115_COMMITS=10000; at the default the points are 100 and 1,000
// and nothing is rated.
fn test_s3_open_for_write_growth_like_read_only() {
	big := os.getenv('S115_COMMITS') == '10000'
	lo := if big { 1000 } else { 100 }
	hi := if big { 10000 } else { 1000 }
	// 4 acts a commit, a rollup every 256: 1,000 commits stand 15 rollups,
	// 100 commits 1; 10,000 commits stand 156 (the product bound is 64)
	lo_fold := if big { 8 } else { 1 }
	hi_fold := if big { 0 } else { 8 }
	// three two-point comparisons, the median rated: one read-only open at
	// 10,000 commits swinging 418-517 ms on a quiet x86-64 box put single
	// comparisons at 0.97-1.11 over one build (box-d3, 12-08)
	mut rels := []f64{}
	mut m_lo, mut r_lo, mut g0_lo, mut g1_lo := f64(0), f64(0), i64(0), i64(0)
	mut m_hi, mut r_hi, mut g0_hi, mut g1_hi := f64(0), f64(0), i64(0), i64(0)
	mut growth, mut growth_r := f64(0), f64(0)
	for k in 0 .. 3 {
		m_lo, r_lo, g0_lo, g1_lo = s168_fold_open_ms(lo, lo_fold)
		m_hi, r_hi, g0_hi, g1_hi = s168_fold_open_ms(hi, hi_fold)
		growth = if m_lo > 0 { m_hi / m_lo } else { f64(0) }
		growth_r = if r_lo > 0 { r_hi / r_lo } else { f64(0) }
		rels << if growth_r > 0 { growth / growth_r } else { f64(0) }
		s115_note('[s168] ${k + 1}/3 ${lo} -> ${hi} commits: folding open-for-write ${m_lo:.3f} -> ${m_hi:.3f} ms (growth ${growth:.2f}x) | read-only open ${r_lo:.3f} -> ${r_hi:.3f} ms (growth ${growth_r:.2f}x) | ratio ${rels[k]:.3f}')
	}
	mut sorted := rels.clone()
	sorted.sort()
	rel := sorted[1]
	s115_note('[s168] folding growth / read-only growth, median of 3: ${rel:.3f} (${rels[0]:.3f} ${rels[1]:.3f} ${rels[2]:.3f}; bar 1.10)')
	assert g1_lo > g0_lo, 'the open-for-write after ${lo} commits (fold bound ${lo_fold}) folds: generation ${g0_lo} -> ${g1_lo}'
	assert g1_hi > g0_hi, 'the open-for-write after ${hi} commits folds: generation ${g0_hi} -> ${g1_hi}'
	if big {
		assert rel <= 1.10, 'the folding open-for-write grows ${rel:.3f}x the read-only open\'s growth from ${lo} to ${hi} commits, median of 3 (${rels[0]:.3f} ${rels[1]:.3f} ${rels[2]:.3f}); the bar is 1.10x (cx-platform-store#168, RULING 21:10 ET 12-08)'
	}
}

// cx-platform-store#168: the lineage key names, built in one buffer, are the
// names the interpolation built (the fold deletes the old generation by them)
fn s168_hex16_ref(n i64) string {
	s := n.hex()
	return if s.len >= 16 { s } else { '0'.repeat(16 - s.len) + s }
}

fn test_s3_lineage_key_names_unchanged() {
	for p in [s3_lineage_prefix, '', 'tenant/x/.cxstore-lineage/'] {
		for g in [i64(0), 1, 2, 15, 16, 255, 4096, 0x7fffffff, 0x123456789abcdef, max_i64] {
			assert s3_lineage_full_key(p, g) == '${p}G-${s168_hex16_ref(g)}-full'
			for q in [i64(1), 9, 10, 256, 40000, 0xfedcba9876] {
				assert s3_lineage_seg_key(p, g, q) == '${p}G-${s168_hex16_ref(g)}-S-${s168_hex16_ref(q)}'
				assert s3_lineage_roll_key(p, g, q, q + 255) == '${p}G-${s168_hex16_ref(g)}-R-${s168_hex16_ref(q)}-${s168_hex16_ref(q +
					255)}'
			}
		}
	}
}

// cx-platform-store#168: the refs base, written in place into a builder sized
// from its refs, is the text the interpolation wrote (s168_refs_snapshot_ref is
// store_s3_refs_snapshot as it stood on 8aa04505), plaintext and encrypted
fn s168_refs_snapshot_ref(ms &MemStore, gen i64) string {
	inline := ms.enc_key_id == ''
	mut sb := strings.new_builder(4096)
	lin := store_s3_refs_lin_gen(ms)
	if lin > 0 {
		sb.write_string('${s3_refs_header}\t${gen}\t${lin}\n')
	} else {
		sb.write_string('${s3_refs_header}\t${gen}\n')
	}
	for h in store_root_keys(ms) {
		root := store_root(ms, h) or { continue }
		rec := if store_root_is_blob(ms, h) { 'B' } else { 'D' }
		sb.write_string('${rec}\t${h}\t${root.hex()}\n')
	}
	if !inline {
		// an encrypted store's aliases the open left pending: by hash
		// (one claimed by name since carries its current value, or is gone)
		for hh in ms.names_lazy_order {
			mut dh := ms.names_lazy[hh]
			if name := ms.names_lazy_known[hh] {
				dh = ms.aliases[name] or { continue }
			}
			sb.write_string('A\t${hh}\t${dh}\n')
		}
	}
	// the rest in order; an s3 store has no cold tier, so its hot order is
	// the whole of it past the pending names (no listing read here)
	hot := if ms.cold == unsafe { nil } { ms.alias_order } else { store_alias_names(ms) }
	for a in hot {
		dh := store_alias(ms, a) or { continue }
		if inline {
			sb.write_string('N\t${a.bytes().hex()}\t${dh}\n')
		} else {
			sb.write_string('A\t${cxstore.object_name(a.bytes()).hex()}\t${dh}\n')
		}
	}
	for h in ms.erased_order {
		ok := store_erased_obj_hex(ms, h) or { continue }
		sb.write_string('E\t${h}\t${ok}\n')
	}
	return sb.str()
}

fn test_s3_refs_snapshot_unchanged() {
	os.setenv('CX_STORE_KEK_tenant1', s115_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	for enc in [false, true] {
		mut tr := &OpenCountTransport{}
		h := if enc { s115_enc(tr, false) } else { s115_open(tr, false) }
		for seq in 1 .. 301 {
			s115_append(h, seq, 'q')
		}
		ms := s115_ms(h)
		for g in [i64(1), 7] {
			got := store_s3_refs_snapshot(ms, g)
			want := s168_refs_snapshot_ref(ms, g)
			assert got.len == want.len, 'encrypted ${enc}: the base is ${got.len} B, the interpolated text ${want.len} B'
			assert got.bytestr() == want, 'encrypted ${enc}: the base is byte-for-byte the interpolated text'
			assert want.count('\n') > 300, 'encrypted ${enc}: the base holds the refs (${want.count('\n')} lines)'
		}
		s115_call('store-close', [h])
	}
}
