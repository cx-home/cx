module store

import code {
	caps_set_all,
	is_err_value,
	render_canonical,
}
import cx
import cxstore
import os
import sync

// store_s3_lineage_sealed_test.v — cx-platform-store#123 S1: on an ENCRYPTED
// s3 store (encrypt-key-id set) no key and no body under `.cxstore-lineage/`
// holds the bytes of an alias name or a ref name.
//
// The lineage family (the `-full` object of each generation, every act
// segment, every #115 S2 rollup) is written through the bucket transport, not
// through the encrypting wrapper the objects go through, and an act record
// carries the name of the alias / ref it moved (store_lineage_act_record_into).
// Hermetic, over an in-memory transport: an encrypted store writes a named
// alias and a named ref on each of 100 commits, one compaction is forced (a
// new `-full`), the store is reopened for write once more, and every lineage
// key and body is searched for every name. The bar: 0 found.
//
// Two more rows of the same search, printed (design-123: a hit there is
// reported on the issue before S2, not fixed blind; not asserted here):
//   - an encrypted LOCAL store (file://, pack, encrypt-key-id): its lineage
//     sidecar file;
//   - the columnar mount: whether an encrypt-key-id open of a columnar store
//     is refused, and if not, its lineage sidecar.

const s123_kek = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'
const s123_commits = 100

@[heap]
struct S123Stub {
mut:
	blobs   map[string][]u8
	lin_put int // PUTs under the lineage prefix
	lin_del int // DELETEs under the lineage prefix
}

