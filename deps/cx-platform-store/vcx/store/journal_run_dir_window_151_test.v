module store

// cx-platform-store#151 ADDENDUM 7 (design-store151e 20:09 ET 12-08), piece P6
// jrn-dir-window: the run directory holds only streams with runs NOT yet sealed.
// A sealed stream's runs are listed by a run list of its own (the catalog's
// codec, that stream's rows), named by the stream's list alias; the store-wide
// run catalog (cx-journal/runs) is no longer written.
//   (1) file:// store, 2,000 streams, one laned append each, a seal: the
//       directory holds no stream, and every entry still reads back;
//   (2) that store reopened (no unsealed run in the log): a touch leaves the
//       directory empty; every stream's head and entry 1 read back equal; an
//       append continues at seq 2 on entry 1's hash;
//   (3) 20,000 sealed streams, then 10 new streams appended and sealed: the
//       seal's commit moves <= 10 list aliases and writes <= 8 KB of list +
//       head bytes; no cx-journal/runs alias.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

const jdw_tenant = 'tenant-w'

// the list aliases' prefix (journal_run_seal.v's jrun_list_alias_pre)
const jdw_list_pre = 'cx-journal/runs/'

fn jdw_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_dw_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jdw_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jdw_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jdw_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

fn jdw_append(j cx.Node, stream string, i int) cx.Node {
	ev := (cx.parse('[turn i="${i}" s="${stream}"]') or { panic('parse') }).elements[0]
	kv := [cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none'))]
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T21:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000:03}Z')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(kv), opts]) or {
		panic('append ${stream}')
	}
	assert !is_err_value(r), 'append ${stream}: ${render_canonical(r)}'
	return r
}

fn jdw_journal(j cx.Node) &Journal {
	jj, _, _ := jrn_get_open(j)
	return jj
}

fn jdw_ms(j cx.Node) &MemStore {
	return store_lookup(jdw_journal(j).store_id) or { panic('store') }
}

fn jdw_dir_len(j cx.Node) int {
	dir := jrn_run_dir(jdw_journal(j).store_id, true)
	dir.mu.rlock()
	n := dir.streams.len
	dir.mu.runlock()
	return n
}

fn jdw_dir_keys(j cx.Node) []string {
	dir := jrn_run_dir(jdw_journal(j).store_id, true)
	dir.mu.rlock()
	mut ks := []string{}
	for k, st in dir.streams {
		ks << '${k.all_after('\x00')}:${st.runs.map('${it.first_seq}+${it.count}${if it.sealed != '' { 's' } else { 'l' }}').join('/')}'
	}
	dir.mu.runlock()
	ks.sort()
	return ks
}

// jdw_dir_sealed — the streams of the directory with no run outside a sealed object
// (none: every stream there holds a run of the log; https://github.com/cx-home/cx-platform-store/issues/193)
fn jdw_dir_sealed(j cx.Node) []string {
	dir := jrn_run_dir(jdw_journal(j).store_id, true)
	dir.mu.rlock()
	mut out := []string{}
	for k, st in dir.streams {
		if st.runs.all(it.sealed != '') {
			out << k.all_after('\x00')
		}
	}
	dir.mu.runlock()
	out.sort()
	return out
}

fn jdw_seal(j cx.Node) {
	mut ms := jdw_ms(j)
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic('flush: ${err.msg()}') }
	ok := store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
	store_lock_exit(mut ms)
	assert ok, 'the seal did not run'
}

// jdw_entry — entry `seq` of `stream` as the run lane answers it ('' none)
fn jdw_entry(j cx.Node, stream string, seq int) string {
	jj := jdw_journal(j)
	e := jrn_run_entry_at(jj.store_id, jj.tenant, stream, seq) or { return '' }
	p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, stream, seq) or { '<none>', '' }
	return render_canonical(e) + '|' + p
}

