module store

import code { caps_set_all, is_err_value, render_canonical }
import compress.deflate
import cx
import cxstore
import os

// https://github.com/cx-home/cx-platform-store/issues/176 item (1): the erased bytes leave
// disk (design pstore176-a, issuecomment-7583558421; judged issuecomment-7584042191). A
// delete-doc of a laned payload erases it from every read; this file holds that its BYTES
// leave the store's files too:
//   (a) a payload in a sealed run object: delete-doc, then the store compaction — when the
//       compaction returns no file under the store root holds the payload's bytes, raw or
//       inside any run object (each pack object read through the pack reader, every run
//       blob decoded, every zlib run blob found in a raw file inflated); reopen, verify
//       valid, the erasure counted;
//   (b) a payload in the active log's run record: delete-doc, the seal, the rotation (the
//       log sealed into a segment), a flush and the close — the sealed run object holds the frame in the erased
//       form from the start, and no file holds the bytes; reopen, verify;
//   (c) the lane off (a classic payload document): delete-doc + compaction, the same scan;
//   (d) the codec: a run written today stays byte-equal (hand-built version-1 bytes) and
//       decodes unchanged; a run holding a frame in the erased form (version 2) decodes to
//       an entry with the same payload address and no payload, and re-encodes to the same
//       bytes; a reader that knows version 1 only (the seal's splice, and a version-1 byte
//       forged onto an erased frame) refuses it with an error, never a misread.
// Every scan first finds the payload's bytes before the erasure (the scan sees them).

fn ed_open(url string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn ed_append(j cx.Node, i int, val string) string {
	ev := (cx.parse('[fact n=${i} k="${val}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r) && r.is_element(), 'append ${i}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn ed_sid(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

fn ed_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(ed_sid(j)), cx.mk_string(addr)]) or {
		panic('delete')
	}
	return render_canonical(r)
}

fn ed_read(j cx.Node, seq int) cx.Element {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq))]) or { panic('read') }
	assert r.is_element(), 'read ${seq}: ${render_canonical(r)}'
	return *r.element()
}

fn ed_verify(j cx.Node) cx.Element {
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	assert r.is_element(), 'verify: ${render_canonical(r)}'
	return *r.element()
}

fn ed_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn ed_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_ed176_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// EdScan — where a scan of the store root found the marker, and how many run objects it read
struct EdScan {
mut:
	hits  []string
	runs  int // run objects decoded (pack objects + zlib blobs found raw in a file)
	files int
}

fn ed_has(b []u8, m string) bool {
	return b.bytestr().contains(m)
}

// ed_scan — every file under `root`: its raw bytes; every run blob found raw in it (the
// magic, the zlib form) inflated; and, for a pack, every object through the pack reader
// (its per-entry compression undone), a run object's body decoded
fn ed_scan(root string, m string) EdScan {
	mut s := EdScan{}
	magic := jrun_blob_magic.bytes()
	for p in os.walk_ext(root, '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		s.files++
		raw := os.read_bytes(p) or {
			s.hits << 'unreadable:${p}'
			continue
		}
		if ed_has(raw, m) {
			s.hits << 'raw:${p}'
		}
		mut at := 0
		for at + magic.len + 3 < raw.len {
			idx := ed_index(raw, magic, at)
			if idx < 0 {
				break
			}
			at = idx + 1
			form := raw[idx + magic.len]
			if form != jrun_form_zlib {
				continue // a raw-form run body: the raw scan above sees its bytes
			}
			// the zlib stream: a 2-byte header, then deflate (trailing bytes ignored)
			r := deflate.decompress_raw_with_consumed(raw[idx + magic.len + 3..]) or {
				continue // the magic's bytes inside something else
			}
			s.runs++
			if ed_has(r.decoded, m) {
				s.hits << 'zrun:${p}@${idx}'
			}
		}
		if p.ends_with('.cxpack') {
			rd := cxstore.open_pack(p) or {
				s.hits << 'pack-unreadable:${p}'
				continue
			}
			for h in rd.hashes() {
				obj := rd.get(h) or {
					s.hits << 'object-unreadable:${p}:${h.hex()}'
					continue
				}
				if ed_has(obj, m) {
					s.hits << 'object:${p}:${h.hex()}'
				}
				if obj.len > magic.len && obj[..magic.len] == magic {
					body := jrun_blob_decode(obj.bytestr()) or {
						s.hits << 'run-undecodable:${p}:${h.hex()}'
						continue
					}
					s.runs++
					if ed_has(body, m) {
						s.hits << 'run-object:${p}:${h.hex()}'
					}
				}
			}
			rd.close()
		}
	}
	return s
}

fn ed_index(b []u8, pat []u8, from int) int {
	for i in from .. b.len - pat.len + 1 {
		if b[i] == pat[0] && b[i..i + pat.len] == pat {
			return i
		}
	}
	return -1
}

