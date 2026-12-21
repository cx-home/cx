module store

// cx-platform-store#151 (design-store151a change 3, piece P5): the run lane's
// SEAL — the active log's run records become run objects (one stream, at most
// jrun_max_frames frames, a zlib block) named by the store's run catalog.
//   (1) a seal: past the bound the log's runs are run objects in the catalog,
//       every entry reads back as appended, the log holds the runs after them;
//   (2) reopen after a seal: the directory (catalog + log) answers every entry
//       and the head as before the close, and the chain goes on;
//   (3) a crash at EVERY byte of the seal's commit: the store reopens with every
//       entry as appended (from the log's records, or from the run objects), and
//       a re-append lands;
//   (4) a crash inside the rotation the seal starts (the sealing log on disk,
//       its segment not adopted): the open finishes it, every entry as appended;
//   (5) the disk census: 12,000 records sealed, file bytes a record by file class
//       (<= 110 B a record of run objects; the whole store's bytes printed);
//   (6) a store compaction over runs: the log's unsealed run records and the
//       sealed run objects both survive the pack fold and the log's reset, a
//       reopen answers identically, and the chain seals and goes on after it;
//   (7) a crash between the compacted pack's install and the log's reset (the
//       old log beside the new pack): the reopen answers identically;
//   (8) the capability across the lane's switch: a store whose log holds run
//       records (no seal yet) or whose runs are sealed, reopened with the lane
//       OFF, keeps its runs on — the log on disk stays CXPKLOG6 (main's reader
//       refuses it by its magic), its run records seal and the log rotates,
//       and every entry answers as appended;
//   (9) the seal moves each stream's head: laned appends that write no head
//       document (g_jrn_run_exp 1, the form P3c makes the product's: design
//       NOTE 10:13), then a seal — each stream's head alias names a
//       [journal-head seq hash] of its last sealed frame, in the seal's one
//       commit; a classic head past the sealed frames is not moved back;
//  (10) the disk census over ALL store files, 12,000 single appends in that
//       form, sealed and rotated: <= 110 B a record (design NOTE 10:13);
//  (11) an older binary refuses a store with runs: a sealed, rotated store's
//       log on disk is CXPKLOG6; the cx binary CX_P5_OLD_CX names (one built
//       without runs, e.g. on store main) opening it answers an error naming
//       the log, never the journal's head or an entry.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

const jrs_tenant = 'tenant-1'

fn jrs_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_seal_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jrs_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jrs_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jrs_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

// a #75-shaped record: a sync delta of one record
fn jrs_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
}

fn jrs_stream(i int) string {
	return if i % 4 == 3 { 'sync/x' } else { '' }
}

fn jrs_append(j cx.Node, i int) {
	mut kv := [cx.mk_entry('actor', cx.mk_string('service:sync${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	s := jrs_stream(i)
	if s != '' {
		kv << cx.mk_entry('stream', cx.mk_string(s))
	}
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T13:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000:03}Z')),
	])
	r := journal_stdlib_builtin('journal-append', [j, jrs_event(i), cx.mk_map(kv), opts]) or {
		panic('append ${i}')
	}
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jrs_journal(j cx.Node) &Journal {
	jj, _, _ := jrn_get_open(j)
	return jj
}

fn jrs_ms(j cx.Node) &MemStore {
	return store_lookup(jrs_journal(j).store_id) or { panic('store') }
}

// jrs_entries — every entry of both streams as the directory answers it
fn jrs_entries(j cx.Node) map[string]string {
	jj := jrs_journal(j)
	mut out := map[string]string{}
	for s in ['', 'sync/x'] {
		first, last := jrn_run_span(jj.store_id, jj.tenant, s)
		out['${s}#span'] = '${first}..${last}'
		if last == 0 {
			continue
		}
		for seq in first .. last + 1 {
			e := jrn_run_entry_at(jj.store_id, jj.tenant, s, seq) or {
				out['${s}#${seq}'] = '<none>'
				continue
			}
			p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, s, seq) or { '<none>', '' }
			out['${s}#${seq}'] = render_canonical(e) + '|' + p
		}
	}
	return out
}