fn jdw_head(j cx.Node, stream string) (string, string) {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { panic('head') }
	assert h.is_element(), 'head of ${stream}: ${render_canonical(h)}'
	return jrn_entry_attr(h.element(), 'seq'), jrn_entry_attr(h.element(), 'hash')
}

fn jdw_lists(ms &MemStore) map[string]string {
	mut out := map[string]string{}
	for nm in store_alias_names(ms) {
		if nm.starts_with(jdw_list_pre) {
			out[nm] = store_alias(ms, nm) or { '' }
		}
	}
	return out
}

fn jdw_dir_bytes(d string) i64 {
	mut n := i64(0)
	for f in os.walk_ext(d, '') {
		n += i64(os.file_size(f))
	}
	return n
}

// ── (1) the seal empties the directory ─────────────────────────────────────

const jdw_n1 = 2000

fn test_seal_leaves_no_sealed_stream_in_the_directory_151() {
	root := jdw_root('one')
	g_jrun_seal_bytes = 1 << 30 // no seal but the ones this case makes
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jdw_open('file://${root}/s')
	mut want := map[string]string{}
	for i in 0 .. jdw_n1 {
		jdw_append(j, 'a${i}', i)
	}
	for i in 0 .. jdw_n1 {
		want['a${i}'] = jdw_entry(j, 'a${i}', 1)
		assert want['a${i}'] != '', 'a${i}#1 before the seal'
	}
	assert jdw_dir_len(j) == jdw_n1
	jdw_seal(j)
	n := jdw_dir_len(j)
	assert n == 0, 'the directory holds ${n} streams after the seal (want 0)'
	for i in 0 .. jdw_n1 {
		got := jdw_entry(j, 'a${i}', 1)
		assert got == want['a${i}'], 'a${i}#1 after the seal\n  got  ${got}\n  want ${want['a${i}']}'
	}
	assert jdw_entry(j, 'a7', 2) == '', 'an entry past the head'
	first, last := jrn_run_span(jdw_journal(j).store_id, jdw_tenant, 'a7')
	assert first == 1 && last == 1, 'span of a sealed stream ${first}..${last}'
	jdw_close(j)
}

// ── (2) reopen: the directory stays empty; heads, entries, the chain go on ─

fn test_reopen_keeps_sealed_streams_out_of_the_directory_151() {
	root := jdw_root('two')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jdw_open(url)
	mut want := map[string]string{}
	mut heads := map[string]string{}
	for i in 0 .. jdw_n1 {
		jdw_append(j, 'a${i}', i)
	}
	jdw_seal(j)
	for i in 0 .. jdw_n1 {
		want['a${i}'] = jdw_entry(j, 'a${i}', 1)
		s, h := jdw_head(j, 'a${i}')
		assert s == '1', 'a${i} head seq ${s}'
		heads['a${i}'] = h
	}
	jdw_close(j)
	j2 := jdw_open(url)
	// a touch: one entry read, one head
	_ = jdw_entry(j2, 'a0', 1)
	_, _ = jdw_head(j2, 'a1')
	n := jdw_dir_len(j2)
	assert n == 0, 'the reopened directory holds ${n} streams after a touch (want 0)'
	for i in 0 .. jdw_n1 {
		got := jdw_entry(j2, 'a${i}', 1)
		assert got == want['a${i}'], 'a${i}#1 after the reopen\n  got  ${got}\n  want ${want['a${i}']}'
		s, h := jdw_head(j2, 'a${i}')
		assert s == '1' && h == heads['a${i}'], 'a${i} head after the reopen: ${s} ${h}'
	}
	assert jdw_dir_len(j2) == 0, 'reads put streams into the directory'
	// the chain goes on at seq 2 on entry 1's hash
	r := jdw_append(j2, 'a7', 99)
	assert r.is_element()
	assert jrn_entry_attr(r.element(), 'seq') == '2', 'the append after the reopen: ${render_canonical(r)}'
	assert jrn_entry_attr(r.element(), 'prev-hash') == heads['a7']
	assert jdw_dir_len(j2) == 1
	e2 := jdw_entry(j2, 'a7', 2)
	assert e2.contains('prev-hash="${heads['a7']}"') || e2.contains(heads['a7']), e2
	assert jdw_entry(j2, 'a7', 1) == want['a7'], 'a7#1 beside an unsealed run'
	first, last := jrn_run_span(jdw_journal(j2).store_id, jdw_tenant, 'a7')
	assert first == 1 && last == 2, 'span over sealed + unsealed ${first}..${last}'
	jdw_seal(j2)
	assert jdw_dir_len(j2) == 0
	assert jdw_entry(j2, 'a7', 1) == want['a7']
	assert jdw_entry(j2, 'a7', 2) == e2
	jdw_close(j2)
	j3 := jdw_open(url)
	s3, _ := jdw_head(j3, 'a7')
	assert s3 == '2'
	assert jdw_entry(j3, 'a7', 2) == e2
	assert jdw_entry(j3, 'a7', 1) == want['a7']
	jdw_close(j3)
}