fn (t &S123Stub) fetch(method string, key string) (int, []u8, bool) {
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

fn (mut t S123Stub) store(key string, body []u8) (int, bool) {
	if key.starts_with(s3_lineage_prefix) {
		t.lin_put++
	}
	t.blobs[key] = body.clone()
	return 200, true
}

fn (mut t S123Stub) remove(key string) (int, bool) {
	if key.starts_with(s3_lineage_prefix) {
		t.lin_del++
	}
	t.blobs.delete(key)
	return 204, true
}

fn (t &S123Stub) keys() []string {
	return t.blobs.keys()
}

fn (t &S123Stub) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

fn s123_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

// the real s3 open from the transport seam on, encrypted when key_id is set
// (store_open_impl's s3 arm: an EncryptingWrapper over the S3 backend), then
// the registration that opens the bucket lineage
fn s123_open(t &S123Stub, key_id string) cx.Node {
	return s123_try_open(t, key_id, false) or { panic('s3 open: ${err.msg()}') }
}

fn s123_try_open(t &S123Stub, key_id string, read_only bool) !cx.Node {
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
		url:         's3://bucket/sealed'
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
	if !read_only {
		store_s3_feed_open(mut ms)!
	}
	id := store_register(ms)
	return store_handle_element(id, ms)
}

fn s123_ms(n cx.Node) &MemStore {
	return store_for_guard(n) or { panic('no store behind ${n}') }
}

fn s123_put(h cx.Node, text string) string {
	r := s123_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn s123_pad(i int) string {
	s := i.str()
	return '0'.repeat(3 - s.len) + s
}

fn s123_alias_name(i int) string {
	return 'zqalias-sealed-${s123_pad(i)}'
}

fn s123_ref_name(i int) string {
	return 'zqref-sealed-${s123_pad(i)}'
}

fn s123_names() []string {
	mut out := []string{}
	for i in 0 .. s123_commits {
		out << s123_alias_name(i)
		out << s123_ref_name(i)
	}
	return out
}

// one commit: a doc, a named alias to it, a named ref to its root, one flush
fn s123_commit(h cx.Node, i int) {
	mut ms := s123_ms(h)
	store_flush_hold(mut ms)
	dh := s123_put(h, '[entry [seq ${i}] [payload "p-${i}"]]')
	s123_call('store-set-alias', [h, store_str(s123_alias_name(i)), store_str(dh)])
	root := (store_root(ms, dh) or { panic('no root for ${dh}') }).clone()
	store_ref_advance_local(mut ms, s123_ref_name(i), root)
	store_flush_release(mut ms) or { panic('flush ${i}: ${err.msg()}') }
}

// S123Hits — the search's answer: lineage objects read, (object, name) pairs
// whose key or body holds the name, and the names found at least once
struct S123Hits {
mut:
	objects int
	hits    int
	names   map[string]bool
	where   []string
}

fn s123_search(blobs map[string][]u8, prefix string, names []string) S123Hits {
	mut r := S123Hits{}
	for k, body in blobs {
		if !k.starts_with(prefix) {
			continue
		}
		r.objects++
		text := body.bytestr()
		for n in names {
			if k.contains(n) || text.contains(n) {
				r.hits++
				r.names[n] = true
				if r.where.len < 4 {
					r.where << '${n} in ${k}'
				}
			}
		}
	}
	return r
}

// s123_note prints a measured line and, with S115_OUT set, appends it there
// (a passing suite run swallows stdout; the READY quotes this file)
fn s123_note(line string) {
	println(line)
	out := os.getenv('S115_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn s123_tmp(tag string) string {
	p := os.join_path(os.temp_dir(), 'cx-s123-${tag}-${os.getpid()}')
	os.rmdir_all(p) or {}
	os.mkdir_all(p) or { panic('mkdir ${p}: ${err}') }
	return p
}

// every file under dir whose path names the lineage sidecar
fn s123_sidecar_files(dir string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		if os.is_dir(p) {
			out << s123_sidecar_files(p)
		} else if p.contains(store_lineage_name) {
			out << p
		}
	}
	return out
}

fn s123_file_search(files []string, names []string) S123Hits {
	mut blobs := map[string][]u8{}
	for f in files {
		blobs[f] = os.read_bytes(f) or { []u8{} }
	}
	return s123_search(blobs, '', names)
}

// the bar: an encrypted s3 store's lineage holds no alias or ref name, at
// rest, after 100 named commits, one forced compaction and a reopen
fn test_s3_encrypted_lineage_holds_no_name() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	for key_id in ['', 'tenant1'] {
		kind := if key_id == '' { 'plaintext' } else { 'encrypted' }
		mut tr := &S123Stub{}
		mut h := s123_open(tr, key_id)
		mut ms := s123_ms(h)
		// 100 commits, then on until one rollup stands beside single acts:
		// the search below must see every kind of lineage body
		mut total := 0
		for total < s123_commits || (ms.lineage_seq <= s3_refs_span + 8 && total < 600) {
			s123_commit(h, total)
			total++
		}
		refill := 24
		mut names := []string{}
		for i in 0 .. total + refill {
			names << s123_alias_name(i)
			names << s123_ref_name(i)
		}
		// BEFORE any compaction: the first full object, a rollup, single acts
		r0 := s123_search(tr.blobs, s3_lineage_prefix, names)
		mut rolls0 := 0
		mut acts0 := 0
		for k, _ in tr.blobs {
			if k.starts_with(s3_lineage_prefix) && k.contains('-R-') {
				rolls0++
			}
			if k.starts_with(s3_lineage_prefix) && k.contains('-S-') {
				acts0++
			}
		}
		s123_note('[s123 S1] s3 subtree ${kind}, before the compaction (${total} commits, lineage seq ${ms.lineage_seq}): ${r0.hits} name hits (${r0.names.len} of ${names.len} names) in ${r0.objects} lineage objects (rollups ${rolls0}, acts ${acts0}) e.g. ${r0.where}')
		assert rolls0 > 0 && acts0 > 0, '${kind}: a rollup and single acts stand before the compaction (rollups ${rolls0}, acts ${acts0}, ${total} commits)'
		if key_id == '' {
			assert r0.names.len > 0, 'plaintext: the search finds the names before the compaction'
		} else {
			assert r0.hits == 0, 'encrypted, before the compaction: ${r0.hits} name hits (${r0.names.len} of ${names.len} names), e.g. ${r0.where}'
		}
		gen0 := ms.lineage_gen
		store_lineage_compact(mut ms)
		gen1 := ms.lineage_gen
		s123_call('store-close', [h])
		// a reopen for write reads the lineage back and goes on appending:
		// the refill (new names) lands as acts on the compacted generation
		h = s123_open(tr, key_id)
		for i in total .. total + refill {
			s123_commit(h, i)
		}
		s123_call('store-close', [h])

		r := s123_search(tr.blobs, s3_lineage_prefix, names)
		mut fulls := 0
		mut rolls := 0
		for k, _ in tr.blobs {
			if k.starts_with(s3_lineage_prefix) && k.ends_with('-full') {
				fulls++
			}
			if k.starts_with(s3_lineage_prefix) && k.contains('-R-') {
				rolls++
			}
		}
		s123_note('[s123 S1] s3 subtree ${kind}, after the compaction and a refill of ${refill} commits: ${r.hits} name hits (${r.names.len} of ${names.len} names) in ${r.objects} lineage objects (full ${fulls}, rollups ${rolls}; generation ${gen0} -> ${gen1} by the forced compaction) e.g. ${r.where}')
		assert gen1 > gen0, '${kind}: the forced compaction wrote a new generation (${gen0} -> ${gen1})'
		assert r.objects > 0, '${kind}: the store keeps a bucket lineage'
		if key_id == '' {
			// a plaintext store's lineage names its aliases and refs: the
			// search sees what it looks for
			assert r.names.len > 0, 'plaintext: the search finds the names in a plaintext lineage'
		} else {
			assert r.hits == 0, 'encrypted: ${r.hits} name hits in the lineage at rest (${r.names.len} of ${names.len} names), e.g. ${r.where}'
		}
	}
}

// the same search, two more rows (printed, not asserted): an encrypted local
// store's lineage sidecar, and the columnar mount
fn test_lineage_name_search_local_and_columnar_rows() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	caps_set_all()
	n := 20
	mut names := []string{}
	for i in 0 .. n {
		names << s123_alias_name(i)
		names << s123_ref_name(i)
	}
	root := s123_tmp('local')
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_open_impl('file://${root}', '', '', false, true, {
		'encrypt-key-id': 'tenant1'
	})
	if is_err_value(h) {
		s123_note('[s123 S1] encrypted local store (file://, pack): open refused: ${render_canonical(h)}')
	} else {
		for i in 0 .. n {
			s123_commit(h, i)
		}
		s123_call('store-close', [h])
		files := s123_sidecar_files(root)
		r := s123_file_search(files, names)
		s123_note('[s123 S1] encrypted local store (file://, pack): ${r.hits} name hits (${r.names.len} of ${names.len} names) in ${files.len} lineage sidecar files e.g. ${r.where}')
	}

	$if cxstore_columnar ? {
		croot := s123_tmp('col')
		defer {
			os.rmdir_all(croot) or {}
		}
		cpath := os.join_path(croot, 'c.parquet')
		ch := store_open_impl('document+file://${cpath}?encoding=parquet', '', '', false,
			true, {
			'encrypt-key-id': 'tenant1'
		})
		if is_err_value(ch) {
			s123_note('[s123 S1] columnar (file://, parquet) with encrypt-key-id: open refused: ${render_canonical(ch)}')
		} else {
			mut cnames := []string{}
			for i in 0 .. n {
				dh := s123_put(ch, '[entry [seq ${i}]]')
				s123_call('store-set-alias', [ch, store_str(s123_alias_name(i)), store_str(dh)])
				cnames << s123_alias_name(i)
			}
			s123_call('store-close', [ch])
			files := s123_sidecar_files(croot)
			r := s123_file_search(files, cnames)
			s123_note('[s123 S1] columnar (file://, parquet) with encrypt-key-id: OPENED (not refused); ${r.hits} alias-name hits (${r.names.len} of ${cnames.len}) in ${files.len} lineage sidecar files e.g. ${r.where}')
		}
	} $else {
		s123_note('[s123 S1] columnar row: compiled out (no -d cxstore_columnar in this build)')
	}
}

