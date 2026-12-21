module store

// store_active_log_test.v — the cxpack ACTIVE LOG (cx-platform-store#11;
// cxstore/objectstore_pack_active.v). A flush appends its delta to one log and
// fsyncs it instead of writing a segment pack per mutation; the log seals into
// one segment at the store's seal point. Pinned here: no segment per flush,
// reopen replays the log, a torn tail is cut and the records before it kept,
// a seal writes one segment and empties the log, a crash between the seal's
// rename and the log's reset only duplicates objects, and compaction empties
// the log.
import code { caps_set_all, render_canonical }
import cx
import cxstore
import os

fn al_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cxpack_active_${tag}_${os.getpid()}')
}

fn al_new(root string, seal int) &MemStore {
	return &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		pack_seal: seal
	}
}

fn al_put(mut ms MemStore, text string) string {
	doc := cx.parse(text) or { panic('parse: ${text}') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash: ${c}') }
	store_put_canonical(mut ms, h, c) or { panic('put: ' + err.msg()) }
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	return h
}

fn al_segs(root string) int {
	mut n := 0
	for e in os.ls(root) or { []string{} } {
		if cxpack_seg_index(e) >= 0 {
			n++
		}
	}
	return n
}

fn al_log(root string) string {
	return os.join_path(root, '.cxpack-active')
}

fn test_flushes_append_to_the_log_and_reopen_replays_it() {
	caps_set_all()
	root := al_root('replay')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 20 {
		hs << al_put(mut ms, '[rec [id ${i}] [v "value ${i}"]]')
	}
	assert al_segs(root) == 0, 'twenty flushes under the default seal point must write no segment pack (found ${al_segs(root)})'
	assert os.file_size(al_log(root)) > 16, 'the flushes must be in the active log'
	mut ms2 := al_new(root, 0)
	store_cxpack_load(mut ms2) or { panic('reload: ' + err.msg()) }
	assert store_root_keys(ms2) == hs, 'reopen must replay every logged document, in order'
	for h in hs {
		assert (store_doc_text(ms2, h) or { '' }) == (store_doc_text(ms, h) or { 'x' })
	}
}

fn test_a_torn_tail_is_cut_and_the_records_before_it_kept() {
	caps_set_all()
	root := al_root('torn')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	h1 := al_put(mut ms, '[a [x 1]]')
	h2 := al_put(mut ms, '[b [y 2]]')
	whole := os.file_size(al_log(root))
	// what a kill mid-append leaves: a record header and part of its body
	mut f := os.open_append(al_log(root)) or { panic('open log') }
	f.write([u8(0), 0, 0, 32, 0, 0, 1, 0, 9, 9, 9]) or { panic('write torn') }
	f.close()
	mut ms2 := al_new(root, 0)
	store_cxpack_load(mut ms2) or {
		panic('a torn log tail must open at the last whole record: ${err.msg()}')
	}
	assert store_doc_present(ms2, h1) && store_doc_present(ms2, h2)
	assert os.file_size(al_log(root)) == whole, 'the torn tail must be cut back to the last whole record'
	// and the next flush appends after it
	h3 := al_put(mut ms2, '[c [z 3]]')
	mut ms3 := al_new(root, 0)
	store_cxpack_load(mut ms3) or { panic('reload after the cut: ' + err.msg()) }
	assert store_doc_present(ms3, h3)
}

fn test_the_log_seals_into_one_segment_and_empties() {
	caps_set_all()
	root := al_root('seal')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 8)
	mut hs := []string{}
	for i in 0 .. 12 {
		hs << al_put(mut ms, '[rec [id ${i}] [v "value ${i}"]]')
	}
	assert al_segs(root) >= 1, 'the log must seal into a segment past its seal point'
	assert ms.obj_pack.active_count() < 8, 'a seal empties the log (holds ${ms.obj_pack.active_count()})'
	mut ms2 := al_new(root, 8)
	store_cxpack_load(mut ms2) or { panic('reload: ' + err.msg()) }
	assert store_root_keys(ms2) == hs
}

