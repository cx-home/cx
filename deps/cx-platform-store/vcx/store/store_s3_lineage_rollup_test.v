module store

import code {
	caps_set_all,
}
import cx
import cxstore
import os
import sync

// cx-platform-store#115 S2: the s3 feed lineage opens by PROBE, not by LIST.
//
// The refs base of an s3 subtree store names the current lineage generation
// (a third field on its CXS3REFS2 line); every 256th act of a generation also
// PUTs a ROLLUP G-<gen>-R-<first>-<last> (the act records first..last). An
// open GETs the generation's full object, its rollups in order until the
// first 404, then its acts past the last rollup until the first 404 — through
// the one probe reader the refs replay uses (s3_probe_read). Bar numbers for
// a acts in the generation: LIST calls 0, no key GET twice, lineage GETs <=
// 1 + a/256 + a%256 + 2 (148 at 100 journal commits, 223 at 10,000), the
// whole open <= refs(n) + lin(4n) + 2 (253 at 100, 283 at 10,000).
//
// Driven through the real verbs, the real load path (store_s3_load +
// store_register) and the real feed entry, over an in-memory transport that
// counts every request. S115_COMMITS=10000 adds the 10,000-commit point.

@[heap]
struct S2Transport {
mut:
	blobs      map[string][]u8
	counting   bool
	get_obj    int
	get_lin    int
	get_refs   int
	get_else   int
	put        int
	put_lin    int
	put_lin_b  int // bytes PUT under the lineage prefix
	del        int
	del_lin    int
	lists      int
	per_key    map[string]int
	answer     map[string]int // key -> the status a GET of it answers (0 = no answer)
	put_answer map[string]int // key -> the status a PUT of it answers
}