fn jrs_same(got map[string]string, want map[string]string, what string) {
	assert got.len == want.len, '${what}: ${got.len} answers, want ${want.len} (span ${got['#span']} / ${got['sync/x#span']} vs ${want['#span']} / ${want['sync/x#span']})'
	for k, v in want {
		g := got[k] or { '<absent>' }
		assert g == v, '${what}: ${k}\n  got  ${g}\n  want ${v}'
	}
}

fn jrs_catalog(j cx.Node) []JrunSealed {
	mut ms := jrs_ms(j)
	return jrun_catalog(mut ms) or { panic(err) }
}

// jrs_want — the entries a journal of n appends answers (each seq its stream's)
fn jrs_count(n int) (int, int) {
	mut d := 0
	mut x := 0
	for i in 1 .. n + 1 {
		if jrs_stream(i) == '' {
			d++
		} else {
			x++
		}
	}
	return d, x
}

// ── (1) the seal ────────────────────────────────────────────────────────────

fn test_seal_turns_the_logs_runs_into_run_objects_151() {
	root := jrs_root('one')
	g_jrun_seal_bytes = 6 * 1024
	// P5's seal, on the flush (P12 seals in the background by default:
	// journal_run_seal_bg_151_test.v)
	g_jrun_seal_sync = 1
	defer {
		g_jrun_seal_sync = -1
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jrs_open('file://${root}/s')
	mut live := map[string]string{}
	mut first_cat := ''
	g_jrun_seals = 0
	for i in 1 .. 201 {
		jrs_append(j, i)
		if first_cat == '' {
			// (P6: a stream's run list a seal supersedes, as P5's catalog was)
			first_cat = store_alias(jrs_ms(j), jrun_list_alias(jrs_tenant, '')) or { '' }
		}
		if i == 12 {
			// before any seal: the frames are the log's
			assert jrs_catalog(j).len == 0, 'a seal before the bound'
			live = jrs_entries(j)
		}
	}
	cat := jrs_catalog(j)
	assert cat.len > 0, 'no run object after 200 appends past a 6 KiB bound'
	ms := jrs_ms(j)
	// one catalog: each seal retracts the one it supersedes
	assert g_jrun_seals >= 2, '${g_jrun_seals} seals'
	assert first_cat != '' && first_cat != (store_alias(ms, jrun_list_alias(jrs_tenant, '')) or { '' })
	assert !store_root_is_blob(ms, first_cat), 'a superseded list is still a root'
	if _ := store_alias(ms, jrun_catalog_alias) {
		assert false, 'P6 writes no store-wide catalog'
	}
	assert ms.obj_pack.run_log_bytes() < 6 * 1024 + 2048, 'the log keeps ${ms.obj_pack.run_log_bytes()} B of runs past the bound'
	// the catalog: each stream's runs contiguous from 1, at most 4,096 frames,
	// chained run to run
	for s in ['', 'sync/x'] {
		mut next := 1
		for c in cat {
			if c.stream != s {
				continue
			}
			assert c.tenant == jrs_tenant
			assert c.first_seq == next, '${s}: a run from ${c.first_seq}, want ${next}'
			assert c.count > 0 && c.count <= jrun_max_frames
			run := jrun_sealed_read(ms, c.key) or { panic(err) }
			assert run.frames.len == c.count
			assert run.head_hash() == c.head
			next += c.count
		}
		assert next > 1, '${s}: no sealed run'
	}
	// every entry as it was before the seal, and all 200 after it
	got := jrs_entries(j)
	for k, v in live {
		if k.ends_with('#span') {
			continue
		}
		assert got[k] == v, 'after the seal ${k}'
	}
	nd, nx := jrs_count(200)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}', 'spans ${got['#span']} ${got['sync/x#span']}'
	assert ms.obj_pack.log_magic() == 'CXPKLOG6'
	jrs_close(j)
}