// ── (3) a seal's commit is the size of what it sealed ──────────────────────

const jdw_n3 = 20000

fn test_seal_commit_holds_only_the_new_streams_lists_151() {
	root := jdw_root('three')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jdw_open('file://${root}/s')
	for i in 0 .. jdw_n3 {
		jdw_append(j, 'b${i}', i)
	}
	jdw_seal(j)
	mut ms := jdw_ms(j)
	// the seal leaves its log due to rotate: rotated here, so no flush of the
	// appends below seals one of them before the seal this case reads
	store_lock_enter(mut ms)
	store_cxpack_seal_log(mut ms) or { panic('seal_log: ${err.msg()}') }
	store_lock_exit(mut ms)
	for i in 0 .. 10 {
		jdw_append(j, 'n${i}', i)
	}
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	before := jdw_lists(ms)
	log := os.join_path(root, 's', '.cxpack-active')
	lb := os.file_size(log)
	db := jdw_dir_bytes(os.join_path(root, 's'))
	jdw_seal(j)
	la := os.file_size(log)
	da := jdw_dir_bytes(os.join_path(root, 's'))
	after := jdw_lists(ms)
	mut moved := 0
	for nm, v in after {
		if (before[nm] or { '' }) != v {
			moved++
		}
	}
	// the run blobs of 10 one-frame runs ride the same commit: their bytes are
	// printed beside the bound, which takes the lists + heads (+ 10 run blobs)
	eprintln('journal_run_dir_window_151_test (3): the seal of 10 streams over ${jdw_n3} sealed: ${moved} lists moved, log +${la - lb} B, store files +${da - db} B')
	if _ := store_alias(ms, 'cx-journal/runs') {
		assert false, 'the store-wide catalog alias is written'
	}
	mut missing := []string{}
	for i in 0 .. 10 {
		nm := jrun_list_alias(jdw_tenant, 'n${i}')
		al := store_alias(ms, nm) or { '' }
		if (after[nm] or { '' }) == '' || al == '' {
			missing << '${nm} (listed ${nm in after}, alias "${al}", in dir ${jdw_dir_len(j)})'
		}
	}
	assert missing.len == 0, 'new streams with no list: ${missing}'
	// ADDENDUM 7 gate 3: the list + head bytes of the seal's commit (its run
	// blobs are the frames' own bytes, printed beside)
	mut lh := 0
	mut rb := 0
	for i in 0 .. 10 {
		lk := store_alias(ms, jrun_list_alias(jdw_tenant, 'n${i}')) or { '' }
		lb2 := store_get_blob_local(ms, lk) or { '' }
		lh += lb2.len
		hk := store_alias(ms, jrn_head_alias_s(jdw_tenant, 'n${i}')) or { '' }
		lh += (store_doc_text(ms, hk) or { '' }).len
		for c in jrun_list_rows(ms, lk) or { []JrunSealed{} } {
			rb += (store_get_blob_local(ms, c.key) or { '' }).len
		}
	}
	eprintln('journal_run_dir_window_151_test (3): list + head bytes ${lh} B (10 lists + 10 head documents), run blobs ${rb} B')
	assert lh <= 8 * 1024, 'the seal commit\'s list + head bytes ${lh} B > 8 KB'
	assert moved == 10, '${moved} list aliases moved (want 10)'
	assert la - lb <= 8 * 1024 + 10 * 512, 'the seal commit wrote ${la - lb} B to the log'
	for i in 0 .. 10 {
		assert jdw_entry(j, 'n${i}', 1) != ''
	}
	assert jdw_entry(j, 'b19999', 1) != ''
	jdw_close(j)
}