fn (t &S2Transport) fetch(method string, key string) (int, []u8, bool) {
	mut mt := unsafe { &S2Transport(t) }
	match method {
		'HEAD' {
			return if key in t.blobs { 200 } else { 404 }, []u8{}, true
		}
		'GET' {
			if t.counting {
				if key.starts_with('objects/') {
					mt.get_obj++
				} else if key.starts_with(s3_lineage_prefix) {
					mt.get_lin++
				} else if key.starts_with(s3_refs_prefix) || key == '.cxstore-manifest' {
					mt.get_refs++
				} else {
					mt.get_else++
				}
				mt.per_key[key]++
			}
			if st := t.answer[key] {
				return st, []u8{}, st != 0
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

fn (mut t S2Transport) store(key string, body []u8) (int, bool) {
	if st := t.put_answer[key] {
		return st, st != 0
	}
	if t.counting {
		t.put++
		if key.starts_with(s3_lineage_prefix) {
			t.put_lin++
			t.put_lin_b += body.len
		}
	}
	t.blobs[key] = body.clone()
	return 200, true
}

fn (mut t S2Transport) remove(key string) (int, bool) {
	if t.counting {
		t.del++
		if key.starts_with(s3_lineage_prefix) {
			t.del_lin++
		}
	}
	t.blobs.delete(key)
	return 204, true
}

fn (t &S2Transport) keys() []string {
	if t.counting {
		mut mt := unsafe { &S2Transport(t) }
		mt.lists++
	}
	return t.blobs.keys()
}

// cx-platform-store#119: the LIST that says whether it answered (counted as keys())
fn (t &S2Transport) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

fn (mut t S2Transport) start() {
	t.counting = true
	t.get_obj = 0
	t.get_lin = 0
	t.get_refs = 0
	t.get_else = 0
	t.put = 0
	t.put_lin = 0
	t.put_lin_b = 0
	t.del = 0
	t.del_lin = 0
	t.lists = 0
	t.per_key = map[string]int{}
}

fn (t &S2Transport) twice() int {
	mut n := 0
	for _, v in t.per_key {
		if v > 1 {
			n++
		}
	}
	return n
}

fn (t &S2Transport) lineage_keys() []string {
	mut out := []string{}
	for k in t.blobs.keys() {
		if k.starts_with(s3_lineage_prefix) {
			out << k
		}
	}
	out.sort()
	return out
}

fn s2_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn s2_open(t &S2Transport, read_only bool) cx.Node {
	return s2_open_at(t, read_only, 0)
}

// s2_open_at opens with the fold bound lowered to fold_at segments / rollups
// (0 = the product's 64): the refs log's own test knob, read by the lineage
// fold too (cx-platform-store#115 S2b)
fn s2_open_at(t &S2Transport, read_only bool, fold_at int) cx.Node {
	caps_set_all()
	mut ms := &MemStore{
		s3_refs:     S3RefsState{
			fold_at: fold_at
		}
		url:         's3://bucket/s2'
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

fn s2_ms(n cx.Node) &MemStore {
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

fn s2_put(h cx.Node, text string) string {
	r := s2_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

// s2_append is one journal append (as store_s3_open_cost_test's): two docs,
// two aliases, ONE flush — four acts.
fn s2_append(h cx.Node, seq int) string {
	mut ms := s2_ms(h)
	store_flush_hold(mut ms)
	eh := s2_put(h, '[entry [seq ${seq}] [tenant "t"] [payload "p-${seq}"]]')
	s2_call('store-set-alias', [h, store_str('entry/t/${seq}'),
		store_str(eh)])
	hh := s2_put(h, '[head [seq ${seq}] [hash "${eh}"]]')
	s2_call('store-set-alias', [h, store_str('head/t'), store_str(hh)])
	store_flush_release(mut ms) or { panic('flush ${seq}: ${err.msg()}') }
	return eh
}

fn s2_server(handle cx.Node) &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{}
		ctx: ServeContext{
			mounts: {
				'main': handle
			}
		}
	}
}

// s2_feed subscribes one fresh connection with req_text and drains its frames.
fn s2_feed(handle cx.Node, req_text string) string {
	mut srv := s2_server(handle)
	srv.next_conn++
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:                 id
		out:                chan &SxOutFrame{cap: 65536}
		open:               true
		established:        true
		mount:              'main'
		confirmed_features: 'store-feed store-delta'
	}
	doc := cx.parse(req_text) or { panic('req parse: ${err.msg()}') }
	req := doc.elements[0].element()
	mut c := srv.conns[id] or { panic('conn missing') }
	local := srv.ctx.mounts['main'] or { panic('mount missing') }
	sx_feed_start_locked(mut srv, mut c, 7, req, local)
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

fn s2_count(haystack string, needle string) int {
	mut n := 0
	mut at := 0
	for {
		i := haystack.index_after(needle, at) or { break }
		n++
		at = i + needle.len
	}
	return n
}

// s2_feed_answers reads the three feed answers a prior-boot cursor must get
// (store_s3_lineage_test.v's cases): resume from docs pos=k delivers exactly
// k+1..head in order, a wrong epoch refuses, a cursor above the head refuses.
fn s2_feed_answers(h cx.Node, boot string, k i64, label string) {
	ms := s2_ms(h)
	head := store_adv_head(ms, 'docs')
	assert ms.feed_boot == boot, '${label}: the epoch survives (${ms.feed_boot} vs ${boot})'
	out := s2_feed(h, '[feed [from boot="${boot}" [s plane="docs" pos=${k}]]]')
	assert !out.contains('CXER5020'), '${label}: prior-boot cursor resumes: ${out.limit(400)}'
	assert s2_count(out, '[insert plane="docs"') == int(head - k), '${label}: exactly the ${head - k} acts above pos ${k}'
	assert out.contains('[insert plane="docs" pos=${k + 1} '), '${label}: the first act above the cursor'
	assert out.contains('[insert plane="docs" pos=${head} '), '${label}: the head act'
	assert !out.contains('[insert plane="docs" pos=${k} '), '${label}: the consumed act is not redelivered'
	bad := s2_feed(h, '[feed [from boot="not-this-epoch" [s plane="docs" pos=1]]]')
	assert bad.contains('CXER5020'), '${label}: wrong-epoch cursor refuses: ${bad.limit(300)}'
	ahead := s2_feed(h, '[feed [from boot="${boot}" [s plane="docs" pos=${head + 50}]]]')
	assert ahead.contains('CXER5020'), '${label}: above-head cursor refuses: ${ahead.limit(300)}'
}

// the rollup key and the base header as #115 S2 writes them — spelled here
// so that this file reads red, not unbuilt, on the binary before it
fn s2_roll_key(prefix string, gen i64, first i64, last i64) string {
	return '${prefix}G-${s3_lineage_hex16(gen)}-R-${s3_lineage_hex16(first)}-${s3_lineage_hex16(last)}'
}

// s2_header: (refs generation, lineage generation, headed) of a base
fn s2_header(content string) (i64, i64, bool) {
	line := content.all_before('\n')
	if !line.starts_with('${s3_refs_header}\t') {
		return 0, 0, false
	}
	f := line.split('\t')
	lin := if f.len > 2 { f[2].i64() } else { i64(0) }
	return f[1].i64(), lin, true
}

fn s2_lin_bound(a int) int {
	return 1 + a / 256 + a % 256 + 2
}

fn s2_refs_bound(n int) int {
	return 1 + n / 256 + 1 + n % 256 + 1
}

struct S2Cost {
	n       int
	mode    string
	get_lin int
	total   int
	lists   int
	twice   int
	put     int
	del     int
}

fn s2_measure(mut tr S2Transport, n int, read_only bool) S2Cost {
	tr.start()
	h := s2_open(tr, read_only)
	tr.counting = false
	c := S2Cost{
		n:       n
		mode:    if read_only { 'read-only' } else { 'for-write' }
		get_lin: tr.get_lin
		total:   tr.get_obj + tr.get_lin + tr.get_refs + tr.get_else
		lists:   tr.lists
		twice:   tr.twice()
		put:     tr.put
		del:     tr.del
	}
	ms := s2_ms(h)
	println('[s115-s2] open ${c.mode} after ${n} commits (${4 * n} acts, lineage gen ${ms.lineage_gen} seq ${ms.lineage_seq - 1}): GET ${c.total} = lineage ${c.get_lin} (bound ${s2_lin_bound(4 * n)}) + refs ${tr.get_refs} + objects ${tr.get_obj} + other ${tr.get_else} (bound ${
		s2_refs_bound(n) + s2_lin_bound(4 * n) + 2}) | LIST calls ${c.lists} | keys read more than once ${c.twice} | PUT ${c.put} DELETE ${c.del} | epoch kept ${
		ms.lineage_active || read_only}')
	s2_call('store-close', [h])
	return c
}

// ── 1. the open's requests: no LIST, no key twice, lineage GETs bounded ────

fn test_s2_open_by_probe() {
	mut tr := &S2Transport{}
	mut points := [100, 1000]
	if os.getenv('S115_COMMITS') == '10000' {
		points << 10000
	}
	mut seq := 0
	mut h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	mut costs := []S2Cost{}
	for p in points {
		for seq < p {
			seq++
			s2_append(h, seq)
		}
		s2_call('store-close', [h])
		costs << s2_measure(mut tr, seq, true)
		costs << s2_measure(mut tr, seq, false)
		h = s2_open(tr, true)
		s2_feed_answers(h, boot, i64(2 * seq - 5), 'after ${seq} commits')
		s2_call('store-close', [h])
		h = s2_open(tr, false)
	}
	s2_call('store-close', [h])
	for c in costs {
		assert c.lists == 0, 'open ${c.mode} after ${c.n} commits LISTed ${c.lists} times: the lineage opens by probe (cx-platform-store#115 S2)'
		assert c.twice == 0, 'open ${c.mode} after ${c.n} commits read ${c.twice} keys more than once'
		// + 1: a folding open asks once whether the next generation holds a crashed boot's act
		fold_get := if c.mode == 'for-write' && (4 * c.n) / 256 >= 64 { 1 } else { 0 }
		assert c.get_lin <= s2_lin_bound(4 * c.n) + fold_get, 'open ${c.mode} after ${c.n} commits: ${c.get_lin} lineage GETs > ${s2_lin_bound(4 * c.n) + fold_get}'
		assert c.total <= s2_refs_bound(c.n) + s2_lin_bound(4 * c.n) + 2, 'open ${c.mode} after ${c.n} commits: ${c.total} GETs'
		if c.mode == 'for-write' && (4 * c.n) / 256 >= 64 {
			// S2b: the open-for-write that read 64 rollups or more folds the
			// lineage — the next generation's full object, the base naming
			// it, then the old generation's keys by name
			// The base that names the new lineage generation is a refs fold
			// (store_s3_refs_put_base): it also deletes the old refs
			// generation's parts and segments by name.
			lin_del := 1 + (4 * c.n) / 256 + 4 * c.n
			refs_del := c.n + c.n / 256
			assert c.put == 2, 'the fold PUTs the full object and the base: PUT ${c.put}'
			assert c.del >= lin_del && c.del <= lin_del + refs_del, 'the fold deletes the old lineage generation by name (${lin_del} = full + rollups + acts) and the base\'s refs fold at most ${refs_del} more: DELETE ${c.del}'
		} else {
			assert c.put == 0 && c.del == 0, 'open ${c.mode} of a store on the new layout writes nothing: PUT ${c.put} DELETE ${c.del}'
		}
	}
	if seq >= 10000 {
		// S2b R1: the opens AFTER the fold read a lineage that no longer
		// grows with the entries stored
		for ro in [true, false] {
			a := s2_measure(mut tr, seq, ro)
			assert a.get_lin <= 3, 'open ${a.mode} after the fold: ${a.get_lin} lineage GETs (full + one rollup miss + one act miss)'
			assert a.total <= s2_refs_bound(seq) + 3 + 2, 'open ${a.mode} after the fold: ${a.total} GETs'
			assert a.lists == 0 && a.twice == 0, 'open ${a.mode} after the fold: LIST ${a.lists}, keys twice ${a.twice}'
			assert a.put == 0 && a.del == 0, 'open ${a.mode} after the fold writes nothing: PUT ${a.put} DELETE ${a.del}'
		}
		h = s2_open(tr, true)
		assert s2_ms(h).feed_boot == boot, 'the fold keeps the epoch'
		s2_feed_answers(h, boot, i64(2 * seq - 5), 'after the fold of ${seq} commits')
		s2_call('store-close', [h])
	}
}

// ── 2. a commit's requests: + 1 lineage PUT every 256th act, no DELETE ─────

fn test_s2_commit_puts_one_rollup_every_256th_act() {
	mut tr := &S2Transport{}
	mut h := s2_open(tr, false)
	mut seen_roll := 0
	mut plain := -1 // requests other than lineage PUTs of a commit with no rollup
	for seq in 1 .. 131 {
		tr.start()
		s2_append(h, seq)
		tr.counting = false
		other := tr.put - tr.put_lin + tr.get_obj + tr.get_lin + tr.get_refs + tr.get_else
		assert tr.del == 0 && tr.lists == 0, 'commit ${seq}: no DELETE and no LIST inside a commit'
		// acts 4·seq-3 .. 4·seq: the 256th act falls in commits 64 and 128
		if seq % 64 == 0 {
			assert tr.put_lin == 5, 'commit ${seq} (act ${4 * seq}): four act PUTs + one rollup, got ${tr.put_lin}'
			k := i64(4 * seq)
			key := s2_roll_key(s3_lineage_prefix, 1, k - 255, k)
			roll := tr.blobs[key] or { panic('rollup ${key} missing: ${tr.lineage_keys()#[-6..]}') }
			mut want := []u8{}
			for s := k - 255; s <= k; s++ {
				want << tr.blobs[s3_lineage_seg_key(s3_lineage_prefix, 1, s)] or {
					panic('act ${s}')
				}
			}
			assert roll == want, 'rollup ${key} = the act records ${k - 255}..${k}, concatenated'
			println('[s115-s2] commit ${seq}: lineage PUTs ${tr.put_lin} (4 acts + rollup ${k - 255}..${k} of ${roll.len} bytes = 256 act records), lineage bytes PUT ${tr.put_lin_b}, other requests ${other}')
			seen_roll++
		} else {
			assert tr.put_lin == 4, 'commit ${seq}: one PUT per act, got ${tr.put_lin}'
			if plain < 0 && seq > 1 { // commit 1 of a fresh store PUTs its first base
				plain = other
				println('[s115-s2] commit ${seq}: lineage PUTs ${tr.put_lin}, lineage bytes ${tr.put_lin_b}, other requests ${other}')
			}
		}
		assert seq == 1 || other == plain, 'commit ${seq}: ${other} requests besides its lineage PUTs, ${plain} on a commit before it'
	}
	assert seen_roll == 2, 'two rollups in 520 acts'
	s2_call('store-close', [h])
}

// s2_old_layout rewrites the bucket into the layout before #115 S2: no
// rollups, a refs base whose header names no lineage generation.
fn s2_old_layout(mut tr S2Transport) {
	for k in tr.blobs.keys() {
		if k.starts_with(s3_lineage_prefix) && k.contains('-R-') {
			tr.blobs.delete(k)
		}
	}
	base := (tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr()
	g, lin, headed := s2_header(base)
	assert headed && g > 0 && lin > 0, 'the new base names the lineage generation: ${base.all_before('\n')}'
	tr.blobs['.cxstore-manifest'] =
		('${s3_refs_header}\t${g}\n' + base.all_after_first('\n')).bytes()
}

// ── 3. a bucket in the layout before S2 opens as before, then upgrades ─────

fn test_s2_old_layout_reads_as_today_then_upgrades() {
	mut tr := &S2Transport{}
	mut h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 76 {
		s2_append(h, seq) // 300 acts: one full rollup range, 44 past it
	}
	s2_call('store-close', [h])
	s2_old_layout(mut tr)

	tr.start()
	h = s2_open(tr, true)
	tr.counting = false
	println('[s115-s2] old layout, read-only open: LIST calls ${tr.lists}, lineage GETs ${tr.get_lin}, PUT ${tr.put}')
	assert tr.lists == 1 && tr.put == 0, 'the old layout is read as today: one LIST, nothing written'
	s2_feed_answers(h, boot, 40, 'old layout, read-only')
	s2_call('store-close', [h])

	// the open-for-write upgrades it once: rollups backfilled, a base naming
	// the generation
	tr.start()
	h = s2_open(tr, false)
	tr.counting = false
	println('[s115-s2] old layout, for-write open (the upgrade): LIST calls ${tr.lists}, lineage GETs ${tr.get_lin}, PUT ${tr.put} (lineage ${tr.put_lin}), DELETE ${tr.del}')
	s2_feed_answers(h, boot, 75, 'old layout, for-write')
	s2_call('store-close', [h])
	_, lin, _ := s2_header((tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr())
	assert lin == 1, 'the upgraded base names lineage generation 1, got ${lin}'
	assert s2_roll_key(s3_lineage_prefix, 1, 1, 256) in tr.blobs, 'the upgrade wrote the rollup its acts fill'

	tr.start()
	h = s2_open(tr, true)
	tr.counting = false
	println('[s115-s2] upgraded, read-only open: LIST calls ${tr.lists}, lineage GETs ${tr.get_lin} (bound ${s2_lin_bound(300)})')
	assert tr.lists == 0 && tr.get_lin <= s2_lin_bound(300), 'the next open probes'
	s2_feed_answers(h, boot, 1, 'upgraded')
	s2_call('store-close', [h])

	// and the upgraded store keeps writing on the probe's layout
	h = s2_open(tr, false)
	for seq in 76 .. 140 {
		s2_append(h, seq)
	}
	s2_call('store-close', [h])
	assert s2_roll_key(s3_lineage_prefix, 1, 257, 512) in tr.blobs, 'the next rollup follows the backfilled one'
	h = s2_open(tr, true)
	s2_feed_answers(h, boot, 270, 'upgraded + written')
	s2_call('store-close', [h])
}

// s2_bucket_300 writes 75 journal commits (300 acts: rollup 1..256, acts
// 257..300 past it) and answers the bucket, the epoch and a snapshot of it.
fn s2_bucket_300() (&S2Transport, string, map[string][]u8) {
	mut tr := &S2Transport{}
	h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 76 {
		s2_append(h, seq)
	}
	s2_call('store-close', [h])
	return tr, boot, tr.blobs.clone()
}

// ── 4. damaged layouts: complete content or not trusted, never a shorter one

fn test_s2_damaged_layouts() {
	mut tr, boot, snap := s2_bucket_300()
	// a missing rollup with its acts present: the probe reads the acts —
	// the same bytes, so the same answers
	tr.blobs.delete(s2_roll_key(s3_lineage_prefix, 1, 1, 256))
	tr.start()
	mut h := s2_open(tr, true)
	tr.counting = false
	println('[s115-s2] rollup 1..256 missing, acts present: lineage GETs ${tr.get_lin}, epoch kept ${s2_ms(h).feed_boot == boot}')
	s2_feed_answers(h, boot, 10, 'rollup missing')
	s2_call('store-close', [h])

	// a missing act inside a rolled range: the rollup holds its record
	tr.blobs = snap.clone()
	tr.blobs.delete(s3_lineage_seg_key(s3_lineage_prefix, 1, 5))
	h = s2_open(tr, true)
	s2_feed_answers(h, boot, 10, 'act 5 missing inside rollup 1..256')
	s2_call('store-close', [h])

	// each of these: not trusted (a fresh epoch), the prior cursor refused
	for label, damage in {
		'torn generation (no full object)':                s3_lineage_full_key(s3_lineage_prefix, 1)
		'act 270 missing, 271.. present':                  s3_lineage_seg_key(s3_lineage_prefix, 1,
			270)
		'rollup torn':                                     s2_roll_key(s3_lineage_prefix, 1, 1, 256)
		'act missing inside rollup range, rollup missing': s3_lineage_seg_key(s3_lineage_prefix, 1,
			100)
	} {
		tr.blobs = snap.clone()
		if label == 'rollup torn' {
			tr.blobs[damage] = 'V\tdocs\tinsert\t7\t'.bytes()
		} else {
			tr.blobs.delete(damage)
			if label.starts_with('act missing inside') {
				tr.blobs.delete(s2_roll_key(s3_lineage_prefix, 1, 1, 256))
			}
		}
		h = s2_open(tr, true)
		ms := s2_ms(h)
		println('[s115-s2] ${label}: epoch kept ${ms.feed_boot == boot}')
		assert ms.feed_boot != boot, '${label}: never trusted — a fresh epoch'
		old := s2_feed(h, '[feed [from boot="${boot}" [s plane="docs" pos=1]]]')
		assert old.contains('CXER5020'), '${label}: the prior-boot cursor refuses: ${old.limit(300)}'
		s2_call('store-close', [h])
	}
}

// ── 5. a probe read that does not answer is never absence (#114) ──────────

fn test_s2_probe_fault_read_only_not_trusted_nothing_written() {
	mut tr, boot, snap := s2_bucket_300()
	for label, key in {
		'full object':              s3_lineage_full_key(s3_lineage_prefix, 1)
		'rollup':                   s2_roll_key(s3_lineage_prefix, 1, 1, 256)
		'act past the last rollup': s3_lineage_seg_key(s3_lineage_prefix, 1, 280)
		'404 probe after the acts': s3_lineage_seg_key(s3_lineage_prefix, 1, 301)
	} {
		for st in [403, 503, 0] {
			tr.blobs = snap.clone()
			tr.answer = {
				key: st
			}
			tr.start()
			h := s2_open(tr, true)
			tr.counting = false
			ms := s2_ms(h)
			assert ms.feed_boot != boot && !ms.lineage_active, 'read-only open, ${label} GET answers ${st}: the lineage is not trusted this boot'
			assert tr.put == 0 && tr.del == 0, 'read-only open, ${label} GET answers ${st}: PUT ${tr.put} DELETE ${tr.del}'
			assert tr.blobs.len == snap.len, 'the bucket is unchanged'
			s2_call('store-close', [h])
			tr.answer = map[string]int{}
		}
	}
	tr.blobs = snap.clone()
	h := s2_open(tr, true)
	s2_feed_answers(h, boot, 1, 'the same bucket once every read answers')
	s2_call('store-close', [h])
}

// ── 6. a compaction: the new full object, then the base, then the purge ───

fn test_s2_compaction_crash_between_full_and_base() {
	mut tr := &S2Transport{}
	mut h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 4 {
		s2_append(h, seq)
	}
	// the base PUT fails: the 'crash' between the new full object and the
	// base that would name it
	tr.put_answer['.cxstore-manifest'] = 503
	mut ms := s2_ms(h)
	store_lock_enter(mut ms)
	store_lineage_compact(mut ms)
	store_lock_exit(mut ms)
	assert ms.lineage_gen == 2, 'the compaction moved to generation 2'
	assert s3_lineage_full_key(s3_lineage_prefix, 2) in tr.blobs, 'its full object is PUT first'
	assert s3_lineage_full_key(s3_lineage_prefix, 1) in tr.blobs, 'generation 1 stays while the base names it'
	// a commit after it: its act lands under generation 2, its base fails
	s2_call('store-put-doc-text', [h, store_str('[doc after="compaction"]')])
	assert s3_lineage_seg_key(s3_lineage_prefix, 2, 1) in tr.blobs, 'the act after the compaction is under generation 2'
	// the process dies here (no close); a fresh boot over the same bucket
	tr.put_answer = map[string]int{}
	h = s2_open(tr, false)
	ms = s2_ms(h)
	println('[s115-s2] crash between the full object and the base: reopens on generation ${ms.lineage_gen}, epoch kept ${ms.feed_boot == boot}, docs head ${store_adv_head(ms,
		'docs')}')
	assert ms.lineage_gen == 1, 'the base still names generation 1: the reopen reads it'
	s2_feed_answers(h, boot, 2, 'reopened after the crash')
	// the next compaction never writes under the crashed boot's generation 2
	store_lock_enter(mut ms)
	store_lineage_compact(mut ms)
	store_lock_exit(mut ms)
	assert ms.lineage_gen == 3, 'generation 2 holds a crashed boot\'s act: the compaction skips it, got ${ms.lineage_gen}'
	assert s3_lineage_full_key(s3_lineage_prefix, 1) !in tr.blobs, 'generation 1 purged once the base names 3'
	_, lin, _ := s2_header((tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr())
	assert lin == 3, 'the base names generation 3, got ${lin}'
	s2_append(h, 4)
	s2_call('store-close', [h])
	h = s2_open(tr, true)
	ms = s2_ms(h)
	assert ms.lineage_gen == 3 && ms.feed_boot == boot, 'the reopen trusts generation 3'
	head := store_adv_head(ms, 'docs')
	out := s2_feed(h, '[feed [from boot="${boot}" [s plane="docs" pos=${head - 1}]]]')
	assert s2_count(out, '[insert plane="docs"') == 1, 'the crashed boot\'s act under generation 2 is never read: ${out.limit(400)}'
	s2_call('store-close', [h])
}

// ── 7. a compaction inside a commit: the commit's base names the new one ───

fn test_s2_compaction_in_commit_names_it_in_the_commit_base() {
	mut tr := &S2Transport{}
	mut h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	mut prev := s2_put(h, '[doc v=0]')
	s2_call('store-set-alias', [h, store_str('cur'), store_str(prev)])
	// replace one doc under one alias until the redundancy heuristic
	// compacts inside a commit (records > 2 x live + 64)
	mut gen_moved := 0
	for i in 1 .. 120 {
		tr.start()
		hh := s2_put(h, '[doc v=${i}]')
		s2_call('store-set-alias', [h, store_str('cur'), store_str(hh)])
		s2_call('store-delete-doc', [h, store_str(prev)])
		tr.counting = false
		prev = hh
		ms := s2_ms(h)
		if ms.lineage_gen > 1 && gen_moved == 0 {
			gen_moved = i
			_, lin, _ :=
				s2_header((tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr())
			println('[s115-s2] compaction inside commit ${i}: generation ${ms.lineage_gen}, base names ${lin}, PUT ${tr.put} DELETE ${tr.del} (lineage ${tr.del_lin}) LIST ${tr.lists}')
			assert lin == ms.lineage_gen, "the commit's base names the new generation"
			assert tr.lists == 0, 'no LIST inside the commit'
			assert s3_lineage_full_key(s3_lineage_prefix, 1) !in tr.blobs, 'the old generation purged by name after the base'
		}
	}
	assert gen_moved > 0, 'the heuristic compacted'
	s2_call('store-close', [h])
	h = s2_open(tr, true)
	ms := s2_ms(h)
	assert ms.feed_boot == boot && ms.lineage_gen > 1, 'the reopen trusts the compacted generation'
	s2_call('store-close', [h])
}

// ── 8. a lost rollup costs its own range once, never the rest ─────────────

fn test_s2_lost_rollup_reads_its_range_then_goes_on() {
	mut tr := &S2Transport{}
	mut h := s2_open(tr, false)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 331 {
		s2_append(h, seq) // 1,320 acts: five full rollup ranges, 40 past them
	}
	s2_call('store-close', [h])
	tr.blobs.delete(s2_roll_key(s3_lineage_prefix, 1, 257, 512))
	tr.start()
	h = s2_open(tr, true)
	tr.counting = false
	used := [s2_roll_key(s3_lineage_prefix, 1, 513, 768),
		s2_roll_key(s3_lineage_prefix, 1, 769, 1024), s2_roll_key(s3_lineage_prefix, 1, 1025, 1280)]
	acts := tr.per_key.keys().filter(it.contains('-S-')).len
	println('[s115-s2] rollup 257..512 lost, 1,320 acts: lineage GETs ${tr.get_lin} (bound ${s2_lin_bound(1320)} + 256), act GETs ${acts}, rollups 3-5 read ${used.map(tr.per_key[it])}, LIST ${tr.lists}')
	assert tr.lists == 0 && tr.twice() == 0, 'still no LIST, no key twice'
	assert tr.get_lin <= s2_lin_bound(1320) + 256, 'a lost rollup costs its range once: ${tr.get_lin} lineage GETs'
	for k in used {
		assert tr.per_key[k] == 1, 'rollup ${k} is still read'
	}
	assert s3_lineage_seg_key(s3_lineage_prefix, 1, 600) !in tr.per_key, 'acts inside a later rollup are not read'
	s2_feed_answers(h, boot, 2 * 330 - 5, 'rollup 2 lost')
	s2_call('store-close', [h])
}

// ── 9. S2b: the lineage folds at an open-for-write, as the refs log does ───

fn s2b_gen_keys(tr &S2Transport, gen i64) int {
	mut n := 0
	for k in tr.lineage_keys() {
		if k.contains('G-${s3_lineage_hex16(gen)}-') {
			n++
		}
	}
	return n
}

// A journal's lineage never compacts, so without a fold its rollups grow one
// GET at open for every 64 commits. An open-for-write that read fold_at
// rollups or more writes the whole lineage as the next generation's full
// object, has the base name it, and deletes the old generation by name. A
// read-only open never folds; an open below the bound writes nothing.
fn test_s2b_fold_at_open_for_write() {
	mut tr := &S2Transport{}
	mut h := s2_open_at(tr, false, 2)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 101 {
		s2_append(h, seq)
	}
	s2_call('store-close', [h])
	// 400 acts, 1 rollup: below the bound
	tr.start()
	h = s2_open_at(tr, false, 2)
	tr.counting = false
	assert s2_ms(h).lineage_gen == 1, 'one rollup is below the bound of 2: no fold, got generation ${s2_ms(h).lineage_gen}'
	assert tr.put == 0 && tr.del == 0, 'an open below the bound writes nothing: PUT ${tr.put} DELETE ${tr.del}'
	for seq in 101 .. 201 {
		s2_append(h, seq)
	}
	s2_call('store-close', [h])
	// 800 acts, 3 rollups: a read-only open never folds
	tr.start()
	h = s2_open_at(tr, true, 2)
	tr.counting = false
	before := tr.get_lin
	assert s2_ms(h).lineage_gen == 1 && tr.put == 0 && tr.del == 0, 'a read-only open never folds: generation ${s2_ms(h).lineage_gen} PUT ${tr.put} DELETE ${tr.del}'
	s2_feed_answers(h, boot, 395, 'before the fold')
	s2_call('store-close', [h])
	// the open-for-write folds once
	tr.start()
	h = s2_open_at(tr, false, 2)
	tr.counting = false
	println('[s115-s2b] fold at an open-for-write of 800 acts / 3 rollups: generation ${s2_ms(h).lineage_gen}, PUT ${tr.put} DELETE ${tr.del}, full object ${(tr.blobs[s3_lineage_full_key(s3_lineage_prefix,
		2)] or { []u8{} }).len} B; lineage GETs at the open before it ${before}')
	assert s2_ms(h).lineage_gen == 2, 'the open-for-write that read 3 rollups folds to generation 2, got ${s2_ms(h).lineage_gen}'
	assert s3_lineage_full_key(s3_lineage_prefix, 2) in tr.blobs, 'the fold PUTs the next generation\'s full object'
	assert s2b_gen_keys(tr, 1) == 0, 'the old generation is deleted by name: ${s2b_gen_keys(tr, 1)} keys left'
	_, lin, _ := s2_header((tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr())
	assert lin == 2, 'the base names generation 2, got ${lin}'
	assert tr.lists == 0, 'the fold sends no LIST'
	s2_call('store-close', [h])
	// the opens after it
	for ro in [true, false] {
		tr.start()
		h = s2_open_at(tr, ro, 2)
		tr.counting = false
		println('[s115-s2b] open (read-only ${ro}) after the fold: lineage GETs ${tr.get_lin} (before ${before}), LIST ${tr.lists}, PUT ${tr.put} DELETE ${tr.del}')
		assert tr.get_lin <= 3, 'after the fold the lineage is its full object: ${tr.get_lin} lineage GETs'
		assert tr.lists == 0 && tr.twice() == 0, 'LIST ${tr.lists}, keys twice ${tr.twice()}'
		assert tr.put == 0 && tr.del == 0, 'a second open below the bound writes nothing: PUT ${tr.put} DELETE ${tr.del}'
		assert s2_ms(h).feed_boot == boot, 'the fold keeps the epoch'
		s2_feed_answers(h, boot, 395, 'after the fold')
		s2_call('store-close', [h])
	}
}

// The base PUT fails after the fold's full object landed: the open succeeds,
// nothing of the old generation is deleted, and the next open reads it.
fn test_s2b_fold_crash_between_full_and_base() {
	mut tr := &S2Transport{}
	mut h := s2_open_at(tr, false, 2)
	boot := s2_ms(h).feed_boot
	for seq in 1 .. 201 {
		s2_append(h, seq)
	}
	s2_call('store-close', [h])
	old_keys := s2b_gen_keys(tr, 1)
	tr.put_answer['.cxstore-manifest'] = 503
	h = s2_open_at(tr, false, 2)
	assert s3_lineage_full_key(s3_lineage_prefix, 2) in tr.blobs, 'the fold\'s full object is PUT first'
	assert s2b_gen_keys(tr, 1) == old_keys, 'the old generation stays while the base names it: ${s2b_gen_keys(tr,
		1)} of ${old_keys} keys'
	// the process dies here (no close); a fresh boot over the same bucket
	tr.put_answer = map[string]int{}
	h = s2_open_at(tr, true, 2)
	assert s2_ms(h).lineage_gen == 1 && s2_ms(h).feed_boot == boot, 'the base still names generation 1: the reopen reads it (generation ${s2_ms(h).lineage_gen})'
	s2_feed_answers(h, boot, 395, 'reopened after the crashed fold')
	s2_call('store-close', [h])
	// the next open-for-write folds again and the base names what it wrote
	h = s2_open_at(tr, false, 2)
	g := s2_ms(h).lineage_gen
	_, lin, _ := s2_header((tr.blobs['.cxstore-manifest'] or { panic('no base') }).bytestr())
	println('[s115-s2b] crash between the fold\'s full object and the base: reopened on generation 1, the next open-for-write folds to ${g}, base names ${lin}')
	assert g >= 2 && lin == g, 'the next fold lands and the base names it: generation ${g}, base ${lin}'
	assert s2b_gen_keys(tr, 1) == 0, 'generation 1 is purged once the base names ${g}'
	s2_feed_answers(h, boot, 395, 'after the second fold')
	s2_call('store-close', [h])
}