// ── (2) reopen after a seal ─────────────────────────────────────────────────

fn test_reopen_after_a_seal_answers_identically_151() {
	root := jrs_root('reopen')
	g_jrun_seal_bytes = 6 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 181 {
		jrs_append(j, i)
	}
	assert jrs_catalog(j).len > 0
	want := jrs_entries(j)
	jj := jrs_journal(j)
	hs, hh := jj.head_seq, jj.head_hash
	jrs_close(j)
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'reopened')
	jj2 := jrs_journal(j2)
	assert jj2.head_seq == hs && jj2.head_hash == hh, 'the head after the reopen: ${jj2.head_seq} ${jj2.head_hash} want ${hs} ${hh}'
	// the chain goes on, and seals again
	for i in 181 .. 301 {
		jrs_append(j2, i)
	}
	got := jrs_entries(j2)
	for k, v in want {
		if !k.ends_with('#span') {
			assert got[k] == v, 'after more appends ${k}'
		}
	}
	nd, nx := jrs_count(300)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}'
	// each frame chains on the one before, across every run boundary
	jj3 := jrs_journal(j2)
	for s in ['', 'sync/x'] {
		_, last := jrn_run_span(jj3.store_id, jj3.tenant, s)
		mut prev := jrn_genesis_prev
		for seq in 1 .. last + 1 {
			run, i := jrn_run_find(jj3.store_id, jj3.tenant, s, seq) or { panic('seq ${seq}') }
			assert run.prev_at(i) == prev, '${s} seq ${seq}: the chain breaks'
			prev = run.frames[i].hash
		}
	}
	want2 := jrs_entries(j2)
	jrs_close(j2)
	j3 := jrs_open(url)
	jrs_same(jrs_entries(j3), want2, 'reopened twice')
	jrs_close(j3)
}

// ── (3) a crash at every byte of the seal's commit ──────────────────────────

fn jrs_log(root string) string {
	return os.join_path(root, 's', '.cxpack-active')
}

fn test_crash_at_every_byte_of_a_seal_151() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case's subject is
	// not the device, and its thousands of device flushes stalled the tests beside it
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	root := jrs_root('crash')
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case makes
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 25 {
		jrs_append(j, i)
	}
	want := jrs_entries(j)
	mut ms := jrs_ms(j)
	log := jrs_log(root)
	assert os.exists(log), 'no active log at ${log}'
	before := os.file_size(log)
	// the seal alone (its rotation is case (4)'s)
	assert store_jrun_seal(mut ms) or { panic(err) }, 'the seal did not run'
	after := os.file_size(log)
	assert after > before
	assert jrs_catalog(j).len > 0
	jrs_same(jrs_entries(j), want, 'sealed, before the crash')
	jrs_close(j)
	snap := os.join_path(root, 'snap')
	os.cp_all(os.join_path(root, 's'), snap, true) or { panic(err) }
	full := os.read_bytes(log) or { panic(err) }
	mut sealed_seen := 0
	for cut in int(before) .. full.len + 1 {
		os.rmdir_all(os.join_path(root, 's')) or {}
		os.cp_all(snap, os.join_path(root, 's'), true) or { panic(err) }
		os.write_file_array(log, full[..cut]) or { panic(err) }
		jc := jrs_open(url)
		jrs_same(jrs_entries(jc), want, 'cut at ${cut} of ${before}..${full.len}')
		if jrs_catalog(jc).len > 0 {
			sealed_seen++
		}
		if cut == int(before) || cut == full.len || cut % 97 == 0 {
			// a re-append lands on the reopened chain
			jrs_append(jc, 25)
			got := jrs_entries(jc)
			nd, nx := jrs_count(25)
			assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}', 'cut ${cut}: the re-append'
		}
		jrs_close(jc)
	}
	assert sealed_seen >= 1, 'no cut kept the seal whole'
}