// jdw_all — every entry of `streams` as the lane answers it, from seq 1 to
// the stream's span end; and each entry's prev-hash is the one before's hash
fn jdw_all(j cx.Node, streams []string) map[string]string {
	jj := jdw_journal(j)
	mut out := map[string]string{}
	for s in streams {
		first, last := jrn_run_span(jj.store_id, jj.tenant, s)
		out['${s}#span'] = '${first}..${last}'
		mut prev := ''
		for seq in 1 .. last + 1 {
			e := jrn_run_entry_at(jj.store_id, jj.tenant, s, seq) or {
				out['${s}#${seq}'] = '<none>'
				continue
			}
			if seq > 1 {
				assert jrn_entry_attr(e.element(), 'prev-hash') == prev, '${s}#${seq}: the chain breaks'
			}
			prev = jrn_entry_attr(e.element(), 'hash')
			out['${s}#${seq}'] = jdw_entry(j, s, seq)
		}
	}
	return out
}

fn jdw_same(got map[string]string, want map[string]string, what string) {
	assert got.len == want.len, '${what}: ${got.len} answers, want ${want.len}'
	for k, v in want {
		g := got[k] or { '<absent>' }
		assert g == v, '${what}: ${k}\n  got  ${g}\n  want ${v}'
	}
}

// ── (4) a store in P5's form opens, reads, and converts at its next seal ───