// ── #123 S2: the seam ──────────────────────────────────────────────────────

fn s123_lineage(t &S123Stub) map[string][]u8 {
	mut out := map[string][]u8{}
	for k, v in t.blobs {
		if k.starts_with(s3_lineage_prefix) {
			out[k] = v.clone()
		}
	}
	return out
}

fn s123_same(a map[string][]u8, b map[string][]u8) bool {
	if a.len != b.len {
		return false
	}
	for k, v in a {
		w := b[k] or { return false }
		if v != w {
			return false
		}
	}
	return true
}

fn s123_build(mut tr S123Stub, key_id string, n int) string {
	h := s123_open(tr, key_id)
	for i in 0 .. n {
		s123_commit(h, i)
	}
	boot := s123_ms(h).feed_boot
	s123_call('store-close', [h])
	return boot
}

// at rest every lineage body of an encrypted store is an envelope; a
// plaintext store's are the plaintext records, byte for byte the stream the
// store renders (the seam is the identity there)
fn test_s3_lineage_bodies_at_rest() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	for key_id in ['', 'tenant1'] {
		mut tr := &S123Stub{}
		h := s123_open(tr, key_id)
		for i in 0 .. 10 {
			s123_commit(h, i)
		}
		mut ms := s123_ms(h)
		store_lineage_compact(mut ms)
		full_key := s3_lineage_full_key(s3_lineage_prefix, ms.lineage_gen)
		want := store_s3_lineage_full_bytes(ms)
		s123_commit(h, 11)
		s123_call('store-close', [h])
		mut plain := 0
		mut sealed := 0
		for _, v in s123_lineage(tr) {
			if v.len > 0 && v[0] == 0x02 {
				sealed++
			} else if v.bytestr().starts_with(store_lineage_header) || v.bytestr().starts_with('V\t') {
				plain++
			}
		}
		s123_note('[s123 S2] ${if key_id == '' { 'plaintext' } else { 'encrypted' }} store lineage at rest: ${plain} plaintext bodies, ${sealed} envelopes')
		if key_id == '' {
			got := tr.blobs[full_key] or { panic('no ${full_key}') }
			assert got == want, 'plaintext: the -full body is the rendered lineage, byte for byte'
			assert sealed == 0 && plain > 0, 'plaintext: every lineage body is plaintext (${plain} plain, ${sealed} sealed)'
		} else {
			assert plain == 0 && sealed > 0, 'encrypted: every lineage body is an envelope (${plain} plain, ${sealed} sealed)'
		}
	}
}