// ── (4) a crash inside the rotation the seal starts ─────────────────────────

fn test_crash_inside_the_rotation_after_a_seal_151() {
	root := jrs_root('rot')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 41 {
		jrs_append(j, i)
	}
	want := jrs_entries(j)
	mut ms := jrs_ms(j)
	// a rotation of a log holding unsealed run records is refused (it would
	// take them into a sealing log, whose run records are not read)
	if _ := ms.obj_pack.seal_rotate() {
		assert false, 'a log with unsealed runs rotated'
	}
	assert store_jrun_seal(mut ms) or { panic(err) }
	// the rotation with no worker: the sealing log stays on disk, as a kill
	// before the adoption leaves it
	spec := ms.obj_pack.seal_rotate() or { panic(err) }
	sealing := os.join_path(root, 's', '.cxpack-sealing')
	assert os.exists(sealing)
	m := os.read_bytes(sealing) or { panic(err) }
	assert m[..8].bytestr() == 'CXPKLOG6', 'the sealing log is ${m[..8].bytestr()}'
	_ = spec
	snap := os.join_path(root, 'snap')
	os.cp_all(os.join_path(root, 's'), snap, true) or { panic(err) }
	jrs_close(j)
	os.rmdir_all(os.join_path(root, 's')) or {}
	os.cp_all(snap, os.join_path(root, 's'), true) or { panic(err) }
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'reopened over a sealing log')
	jrs_append(j2, 41)
	jrs_close(j2)
	j3 := jrs_open(url)
	got := jrs_entries(j3)
	nd, nx := jrs_count(41)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}'
	jrs_close(j3)
}

// ── (5) the disk census ─────────────────────────────────────────────────────

fn jrs_files(dir string, mut out []string) {
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		if os.is_dir(p) {
			jrs_files(p, mut out)
		} else {
			out << p
		}
	}
}

fn jrs_census(dir string) (map[string]i64, i64) {
	mut by := map[string]i64{}
	mut total := i64(0)
	mut files := []string{}
	jrs_files(dir, mut files)
	for f in files {
		if os.is_dir(f) {
			continue
		}
		n := i64(os.file_size(f))
		name := os.file_name(f)
		class := if name.starts_with('.cxpack-active') || name.starts_with('.cxpack-sealing')
			|| name.starts_with('.cxpack-spare') {
			'log'
		} else if name.ends_with('.cxpack') || name.contains('seg') {
			'packs'
		} else if name.contains('manifest') {
			'manifest'
		} else if name.contains('refs') {
			'refs'
		} else if name.contains('lineage') {
			'lineage'
		} else {
			'other:' + name
		}
		by[class] += n
		total += n
	}
	return by, total
}

fn test_disk_census_of_sealed_runs_151() {
	root := jrs_root('census')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	n := 12000
	for i in 1 .. n + 1 {
		jrs_append(j, i)
	}
	mut ms := jrs_ms(j)
	// the rest of the log's runs sealed and the log rotated (as the next seal
	// would): every record is in a run object
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	cat := jrs_catalog(j)
	mut sealed := 0
	mut run_bytes := i64(0)
	for c in cat {
		sealed += c.count
		raw := store_get_blob_local(ms, c.key) or { panic(err) }
		run_bytes += raw.len
	}
	assert sealed == n, '${sealed} of ${n} records sealed'
	jrs_close(j)
	by, total := jrs_census(os.join_path(root, 's'))
	per := f64(run_bytes) / f64(n)
	seal_ms := f64(g_jrun_seal_ns) / 1e6
	eprintln('seal 151 P5: ${g_jrun_seals} seals, ${seal_ms:.1f} ms under the op-lock in all (debug build)')
	eprintln('census 151 P5: ${n} records, run objects ${run_bytes} B (${per:.1f} B a record), files ${total} B (${f64(total) / f64(n):.1f} B a record) ${by}')
	assert per <= 110.0, 'run objects ${per:.1f} B a record (budget 110)'
	// the row's whole-store budget (<= 1.3 MB) is read on the row's shape (one
	// append-all a page, P2; one head move a page): with one append a commit,
	// as here, each append still moves the head (a head document a record,
	// P3's lane), which this census prints but does not judge
	_ = total
	// and it reopens to the same entries
	j2 := jrs_open(url)
	nd, nx := jrs_count(n)
	got := jrs_entries(j2)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}'
	// the steady state: a store compaction reclaims what the appends
	// superseded (each append's head document, P3's lane); printed, not judged
	mut ms2 := jrs_ms(j2)
	store_cxpack_compact(mut ms2) or { panic('compact: ${err.msg()}') }
	jrs_close(j2)
	cby, ctotal := jrs_census(os.join_path(root, 's'))
	eprintln('census 151 P5 compacted: files ${ctotal} B (${f64(ctotal) / f64(n):.1f} B a record) ${cby}')
	j3 := jrs_open(url)
	got3 := jrs_entries(j3)
	assert got3['#span'] == '1..${nd}' && got3['sync/x#span'] == '1..${nx}'
	jrs_close(j3)
}