fn test_p5_form_store_opens_and_converts_151() {
	root := jdw_root('four')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	mut streams := []string{}
	for i in 0 .. 40 {
		streams << 'c${i}'
	}
	j := jdw_open(url)
	for i in 0 .. 120 {
		jdw_append(j, streams[(i * 7) % 40], i)
	}
	jdw_seal(j)
	want := jdw_all(j, streams)
	// P5's form: the lists folded into one store-wide catalog (P5's seal wrote
	// the same run objects and heads; its catalog listed every sealed run)
	mut ms := jdw_ms(j)
	store_lock_enter(mut ms)
	mut rows := []JrunSealed{}
	mut names := store_alias_names(ms).filter(it.starts_with(jdw_list_pre))
	names.sort()
	for nm in names {
		key := store_alias(ms, nm) or { panic(nm) }
		rows << jrun_cat_decode(store_get_blob_local(ms, key) or { panic(err) }) or { panic(err) }
		store_alias_delete_local(mut ms, nm)
		store_delete_local(mut ms, key)
	}
	assert rows.len >= 40
	cat := store_put_blob_local(mut ms, jrun_cat_encode(rows)) or { panic(err) }
	store_alias_set_local(mut ms, jrun_catalog_alias, cat)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	jdw_close(j)
	j2 := jdw_open(url)
	ms2 := jdw_ms(j2)
	assert (store_alias(ms2, jrun_catalog_alias) or { '' }) == cat, 'not in P5 form'
	jdw_same(jdw_all(j2, streams), want, 'P5 form reopened')
	jdw_append(j2, 'c3', 500)
	jdw_seal(j2)
	if _ := store_alias(ms2, jrun_catalog_alias) {
		assert false, 'the catalog alias outlives the converting seal'
	}
	assert !store_root_is_blob(ms2, cat), 'the converted catalog is still a root'
	assert jdw_lists(ms2).len == 40, '${jdw_lists(ms2).len} lists after the conversion'
	assert jdw_dir_len(j2) == 0
	mut want2 := want.clone()
	want2['c3#span'] = '1..${want['c3#span'].all_after('..').int() + 1}'
	got2 := jdw_all(j2, streams)
	want2['c3#${want['c3#span'].all_after('..').int() + 1}'] = got2['c3#${want['c3#span'].all_after('..').int() + 1}']
	jdw_same(got2, want2, 'converted')
	jdw_close(j2)
	j3 := jdw_open(url)
	jdw_same(jdw_all(j3, streams), want2, 'converted, reopened')
	jdw_close(j3)
}

// ── (5) a crash between the seal's commit and runs_sealed, and at every byte
// of the seal's commit ─────────────────────────────────────────────────────

fn test_crash_at_every_byte_of_a_windowed_seal_151() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case's subject is
	// not the device, and its thousands of device flushes stalled the tests beside it
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	root := jdw_root('five')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	mut streams := []string{}
	for i in 0 .. 12 {
		streams << 'd${i}'
	}
	j := jdw_open(url)
	// a first seal: d0..d5 sealed; then more frames on d0..d2 (a sealed
	// stream back in the directory) and the first on d6..d11
	for i in 0 .. 18 {
		jdw_append(j, streams[i % 6], i)
	}
	jdw_seal(j)
	mut k := 0
	for i in 0 .. 21 {
		// every third on d0, d1, d2 in turn; the rest on d6..d11 in turn
		s := if i % 3 == 0 {
			streams[(i / 3) % 3]
		} else {
			k++
			streams[6 + (k - 1) % 6]
		}
		jdw_append(j, s, 100 + i)
	}
	mut ms := jdw_ms(j)
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	want := jdw_all(j, streams)
	log := os.join_path(root, 's', '.cxpack-active')
	before := os.file_size(log)
	// the seal's commit, its records not yet let go: a copy of the store as
	// the seal's commit is durable and runs_sealed has not run
	assert store_jrun_seal(mut ms) or { panic(err) }
	jdw_same(jdw_all(j, streams), want, 'sealed, before the crash')
	// the seal's commit is whole at a cut when the reopened store holds every
	// list alias the seal left, each naming the same list
	// (https://github.com/cx-home/cx-platform-store/issues/193: a background seal begun by an
	// earlier flush can list all 12 streams before this seal, so 12 lists alone do not say it)
	sealed_lists := jdw_lists(ms)
	assert sealed_lists.len == 12
	jdw_close(j)
	snap := os.join_path(root, 'snap')
	os.cp_all(os.join_path(root, 's'), snap, true) or { panic(err) }
	full := os.read_bytes(log) or { panic(err) }
	assert full.len > before
	mut whole := 0
	for cut in int(before) .. full.len + 1 {
		os.rmdir_all(os.join_path(root, 's')) or {}
		os.cp_all(snap, os.join_path(root, 's'), true) or { panic(err) }
		os.write_file_array(log, full[..cut]) or { panic(err) }
		jc := jdw_open(url)
		jdw_same(jdw_all(jc, streams), want, 'cut at ${cut} of ${before}..${full.len}')
		if jdw_lists(jdw_ms(jc)) == sealed_lists {
			whole++
			// the seal's commit is whole: every stream's runs are sealed
			assert jdw_dir_len(jc) == 0, 'cut ${cut}: a sealed stream in the directory'
		} else {
			// the seal torn: a stream stays in the directory only for a run of the log
			assert jdw_dir_sealed(jc).len == 0, 'cut ${cut}: a sealed stream in the directory ${jdw_dir_sealed(jc)}'
		}
		if cut == int(before) || cut == full.len || cut % 61 == 0 {
			// the chain goes on after the reopen
			r := jdw_append(jc, 'd1', 900)
			_, last := jrn_run_span(jdw_journal(jc).store_id, jdw_tenant, 'd1')
			assert jrn_entry_attr(r.element(), 'seq') == '${last}', 'cut ${cut}: the re-append'
			_ = jdw_all(jc, ['d1'])
		}
		jdw_close(jc)
	}
	assert whole >= 1, 'no cut kept the seal whole'
}