// ed_sealed_frame — the frame of `seq` as the sealed run object holding it stores it
fn ed_sealed_frame(sid int, seq int) ?(JrnRunFrame, string) {
	mut ms := store_lookup(sid) or { return none }
	cat := jrun_catalog(mut ms) or { return none }
	for c in cat {
		if seq >= c.first_seq && seq < c.first_seq + c.count {
			run := jrun_sealed_read(ms, c.key) or { return none }
			return run.frames[seq - c.first_seq], c.key
		}
	}
	return none
}

// (a) a payload in a sealed run object
fn test_erased_payload_leaves_a_sealed_run_at_compaction() {
	root := ed_root('a')
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mk := 'ERZ176MKaQ9'
	url := 'file://${root}/s'
	j := ed_open(url, true)
	mut addrs := []string{}
	for i in 1 .. 121 {
		addrs << ed_append(j, i, if i == 3 { mk } else { 'v${i}' })
	}
	sid := ed_sid(j)
	f0, key0 := ed_sealed_frame(sid, 3) or { panic('seq 3 is not in a sealed run') }
	assert f0.payload.contains(mk)
	pre := ed_scan(root, mk)
	assert pre.hits.len > 0, 'the scan sees the payload before the erasure (${pre.files} files, ${pre.runs} runs)'
	println('ED-176 (a) before: ${pre.hits.len} hits ${pre.hits} runs=${pre.runs} files=${pre.files}')
	head := jrn_entry_attr(ed_verify(j), 'head-hash')
	assert ed_delete(j, addrs[2]) == 'true'
	mut ms := store_lookup(sid) or { panic('store') }
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	// when the compaction returns: no file holds the bytes, the old run object is gone
	post := ed_scan(root, mk)
	println('ED-176 (a) after compaction: ${post.hits.len} hits ${post.hits} runs=${post.runs} files=${post.files}')
	assert post.runs > 0, 'the scan read run objects'
	assert post.hits.len == 0, 'the erased payload is still on disk after the compaction: ${post.hits}'
	f1, key1 := ed_sealed_frame(sid, 3) or { panic('seq 3 has no sealed run after the compaction') }
	assert key1 != key0, 'the run object holding seq 3 was re-sealed under a new key'
	assert f1.payload == '', 'seq 3 is in the erased form: ${f1.payload}'
	assert f1.hash == f0.hash
	assert (store_get_blob_local(ms, key0) or { '' }) == '', 'the old run object still reads'
	// the reads: seq 3 erased, its neighbours whole, the chain unchanged
	assert !jrn_entry_event(ed_read(j, 3)).is_element()
	assert jrn_entry_attr(ed_read(j, 3), 'payload') == addrs[2]
	assert jrn_entry_event(ed_read(j, 4)).is_element()
	v := ed_verify(j)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'head-hash') == head
	assert jrn_entry_attr(v, 'unattributed-missing') == '1', 'verify: ${render_canonical(cx.mk_element(v))}'
	ed_close(j)
	// a fresh directory and a reopen
	jrn_run_dir_drop(sid)
	j2 := ed_open(url, true)
	assert !jrn_entry_event(ed_read(j2, 3)).is_element()
	assert jrn_entry_event(ed_read(j2, 4)).is_element()
	assert jrn_entry_event(ed_read(j2, 119)).is_element()
	v2 := ed_verify(j2)
	assert jrn_entry_attr(v2, 'valid') == 'true', 'verify after reopen: ${render_canonical(cx.mk_element(v2))}'
	assert jrn_entry_attr(v2, 'head-hash') == head
	assert jrn_entry_attr(v2, 'unattributed-missing') == '1'
	assert ed_delete(j2, addrs[2]) == 'false'
	ed_append(j2, 121, 'v121')
	ed_close(j2)
	again := ed_scan(root, mk)
	assert again.hits.len == 0, 'after the reopen: ${again.hits}'
}