// ── (6) a store compaction over runs ────────────────────────────────────────

fn test_store_compaction_keeps_sealed_and_unsealed_runs_151() {
	root := jrs_root('compact')
	g_jrun_seal_bytes = 1 << 30 // seals only where this case makes them
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 31 {
		jrs_append(j, i)
	}
	mut ms := jrs_ms(j)
	// (a) the log's run records alone: the fold resets the log
	assert jrs_catalog(j).len == 0
	assert ms.obj_pack.run_count() > 0
	want1 := jrs_entries(j)
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	assert ms.obj_pack.run_count() > 0, 'the compaction dropped the log\'s run records'
	jrs_same(jrs_entries(j), want1, 'compacted, unsealed runs')
	// (b) sealed runs + more unsealed records after them, compacted again
	assert store_jrun_seal(mut ms) or { panic(err) }
	for i in 31 .. 61 {
		jrs_append(j, i)
	}
	cat := jrs_catalog(j)
	assert cat.len > 0 && ms.obj_pack.run_count() > 0
	want2 := jrs_entries(j)
	store_cxpack_compact(mut ms) or { panic('compact 2: ${err.msg()}') }
	jrs_same(jrs_entries(j), want2, 'compacted, sealed + unsealed runs')
	for c in jrs_catalog(j) {
		run := jrun_sealed_read(ms, c.key) or { panic('a run object the compaction lost: ${err.msg()}') }
		assert run.frames.len == c.count
	}
	jrs_close(j)
	// the reopen: the catalog and the log as compacted
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want2, 'reopened after the compaction')
	// the chain goes on, seals, and compacts once more
	for i in 61 .. 91 {
		jrs_append(j2, i)
	}
	mut ms2 := jrs_ms(j2)
	assert store_jrun_seal(mut ms2) or { panic(err) }
	store_cxpack_compact(mut ms2) or { panic('compact 3: ${err.msg()}') }
	want3 := jrs_entries(j2)
	nd, nx := jrs_count(90)
	assert want3['#span'] == '1..${nd}' && want3['sync/x#span'] == '1..${nx}', 'spans ${want3['#span']} ${want3['sync/x#span']}'
	for k, v in want2 {
		if !k.ends_with('#span') {
			assert want3[k] == v, 'after the third compaction ${k}'
		}
	}
	jrs_close(j2)
	j3 := jrs_open(url)
	jrs_same(jrs_entries(j3), want3, 'reopened after the third compaction')
	jrs_close(j3)
}

// ── (7) a crash between the compacted pack and the log's reset ──────────────