fn test_a_crash_between_seal_and_reset_only_duplicates() {
	caps_set_all()
	root := al_root('crash')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	h1 := al_put(mut ms, '[a [x 1]]')
	h2 := al_put(mut ms, '[b [y 2]]')
	before := os.read_bytes(al_log(root)) or { panic('read log') }
	store_cxpack_seal_log(mut ms) or { panic('seal: ' + err.msg()) }
	assert al_segs(root) == 1
	// the reset never happened: the log still holds what the segment holds
	os.write_file_array(al_log(root), before) or { panic('restore log') }
	mut ms2 := al_new(root, 0)
	store_cxpack_load(mut ms2) or {
		panic('a log duplicating a sealed segment must open: ${err.msg()}')
	}
	assert store_root_keys(ms2) == [h1, h2]
	assert ms2.obj_pack.active_count() == 0, 'objects a pack already holds are not held twice'
}

fn test_compaction_empties_the_log() {
	caps_set_all()
	root := al_root('compact')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	h1 := al_put(mut ms, '[a [x 1]]')
	h2 := al_put(mut ms, '[b [y 2]]')
	store_cxpack_compact(mut ms) or { panic('compact: ' + err.msg()) }
	assert ms.obj_pack.active_count() == 0
	assert os.file_size(al_log(root)) == 16, 'compaction folds the log into store.cxpack and empties it (a v2 header)'
	mut ms2 := al_new(root, 0)
	store_cxpack_load(mut ms2) or { panic('reload: ' + err.msg()) }
	assert store_root_keys(ms2) == [h1, h2]
}

// ── the WAL — the active log as the store's WRITE-AHEAD LOG
// (cx-platform-store#17; cxstore/objectstore_pack_active.v, store_cxpack.v).
// A flush's objects AND the manifest lines naming them are one append and one
// fsync; the manifest receives the lines when the log seals (with a W line) or
// a checkpoint subsumes them. Pinned: one fsync per put and none on the
// manifest; a reopen with the lines only in the log; a seal moves them; a
// crash between the seal's manifest append and the log's reset applies none
// twice; a checkpoint's W line skips the lines it holds and applies the rest;
// a torn manifest tail under an intact log; a v1 log still opens.
fn wal_reopen(root string, seal int) &MemStore {
	mut ms := al_new(root, seal)
	store_cxpack_load(mut ms) or { panic('reopen: ${err.msg()}') }
	return ms
}

fn wal_manifest(root string) string {
	return os.read_file(os.join_path(root, cxpack_manifest)) or { '' }
}

fn test_a_put_is_one_fsync_and_the_manifest_is_not_touched() {
	caps_set_all()
	root := al_root('wal1')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	al_put(mut ms, '[z [w 0]]')
	_, s0, _ := ms.obj_pack.active_log_stats()
	m0 := ms.manifest_log.syncs
	for i in 1 .. 41 {
		al_put(mut ms, '[a [x ${i}]]')
	}
	_, s1, _ := ms.obj_pack.active_log_stats()
	assert s1 - s0 == 40, 'one log fsync per put (${s1 - s0} for 40)'
	assert ms.manifest_log.syncs == m0, 'a put fsyncs no manifest'
	assert !wal_manifest(root).contains('D\t'), 'the lines are in the log, not the manifest, until a seal'
}

fn test_a_reopen_applies_the_lines_the_log_carries() {
	caps_set_all()
	root := al_root('wal2')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 25 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs
	// and a reopened store keeps appending to the same log
	hs << al_put(mut r, '[b [y 1]]')
	mut r2 := wal_reopen(root, 0)
	assert store_root_keys(r2) == hs
}

fn test_a_seal_moves_the_lines_to_the_manifest_with_its_w_line() {
	caps_set_all()
	root := al_root('wal3')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 8)
	mut hs := []string{}
	for i in 0 .. 20 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	m := wal_manifest(root)
	assert m.contains('D\t') && m.contains('W\t'), 'a seal appends the lines and a W line: ${m.len} bytes'
	mut r := wal_reopen(root, 8)
	assert store_root_keys(r) == hs
}

fn test_a_crash_between_the_seal_append_and_the_log_reset_applies_nothing_twice() {
	caps_set_all()
	root := al_root('wal4')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 6 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	// an alias set then removed: replayed twice, the removal would still win,
	// but the W line must keep the log's lines from replaying at all
	store_alias_put(mut ms, 'tmp', hs[0])
	store_cxpack_flush(mut ms) or { panic(err) }
	store_alias_remove(mut ms, 'tmp')
	store_cxpack_flush(mut ms) or { panic(err) }
	before := os.read_bytes(al_log(root)) or { panic('read log') }
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	// the reset never happened
	os.write_file_array(al_log(root), before) or { panic('restore log') }
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs
	assert store_alias_names(r).len == 0
	text, _, n := r.obj_pack.active_refs_state()
	assert text == '' && n >= 6, 'every refs record of the unreset log is known held (${n}, ${text.len})'
	// the next put lands and a reopen sees exactly the six docs plus it
	hs << al_put(mut r, '[c [z 1]]')
	mut r2 := wal_reopen(root, 0)
	assert store_root_keys(r2) == hs
}