// ── (5b) https://github.com/cx-home/cx-platform-store/issues/193: test (5) read red once under
// 4 jobs (cut 1540: 9 streams in the directory). A background seal begun by a flush before
// the explicit seal had listed all 12 streams, and every one of the 9 appended streams had
// frames after it, so at the first cut (the explicit seal's commit cut away) the store held
// 12 lists and 9 streams with unsealed runs — rightly in the directory. A flush whose log is
// due begins a background seal and a later flush adopts it, so the state test (5) reaches
// at its first cut depends on the worker's pace (6, 8 or 12 lists there). Held here: that
// seal is begun and joined by hand, then one more frame on each of the 9 streams with any
// later background seal held at its start (g_jrun_bg_hold) until the explicit seal.

fn test_a_background_seal_listing_every_stream_before_the_windowed_seal_193() {
	root := jdw_root('fiveb')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_bg_hold = 0
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	mut streams := []string{}
	for i in 0 .. 12 {
		streams << 'd${i}'
	}
	j := jdw_open(url)
	for i in 0 .. 18 {
		jdw_append(j, streams[i % 6], i)
	}
	jdw_seal(j)
	mut k := 0
	for i in 0 .. 21 {
		s := if i % 3 == 0 {
			streams[(i / 3) % 3]
		} else {
			k++
			streams[6 + (k - 1) % 6]
		}
		jdw_append(j, s, 100 + i)
	}
	mut ms := jdw_ms(j)
	// the background seal of the log's records so far, adopted: every stream listed (a
	// background seal the appends' flushes began is adopted first)
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	jrun_seal_bg_join(mut ms) or { panic(err) }
	if store_jrun_holding(ms) {
		assert jrun_seal_bg_begin(mut ms), 'no background seal began'
		jrun_seal_bg_join(mut ms) or { panic(err) }
	}
	store_lock_exit(mut ms)
	assert jdw_lists(ms).len == 12, '${jdw_lists(ms).len} lists after the background seal'
	assert jdw_dir_len(j) == 0, 'dir ${jdw_dir_keys(j)}'
	// then a frame more on each of the 9 streams: their runs past their lists (a background
	// seal their flushes begin is held at its start, so none is adopted before the cut)
	g_jrun_bg_hold = 1
	appended := ['d0', 'd1', 'd2', 'd6', 'd7', 'd8', 'd9', 'd10', 'd11']
	for i, s in appended {
		jdw_append(j, s, 200 + i)
	}
	store_lock_enter(mut ms)
	store_cxpack_flush_at(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	assert jdw_dir_len(j) == 9, 'dir ${jdw_dir_keys(j)}'
	want := jdw_all(j, streams)
	log := os.join_path(root, 's', '.cxpack-active')
	before := os.file_size(log)
	g_jrun_bg_hold = 0
	store_lock_enter(mut ms)
	assert store_jrun_seal(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	sealed_lists := jdw_lists(ms)
	assert sealed_lists.len == 12
	assert jdw_dir_len(j) == 0
	jdw_close(j)
	snap := os.join_path(root, 'snap')
	os.cp_all(os.join_path(root, 's'), snap, true) or { panic(err) }
	full := os.read_bytes(log) or { panic(err) }
	assert full.len > before
	mut whole := 0
	// test (5) reads every byte; here the first cuts, every 61st and the last ones
	mut cuts := []int{}
	for cut in int(before) .. full.len + 1 {
		if cut < int(before) + 3 || cut > full.len - 3 || cut % 61 == 0 {
			cuts << cut
		}
	}
	for cut in cuts {
		os.rmdir_all(os.join_path(root, 's')) or {}
		os.cp_all(snap, os.join_path(root, 's'), true) or { panic(err) }
		os.write_file_array(log, full[..cut]) or { panic(err) }
		jc := jdw_open(url)
		jdw_same(jdw_all(jc, streams), want, 'cut at ${cut} of ${before}..${full.len}')
		lists := jdw_lists(jdw_ms(jc))
		if cut == int(before) {
			// test (5)'s red: 12 lists, the explicit seal's commit cut away, 9 streams
			// with runs no list holds
			assert lists.len == 12, 'cut ${cut}: ${lists.len} lists'
			assert lists != sealed_lists, 'cut ${cut}: the seal whole before its commit'
			assert jdw_dir_len(jc) == 9, 'cut ${cut}: dir ${jdw_dir_keys(jc)}'
		}
		if lists == sealed_lists {
			whole++
			assert jdw_dir_len(jc) == 0, 'cut ${cut}: a sealed stream in the directory'
		} else {
			assert jdw_dir_sealed(jc).len == 0, 'cut ${cut}: a sealed stream in the directory ${jdw_dir_sealed(jc)}'
		}
		jdw_close(jc)
	}
	assert whole >= 1, 'no cut kept the seal whole'
}

// ── (6) gate 6's retention: what the seal evicts and a closed store's
// directory leave nothing reachable (https://github.com/cx-home/cx-platform-store/issues/151
// P6 gate 6 (b)). V's map delete zeroes a key but leaves its value in the
// map's value array, and the collector scans that array whole: the words are
// read from it here (this V pin's map: its DenseArray at 16, cap at 24, the
// value array at 56; value_bytes at 20 guards the read).

fn jdw_map_values(m voidptr) []u64 {
	vb := unsafe { *(&int(usize(m) + 20)) }
	assert vb == 8, 'map layout: value_bytes ${vb} (this test reads the V pin map layout)'
	cap := unsafe { *(&int(usize(m) + 24)) }
	vals := unsafe { *(&voidptr(usize(m) + 56)) }
	mut out := []u64{cap: cap}
	if vals == unsafe { nil } {
		return out
	}
	for i in 0 .. cap {
		out << unsafe { (&u64(vals))[i] }
	}
	return out
}

fn test_seal_and_close_leave_nothing_reachable_151() {
	root := jdw_root('reach')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jdw_open('file://${root}/s')
	for i in 0 .. 50 {
		jdw_append(j, 'r${i}', i)
	}
	sid := jdw_journal(j).store_id
	mut dir := jrn_run_dir(sid, true)
	mut held := map[u64]bool{}
	dir.mu.rlock()
	for _, st in dir.streams {
		held[u64(voidptr(st))] = true
	}
	dir.mu.runlock()
	assert held.len == 50
	jdw_seal(j)
	assert jdw_dir_len(j) == 0
	dir.mu.rlock()
	words := jdw_map_values(unsafe { voidptr(&dir.streams) })
	dir.mu.runlock()
	stale := words.filter(it in held).len
	assert stale == 0, 'the directory map still names ${stale} of the 50 streams the seal evicted'
	jdw_close(j)
	// another store's first directory: the closed store's leaves the registry
	j2 := jdw_open('file://${root}/t')
	jdw_append(j2, 'other', 1)
	mut reg := jrn_run_reg_get()
	reg.mu.lock()
	still := sid in reg.dirs
	rwords := jdw_map_values(unsafe { voidptr(&reg.dirs) })
	reg.mu.unlock()
	assert !still, 'the closed store ${sid} keeps its run directory in the registry'
	assert u64(voidptr(dir)) !in rwords, 'the registry map still names the closed store\'s directory'
	jdw_close(j2)
}