fn test_crash_between_the_compacted_pack_and_the_log_reset_151() {
	root := jrs_root('compactcut')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 21 {
		jrs_append(j, i)
	}
	mut ms := jrs_ms(j)
	assert store_jrun_seal(mut ms) or { panic(err) }
	for i in 21 .. 41 {
		jrs_append(j, i)
	}
	want := jrs_entries(j)
	log := jrs_log(root)
	old_log := os.read_bytes(log) or { panic(err) }
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	jrs_close(j)
	// the kill: the compacted pack is installed (and the segments it folded are
	// gone), the log is still the one before the reset
	os.write_file_array(log, old_log) or { panic(err) }
	os.rm(log + '.tmp') or {}
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'reopened over the log before the reset')
	jrs_append(j2, 41)
	jrs_close(j2)
	j3 := jrs_open(url)
	got := jrs_entries(j3)
	nd, nx := jrs_count(41)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}'
	for k, v in want {
		if !k.ends_with('#span') {
			assert got[k] == v, 'after the re-append ${k}'
		}
	}
	jrs_close(j3)
}

// ── (8) the capability across the lane's switch ─────────────────────────────

fn jrs_disk_magic(root string) string {
	m := os.read_bytes(jrs_log(root)) or { return '<none>' }
	return if m.len >= 8 { m[..8].bytestr() } else { '<short>' }
}

fn test_a_store_with_runs_keeps_them_on_with_the_lane_off_151() {
	root := jrs_root('laneoff')
	g_jrun_seal_bytes = 1 << 30
	// cx-platform-store#197 P5 begins a background job at an open whose log holds runs; this
	// case reads the seal this thread makes after the reopen, so P5 is off here
	g_jrun_197_p5 = 0
	defer {
		g_jrun_197_p5 = -1
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 21 {
		jrs_append(j, i)
	}
	assert jrs_catalog(j).len == 0
	want := jrs_entries(j)
	jrs_close(j)
	assert jrs_disk_magic(root) == 'CXPKLOG6'
	// (a) reopened with the lane off: the log's run records are unsealed and
	// no catalog names a run yet
	g_jrn_run_lane = false
	caps_set_all()
	j3 := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jrs_tenant)]) or {
		panic('open')
	}
	assert !is_err_value(j3)
	mut ms := jrs_ms(j3)
	assert ms.obj_pack.runs_ok(), 'a store whose log holds run records opened with its runs off'
	jrs_same(jrs_entries(j3), want, 'reopened with the lane off')
	// the records seal, and the log rotates after them
	assert store_jrun_seal(mut ms) or { panic(err) }, 'the seal did not run with the lane off'
	assert jrs_catalog(j3).len > 0
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	assert ms.obj_pack.run_count() == 0
	jrs_same(jrs_entries(j3), want, 'sealed and rotated with the lane off')
	jrs_close(j3)
	assert jrs_disk_magic(root) == 'CXPKLOG6', 'the rotated log is ${jrs_disk_magic(root)}'
	// (b) once more with the lane off: the catalog keeps the runs on, the log
	// stays v6 through a compaction
	j4 := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jrs_tenant)]) or {
		panic('open')
	}
	mut ms4 := jrs_ms(j4)
	assert ms4.obj_pack.runs_ok()
	store_cxpack_compact(mut ms4) or { panic('compact: ${err.msg()}') }
	jrs_same(jrs_entries(j4), want, 'compacted with the lane off')
	jrs_close(j4)
	assert jrs_disk_magic(root) == 'CXPKLOG6', 'the compacted store\'s log is ${jrs_disk_magic(root)}'
}

// ── (9) the seal moves each stream's head ───────────────────────────────────

fn jrs_head_at(j cx.Node, stream string) (int, string) {
	jj := jrs_journal(j)
	ms := jrs_ms(j)
	key := store_alias(ms, jrn_head_alias_s(jj.tenant, stream)) or { return 0, '' }
	text := store_doc_text(ms, key) or { return -1, err.msg() }
	e := jrn_parse_entry(text) or { return -1, text }
	return jrn_entry_attr(e, 'seq').int(), jrn_entry_attr(e, 'hash')
}