fn test_a_checkpoint_w_line_skips_what_it_holds_and_applies_the_rest() {
	caps_set_all()
	root := al_root('wal5')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 5 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	store_cxpack_checkpoint_mode(mut ms, true) or { panic('checkpoint: ${err.msg()}') }
	assert wal_manifest(root).contains('W\t'), 'the checkpoint names the log lines it holds'
	for i in 5 .. 9 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs
	text, _, n := r.obj_pack.active_refs_state()
	assert n == 9 && text.count('D\t') == 4, 'four records after the checkpoint are the manifest-less ones (n=${n})'
}

fn test_a_torn_manifest_tail_under_an_intact_log_reopens() {
	caps_set_all()
	root := al_root('wal6')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 4 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	before := os.read_bytes(al_log(root)) or { panic('read log') }
	mp := os.join_path(root, cxpack_manifest)
	m0 := os.read_file(mp) or { '' }
	store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
	m1 := os.read_file(mp) or { panic('manifest') }
	// the seal's append was cut mid-line and the log never reset
	torn := m1[..m0.len + (m1.len - m0.len) / 2]
	os.write_file(mp, torn) or { panic(err) }
	os.write_file_array(al_log(root), before) or { panic('restore log') }
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs
}

fn wal_u32(d []u8, at int) int {
	return int((u32(d[at]) << 24) | (u32(d[at + 1]) << 16) | (u32(d[at + 2]) << 8) | u32(d[at + 3]))
}

fn test_a_v1_log_still_opens() {
	// the classic log form (a fresh CXPKLOG5, rewritten to v1) is this case's
	// subject: it runs with the run lane off, the form CX_JRN_RUN=0 keeps
	// (store#151 P10, RULED: JRNRUN-1; a log a lane-on store creates is v6)
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := al_root('wal7')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 3 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	// rewrite the root into the pre-#17 layout: a v1 log holding the object
	// records only, the lines in the manifest
	d := os.read_bytes(al_log(root)) or { panic('read log') }
	assert d[..8].bytestr() == 'CXPKLOG5' // a fresh log, compact lineage records (LOG-151 (3))
	mut v1 := 'CXPKLOG1'.bytes()
	mut lines := ''
	mut at := 16
	for at + 8 <= d.len {
		kl := wal_u32(d, at)
		bl := wal_u32(d, at + 4)
		end := at + 8 + kl + bl + 4
		if kl == 0 {
			// a v3 log's refs records are in the packed byte form (cx-private#784)
			lines += (cxstore.digest_unpack(d[at + 8..at + 8 + bl]) or { panic(err) }).bytestr()
		} else {
			v1 << d[at..end]
		}
		at = end
	}
	mp := os.join_path(root, cxpack_manifest)
	os.write_file(mp, (os.read_file(mp) or { '' }) + lines) or { panic(err) }
	os.write_file_array(al_log(root), v1) or { panic(err) }
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs
	// and the next put appends a refs record to it, which the next open applies
	hs << al_put(mut r, '[b [y 2]]')
	mut r2 := wal_reopen(root, 0)
	assert store_root_keys(r2) == hs
}

fn test_a_pack_rewrite_that_is_not_a_seal_carries_the_lines_into_the_new_log() {
	caps_set_all()
	root := al_root('wal8')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := al_new(root, 0)
	mut hs := []string{}
	for i in 0 .. 3 {
		hs << al_put(mut ms, '[a [x ${i}]]')
	}
	// a backend-level reset (a key rotation's or a shred's pack rewrite takes
	// this path) with the lines still only in the log
	ms.obj_pack.active_seal_now() or { panic('seal: ${err.msg()}') }
	assert !wal_manifest(root).contains('D\t'), 'nothing reached the manifest'
	mut r := wal_reopen(root, 0)
	assert store_root_keys(r) == hs, 'the new log carries the lines under its own generation'
}