// a wrong or absent KEK fails the open (the check value) and nothing under
// the lineage prefix is written or deleted
fn test_s3_encrypted_lineage_wrong_or_absent_kek_writes_nothing() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	mut tr := &S123Stub{}
	s123_build(mut tr, 'tenant1', 10)
	before := s123_lineage(tr)
	for kek in ['wrong', 'absent'] {
		if kek == 'wrong' {
			os.setenv('CX_STORE_KEK_tenant1', 'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
				true)
		} else {
			os.unsetenv('CX_STORE_KEK_tenant1')
		}
		for ro in [false, true] {
			tr.lin_put = 0
			tr.lin_del = 0
			if h := s123_try_open(tr, 'tenant1', ro) {
				s123_call('store-close', [h])
				assert false, '${kek} KEK (ro ${ro}): the open answered a store'
			}
			s123_note('[s123 S2] ${kek} KEK open (read-only ${ro}): refused; lineage PUT ${tr.lin_put} DELETE ${tr.lin_del}')
			assert tr.lin_put == 0 && tr.lin_del == 0, '${kek} KEK (ro ${ro}): lineage PUT ${tr.lin_put} DELETE ${tr.lin_del}'
			assert s123_same(before, s123_lineage(tr)), '${kek} KEK (ro ${ro}): the lineage keys and bytes are unchanged'
		}
	}
}

// a sealed body that does not authenticate under the accepted KEK is torn:
// not trusted, reseeded under a fresh epoch — the open goes on
fn test_s3_encrypted_lineage_torn_body_reseeds() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	mut tr := &S123Stub{}
	boot0 := s123_build(mut tr, 'tenant1', 5)
	h0 := s123_open(tr, 'tenant1')
	gen0 := s123_ms(h0).lineage_gen
	s123_call('store-close', [h0])
	act := s3_lineage_seg_key(s3_lineage_prefix, gen0, 1)
	mut b := (tr.blobs[act] or { panic('no ${act}') }).clone()
	b[b.len - 1] ^= 0x01
	tr.blobs[act] = b
	h := s123_open(tr, 'tenant1')
	ms := s123_ms(h)
	assert ms.feed_boot != boot0, 'a body that does not authenticate is torn: fresh epoch'
	assert ms.lineage_gen > gen0, 'the reseed lands under a new generation'
	assert ms.lineage_active, 'the reseeded lineage is active'
	s123_call('store-close', [h])
}