fn test_the_seal_moves_each_streams_head_151() {
	root := jrs_root('head')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_jrn_run_exp = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	g_jrn_run_exp = 1 // laned appends write no head document
	for i in 1 .. 41 {
		jrs_append(j, i)
	}
	nd, nx := jrs_count(40)
	hs0, _ := jrs_head_at(j, '')
	assert hs0 < nd, 'the head alias moved without the seal (${hs0})'
	mut ms := jrs_ms(j)
	assert store_jrun_seal(mut ms) or { panic(err) }
	jj := jrs_journal(j)
	for s in ['', 'sync/x'] {
		want_seq := if s == '' { nd } else { nx }
		run, i := jrn_run_find(jj.store_id, jj.tenant, s, want_seq) or { panic('${s} ${want_seq}') }
		hs, hh := jrs_head_at(j, s)
		assert hs == want_seq, '${s}: the sealed head is seq ${hs}, want ${want_seq}'
		assert hh == run.frames[i].hash, '${s}: the sealed head hash'
	}
	// a classic head past the sealed frames is not moved back by the next seal
	g_jrn_run_exp = 0
	for i in 41 .. 49 {
		jrs_append(j, i)
	}
	nd2, nx2 := jrs_count(48)
	assert store_jrun_seal(mut ms) or { panic(err) }
	hs2, _ := jrs_head_at(j, '')
	hx2, _ := jrs_head_at(j, 'sync/x')
	assert hs2 == nd2 && hx2 == nx2, 'heads ${hs2} ${hx2} want ${nd2} ${nx2}'
	want := jrs_entries(j)
	jrs_close(j)
	j2 := jrs_open(url)
	jj2 := jrs_journal(j2)
	assert jj2.head_seq == nd2, 'the reopened head ${jj2.head_seq} want ${nd2}'
	jrs_same(jrs_entries(j2), want, 'reopened after the head moves')
	jrs_close(j2)
}

// ── (10) the disk census over every store file ──────────────────────────────

fn test_disk_census_over_all_files_151() {
	root := jrs_root('census_all')
	defer {
		g_jrn_run_lane = false
		g_jrn_run_exp = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	g_jrn_run_exp = 1
	n := 12000
	for i in 1 .. n + 1 {
		jrs_append(j, i)
	}
	mut ms := jrs_ms(j)
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	mut sealed := 0
	for c in jrs_catalog(j) {
		sealed += c.count
	}
	assert sealed == n, '${sealed} of ${n} records sealed'
	jrs_close(j)
	by, total := jrs_census(os.join_path(root, 's'))
	per := f64(total) / f64(n)
	eprintln('census-all 151 P5: ${n} single appends, no head doc an append: files ${total} B (${per:.1f} B a record) ${by}')
	assert per <= 110.0, 'all store files ${per:.1f} B a record (budget 110): ${by}'
	j2 := jrs_open(url)
	nd, nx := jrs_count(n)
	got := jrs_entries(j2)
	assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}'
	jrs_close(j2)
}

// ── (11) an older binary refuses a store with runs ──────────────────────────

fn test_an_older_binary_refuses_a_store_with_runs_151() {
	root := jrs_root('oldbin')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	for i in 1 .. 31 {
		jrs_append(j, i)
	}
	mut ms := jrs_ms(j)
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	assert jrs_catalog(j).len > 0
	jrs_close(j)
	assert jrs_disk_magic(root) == 'CXPKLOG6', 'the sealed store\'s log is ${jrs_disk_magic(root)}'
	old := os.getenv('CX_P5_OLD_CX')
	if old == '' {
		eprintln('oldbin 151 P5: CX_P5_OLD_CX unset — the older binary half did not run (the log magic half did)')
		return
	}
	script := os.join_path(root, 'p.cx')
	os.write_file(script, "[?lib 'cx-platform/journal']\n[?let [= \$j [\$journal:open \"${url}\" \"${jrs_tenant}\"]]\n  [\$concat \"HEAD \" [\$string [\$journal:head \$j]] \" SYNCX \" [\$string [\$journal:head \$j \"sync/x\"]]]]\n") or {
		panic(err)
	}
	r := os.execute('${old} --allow-read --allow-write --allow-clock ${script} 2>&1')
	eprintln('oldbin 151 P5: ${old} rc=${r.exit_code}: ${r.output.trim_space()}')
	assert !r.output.contains('HEAD '), 'the older binary read the store: ${r.output}'
	assert r.output.contains('CXPKLOG') || r.output.contains('not a log'), 'the older binary did not name the log: ${r.output}'
}