// (b) a payload in the active log's run record: the seal writes it erased, the rotation
// lets the record go
fn test_erased_payload_leaves_the_active_log_at_seal_and_rotation() {
	root := ed_root('b')
	g_jrun_seal_bytes = 1 << 30 // seals only where this case makes them
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mk := 'ERZ176MKbQ9'
	url := 'file://${root}/s'
	j := ed_open(url, true)
	mut addrs := []string{}
	for i in 1 .. 31 {
		addrs << ed_append(j, i, if i == 5 { mk } else { 'v${i}' })
	}
	sid := ed_sid(j)
	mut ms := store_lookup(sid) or { panic('store') }
	assert (jrun_catalog(mut ms) or { panic(err) }).len == 0, 'nothing sealed yet'
	pre := ed_scan(root, mk)
	println('ED-176 (b) before: ${pre.hits.len} hits ${pre.hits} files=${pre.files}')
	assert pre.hits.len > 0, 'the scan sees the payload in the active log'
	head := jrn_entry_attr(ed_verify(j), 'head-hash')
	assert ed_delete(j, addrs[4]) == 'true'
	assert store_jrun_seal(mut ms) or { panic(err) }
	f1, _ := ed_sealed_frame(sid, 5) or { panic('seq 5 not sealed') }
	assert f1.payload == '', 'the seal wrote seq 5 in the erased form: ${f1.payload}'
	// the rotation (the log sealed into a segment: the run records the seal sealed are not
	// carried); a flush and the close after it. The record stays on disk until a rotation:
	// a flush alone does not rotate a log that holds no refs records (run_seal_due)
	store_cxpack_seal_log(mut ms) or { panic('rotation: ${err.msg()}') }
	mid := ed_scan(root, mk)
	println('ED-176 (b) after seal + rotation: ${mid.hits.len} hits ${mid.hits} runs=${mid.runs} files=${mid.files}')
	assert mid.hits.len == 0, 'the erased payload is still on disk after the seal and the rotation: ${mid.hits}'
	ed_append(j, 31, 'v31')
	ed_close(j)
	post := ed_scan(root, mk)
	println('ED-176 (b) after an append and the close: ${post.hits.len} hits ${post.hits} runs=${post.runs} files=${post.files}')
	assert post.runs > 0, 'the scan read run objects'
	assert post.hits.len == 0, 'the erased payload is on disk after the close: ${post.hits}'
	jrn_run_dir_drop(sid)
	j2 := ed_open(url, true)
	assert !jrn_entry_event(ed_read(j2, 5)).is_element()
	assert jrn_entry_event(ed_read(j2, 6)).is_element()
	v := ed_verify(j2)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'unattributed-missing') == '1', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(ed_read(j2, 30), 'hash') == head
	ed_close(j2)
}

// (c) the lane off: a classic payload document, delete-doc, compaction
fn test_erased_classic_payload_leaves_disk_at_compaction() {
	root := ed_root('c')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mk := 'ERZ176MKcQ9'
	url := 'file://${root}/s'
	j := ed_open(url, false)
	mut addrs := []string{}
	for i in 1 .. 11 {
		addrs << ed_append(j, i, if i == 2 { mk } else { 'v${i}' })
	}
	sid := ed_sid(j)
	assert (jrun_frame_of(sid, 'acme', '', 2) or { JrunFrame{} }).seq == 0, 'seq 2 is a classic entry'
	pre := ed_scan(root, mk)
	println('ED-176 (c) before: ${pre.hits.len} hits ${pre.hits} files=${pre.files}')
	assert pre.hits.len > 0, 'the scan sees the payload document'
	assert ed_delete(j, addrs[1]) == 'true'
	mut ms := store_lookup(sid) or { panic('store') }
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	post := ed_scan(root, mk)
	println('ED-176 (c) after compaction: ${post.hits.len} hits ${post.hits} files=${post.files}')
	assert post.hits.len == 0, 'the deleted classic payload is still on disk after the compaction: ${post.hits}'
	v := ed_verify(j)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	println('ED-176 (c) verify: ${render_canonical(cx.mk_element(v))}')
	ed_close(j)
}

// (d) the codec: version 1 byte-equal, the erased form (version 2), and its refusal by a
// version-1 reader

fn ed_str(mut b []u8, s string) {
	b << u8(s.len)
	b << s.bytes()
}

// ed_v1_bytes — a two-frame run of today's form, by hand from THE BYTES (version 1)
fn ed_v1_bytes(d1 []u8, d2 []u8) []u8 {
	mut b := []u8{}
	b << u8(1) // version
	ed_str(mut b, 'acme')
	ed_str(mut b, '')
	ed_str(mut b, 'sha2-256')
	b << u8(7) // first seq
	b << u8(0) // prev: genesis
	// frame 1: actor new (0) 'u', authority new (1) 'g', ts kind 2 'ts-one', payload, digest
	b << u8(0)
	ed_str(mut b, 'u')
	b << u8(1)
	ed_str(mut b, 'g')
	b << u8(2)
	ed_str(mut b, 'ts-one')
	ed_str(mut b, '[fact n=1]')
	b << d1
	// frame 2: actor 0, authority new (2) 'h', ts 'ts-two', payload, digest
	b << u8(0)
	b << u8(2)
	ed_str(mut b, 'h')
	b << u8(2)
	ed_str(mut b, 'ts-two')
	ed_str(mut b, '[fact n=2]')
	b << d2
	return b
}