// an encrypted store written before #123 (its lineage plaintext) opens: a
// read-only open reads it as it is and changes nothing; the next
// open-for-write writes the lineage sealed under generation + 1, keeps the
// epoch and the positions, and purges the plaintext generation by name
fn test_s3_encrypted_store_with_plaintext_lineage_upgrades() {
	os.setenv('CX_STORE_KEK_tenant1', s123_kek, true)
	defer {
		os.unsetenv('CX_STORE_KEK_tenant1')
	}
	names := s123_names()[..60]
	mut tr := &S123Stub{}
	h0 := s123_open(tr, 'tenant1')
	for i in 0 .. 30 {
		s123_commit(h0, i)
	}
	ms0 := s123_ms(h0)
	boot0 := ms0.feed_boot
	docs0 := store_adv_head(ms0, 'docs')
	gen0 := ms0.lineage_gen
	s123_call('store-close', [h0])
	// the bucket as a binary before #123 left it: every lineage body plaintext
	mut kms := store_kek_kms('tenant1', '') or { panic(err) }
	for k, v in s123_lineage(tr) {
		if v.len > 0 && v[0] == 0x02 {
			tr.blobs[k] = cxstore.envelope_open(mut kms, k.bytes(), v) or {
				panic('open ${k}: ${err.msg()}')
			}
		}
	}
	legacy := s123_lineage(tr)
	assert s123_search(legacy, s3_lineage_prefix, names).hits > 0, 'the legacy lineage names its aliases'

	tr.lin_put = 0
	tr.lin_del = 0
	hr := s123_try_open(tr, 'tenant1', true) or { panic('read-only open of a plaintext lineage: ${err.msg()}') }
	assert s123_ms(hr).feed_boot == boot0, 'a read-only open reads the plaintext lineage (epoch kept)'
	s123_call('store-close', [hr])
	assert tr.lin_put == 0 && tr.lin_del == 0, 'a read-only open changes nothing: PUT ${tr.lin_put} DELETE ${tr.lin_del}'
	assert s123_same(legacy, s123_lineage(tr)), 'a read-only open leaves the lineage bytes as they were'

	hw := s123_open(tr, 'tenant1')
	msw := s123_ms(hw)
	gen1 := msw.lineage_gen
	assert msw.feed_boot == boot0, 'the upgrade keeps the epoch'
	assert store_adv_head(msw, 'docs') == docs0, 'the upgrade keeps the positions'
	s123_call('store-close', [hw])
	r := s123_search(tr.blobs, s3_lineage_prefix, names)
	mut old_keys := 0
	gpfx := '${s3_lineage_prefix}G-${s3_lineage_hex16(gen0)}-'
	for k, _ in s123_lineage(tr) {
		if k.starts_with(gpfx) {
			old_keys++
		}
	}
	s123_note('[s123 S2] plaintext-lineage encrypted store: read-only open PUT 0 DELETE 0; open-for-write generation ${gen0} -> ${gen1}, ${r.hits} name hits after, ${old_keys} keys of generation ${gen0} left')
	assert gen1 == gen0 + 1, 'the sealed lineage lands under generation + 1 (${gen0} -> ${gen1})'
	assert r.hits == 0, 'after one open-for-write: ${r.hits} name hits, e.g. ${r.where}'
	assert old_keys == 0, 'the plaintext generation is purged: ${old_keys} keys left'
	h2 := s123_open(tr, 'tenant1')
	assert s123_ms(h2).feed_boot == boot0, 'the sealed lineage is durable: epoch kept on the next open'
	assert s123_ms(h2).lineage_gen == gen1, 'the next open reads the sealed generation'
	s123_call('store-close', [h2])
}