// ── (12) a rotation over sealed and unsealed runs ───────────────────────────
// (design row P5: retain / compact / rotate over runs) a laned file:// journal
// holding run objects AND run records in its log rotates (copy forward to a
// new hot store: snapshot -> retain -> compact) exactly as its classic twin
// does: every seq reads the same on the new hot journal and on the source, and
// every chain verifies.

const jrs_seed = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'

fn jrs_rotate(j cx.Node, keep_n int, target string) cx.Node {
	r := journal_stdlib_builtin('journal-rotate', [j, cx.mk_map([
		cx.mk_entry('keep-n', cx.mk_int(keep_n)),
		cx.mk_entry('target', cx.mk_string(target)),
		cx.mk_entry('signing-key', cx.mk_string(jrs_seed)),
	])]) or { panic('rotate: ${err.msg()}') }
	assert !is_err_value(r), 'rotate ${target}: ${render_canonical(r)}'
	for it in r.element().items {
		if it.is_element() && it.element().name == 'journal' {
			return it
		}
	}
	panic('rotate returned no journal: ${render_canonical(r)}')
}

fn jrs_read(j cx.Node, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq)]) or { return 'none' }
	return render_canonical(r)
}

fn jrs_verify(j cx.Node, what string) {
	v := journal_stdlib_builtin('journal-verify', [j]) or { panic('verify ${what}') }
	assert render_canonical(v).contains('valid=true'), '${what}: ${render_canonical(v)}'
}

fn test_rotate_over_sealed_and_unsealed_runs_151() {
	root := jrs_root('rotate')
	g_jrun_seal_bytes = 6 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	jl := jrs_open('file://${root}/l')
	g_jrn_run_lane = false
	jc := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/c'),
		cx.mk_string(jrs_tenant)]) or { panic('open c') }
	n := 120
	for i in 1 .. n + 1 {
		g_jrn_run_lane = true
		jrs_append(jl, i)
		g_jrn_run_lane = false
		jrs_append(jc, i)
	}
	assert jrs_catalog(jl).len > 0, 'no seal ran'
	ms := jrs_ms(jl)
	eprintln('rotate 151 P5: catalog ${jrs_catalog(jl).len} runs, log ${ms.obj_pack.run_count()} run records unsealed')
	nd, _ := jrs_count(n)
	for seq in 1 .. nd + 1 {
		assert jrs_read(jl, seq) == jrs_read(jc, seq), 'source seq ${seq}'
	}
	g_jrn_run_lane = true
	hl := jrs_rotate(jl, 30, 'file://${root}/lh')
	g_jrn_run_lane = false
	hc := jrs_rotate(jc, 30, 'file://${root}/ch')
	for seq in 1 .. nd + 1 {
		assert jrs_read(hl, seq) == jrs_read(hc, seq), 'the rotated hot journal, seq ${seq}'
	}
	hd := journal_stdlib_builtin('journal-head', [hl]) or { panic('head') }
	assert render_canonical(hd).contains('seq=${nd}'), 'hot head: ${render_canonical(hd)}'
	jrs_verify(hl, 'the laned rotation\'s hot journal')
	jrs_verify(jl, 'the laned source after the rotation')
	jrs_verify(hc, 'the classic rotation\'s hot journal')
}