fn ed_run(d1 string, d2 string) JrnRun {
	return JrnRun{
		tenant:    'acme'
		stream:    ''
		algo:      'sha2-256'
		first_seq: 7
		prev_hash: jrn_genesis_prev
		frames:    [
			JrnRunFrame{
				actor:     'u'
				authority: 'g'
				ts:        'ts-one'
				payload:   '[fact n=1]'
				hash:      d1
			},
			JrnRunFrame{
				actor:     'u'
				authority: 'h'
				ts:        'ts-two'
				payload:   '[fact n=2]'
				hash:      d2
			},
		]
	}
}

fn test_erased_form_codec_golden_and_refusal() {
	d1 := []u8{len: 32, init: u8(0xab)}
	d2 := []u8{len: 32, init: u8(index)}
	h1 := 'sha2-256:' + d1.hex()
	h2 := 'sha2-256:' + d2.hex()
	// today's form: byte-equal, decoded unchanged
	want := ed_v1_bytes(d1, d2)
	run := ed_run(h1, h2)
	got := jrn_run_encode(&run) or { panic(err) }
	assert got == want, 'a run of today encodes as THE BYTES v1:\n  got  ${got.hex()}\n  want ${want.hex()}'
	dec := jrn_run_decode(want) or { panic(err) }
	assert dec.first_seq == 7 && dec.prev_hash == jrn_genesis_prev && dec.frames.len == 2
	assert dec.frames[0].payload == '[fact n=1]' && dec.frames[1].payload == '[fact n=2]'
	assert dec.frames[1].authority == 'h' && dec.frames[1].ts == 'ts-two' && dec.frames[1].hash == h2
	e0 := jrn_run_entry(&dec, 0)
	addr1 := jrn_run_payload_addr('[fact n=1]')
	assert jrn_entry_attr(e0.element(), 'payload') == addr1
	// the erased form: version 2; frame 1's payload text replaced by the erased form —
	// uv(jrn_run_payload_max + 1) = 0x81 0x80 0x04, the form byte 0x01 (sha2-256), the
	// address's 32 raw bytes; frame 2 as in version 1
	raw1 := sha256_raw('[fact n=1]')
	mut v2 := []u8{}
	v2 << u8(2)
	ed_str(mut v2, 'acme')
	ed_str(mut v2, '')
	ed_str(mut v2, 'sha2-256')
	v2 << u8(7)
	v2 << u8(0)
	v2 << u8(0)
	ed_str(mut v2, 'u')
	v2 << u8(1)
	ed_str(mut v2, 'g')
	v2 << u8(2)
	ed_str(mut v2, 'ts-one')
	v2 << [u8(0x81), 0x80, 0x04, 0x01]
	v2 << raw1
	v2 << d1
	v2 << want[want.len - (1 + 1 + 1 + 'h'.len + 1 + 1 + 'ts-two'.len + 1 + '[fact n=2]'.len +
		32)..]
	dv2 := jrn_run_decode(v2) or { panic('the erased form does not decode: ${err.msg()}') }
	assert dv2.frames.len == 2
	assert dv2.frames[0].payload == '', 'an erased frame carries no payload'
	assert dv2.frames[0].hash == h1 && dv2.frames[0].actor == 'u' && dv2.frames[0].ts == 'ts-one'
	assert dv2.frames[1].payload == '[fact n=2]'
	// the entry it stands for is the classic one: the same payload address, the same text
	assert render_canonical(jrn_run_entry(&dv2, 0)) == render_canonical(e0)
	assert render_canonical(jrn_run_entry(&dv2, 1)) == render_canonical(jrn_run_entry(&dec, 1))
	re := jrn_run_encode(&dv2) or { panic(err) }
	assert re == v2, 'the erased run re-encodes to its bytes:\n  got  ${re.hex()}\n  want ${v2.hex()}'
	// a version-1 reader refuses it: the seal's splice (records of version 1 only) …
	mut acc := jrun_splice_raw()
	mut fin := []JrunSpliceOut{}
	mut refused := ''
	jrun_splice_record(mut acc, mut fin, v2, 2) or { refused = err.msg() }
	assert refused != '', 'a version-1 reader took a version-2 run'
	// … and an erased frame under a forged version-1 byte is refused, never read as text
	mut forged := v2.clone()
	forged[0] = 1
	if r := jrn_run_decode(forged) {
		assert false, 'an erased frame read under version 1: ${r.frames.len} frames'
	}
	// an unknown erased form byte is refused
	mut bad := v2.clone()
	bad[ed_index(v2, [u8(0x81), 0x80, 0x04, 0x01], 0) + 3] = 0x07
	if _ := jrn_run_decode(bad) {
		assert false, 'an unknown erased form read'
	}
	// as a run blob, through the blob codec
	blob := jrun_blob_encode(v2)
	assert (jrun_blob_decode(blob) or { panic(err) }) == v2
}

fn sha256_raw(s string) []u8 {
	a := jrn_run_payload_addr(s)
	return jrn_run_digest_raw(a, 'sha2-256', 32) or { panic('addr') }
}
