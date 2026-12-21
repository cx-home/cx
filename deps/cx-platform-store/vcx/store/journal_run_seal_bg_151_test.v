// vtest retry: 0
module store

// journal_run_seal_bg_151_test.v — cx-platform-store#151 P12 jrn-seal-background
// (ADDENDUM 5b, design-store151c NOTE 15:13).
//
// The seal (P5, P9) ran on the appending thread at the end of a flush. P12 runs
// it on the store's background job: the op-lock holder snapshots the log's run
// records and a worker splices and compresses them with no lock; the next flush
// adopts the blobs into its own commit; close and an explicit seal join it.
//   (1) a 12,000-record row in pages of 200 (file://, the seal bound small so it
//       comes due many times): NO seal runs on the appending thread
//       (g_jrun_seals stays 0 through the appends), background seals are adopted
//       (g_jrun_bg_seals), and after the join every record is sealed and every
//       entry reads as appended, before and after a reopen;
//   (2) a crash at every byte of a background seal's adopting commit reopens
//       with every entry as appended and takes a re-append;
//   (3) records appended while a background seal runs are neither lost nor
//       sealed twice: the job seals what it snapshotted, the rest stays in the
//       log, and the next seal takes it.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// ── a laned file:// journal (as journal_run_seal_151_test.v opens one) ───────

const jrs_tenant = 'tenant-1'

fn jrs_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_sealbg_${tag}_${os.getpid()}')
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

fn jrs_catalog(j cx.Node) []JrunSealed {
	mut ms := jrs_ms(j)
	return jrun_catalog(mut ms) or { panic(err) }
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

fn jrs_sealed(j cx.Node) int {
	mut n := 0
	for c in jrs_catalog(j) {
		n += c.count
	}
	return n
}

fn jrs_log(root string) string {
	return os.join_path(root, 's', '.cxpack-active')
}

fn jrs_all(j cx.Node, from int, n int) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << jrs_event(i)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

// ── (1) the row: no seal on the appending thread ────────────────────────────

fn test_the_row_seals_off_the_appending_thread_151() {
	root := jrs_root('row')
	g_jrun_seal_bytes = 256 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_jrn_run_exp = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	g_jrn_run_exp = 1
	n := 12000
	g_jrun_seals = 0
	g_jrun_bg_seals = 0
	for p in 0 .. n / 200 {
		jrs_all(j, 1 + p * 200, 200)
	}
	fg := g_jrun_seals
	bg := g_jrun_bg_seals
	eprintln('seal-bg 151 P12 row: ${n} records in pages of 200, seals on the appending thread ${fg}, background seals adopted ${bg}')
	assert fg == 0, '${fg} seals ran on the appending thread during the row'
	assert bg >= 1, 'no background seal was adopted during the row'
	mut ms := jrs_ms(j)
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	assert jrs_sealed(j) == n, '${jrs_sealed(j)} of ${n} records sealed after the join'
	want := jrs_entries(j)
	assert want['#span'] == '1..${n}'
	jrs_close(j)
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'the row, reopened')
	jrs_close(j2)
}

// ── (2) a crash at every byte of a background seal's adopting commit ────────

fn test_crash_at_every_byte_of_a_background_seal_151() {
	root := jrs_root('crash')
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case starts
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
	// the job takes the log's PUBLISHED runs (RULING design-store151d 19:20
	// (3)); a deferred append's run stays for the next seal: one run a record
	published := ms.obj_pack.run_log_base()
	assert ms.obj_pack.run_count() == 24, 'the log holds ${ms.obj_pack.run_count()} runs, 24 appended'
	assert published >= 23, '${published} of 24 runs published before the seal'
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	jrun_seal_bg_wait(ms)
	before := os.file_size(log)
	// the adopting commit alone: the job's blobs, the catalog, the heads
	assert jrun_seal_bg_join(mut ms) or { panic(err) }, 'the background seal was not adopted'
	after := os.file_size(log)
	assert after > before
	assert jrs_sealed(j) == published, 'the job sealed ${jrs_sealed(j)} records, it snapshotted ${published} published'
	jrs_same(jrs_entries(j), want, 'adopted, before the crash')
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
			jrs_append(jc, 25)
			got := jrs_entries(jc)
			nd, nx := jrs_count(25)
			assert got['#span'] == '1..${nd}' && got['sync/x#span'] == '1..${nx}', 'cut ${cut}: the re-append'
		}
		jrs_close(jc)
	}
	assert sealed_seen >= 1, 'no cut kept the background seal whole'
}

// ── (3) appends while a background seal runs ────────────────────────────────

fn test_appends_during_a_background_seal_151() {
	root := jrs_root('during')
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
	mut ms := jrs_ms(j)
	// the job takes the log's PUBLISHED runs (RULING design-store151d 19:20
	// (3)); a deferred append's run stays for the next seal: one run a record
	published := ms.obj_pack.run_log_base()
	assert ms.obj_pack.run_count() == 40, 'the log holds ${ms.obj_pack.run_count()} runs, 40 appended'
	assert published >= 39, '${published} of 40 runs published before the seal'
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	// appended while the worker runs (before or after it ends: either is legal)
	for i in 41 .. 61 {
		jrs_append(j, i)
	}
	assert jrun_seal_bg_join(mut ms) or { panic(err) }
	assert jrs_sealed(j) == published, 'the job sealed ${jrs_sealed(j)} records, it snapshotted ${published} published'
	want := jrs_entries(j)
	nd, nx := jrs_count(60)
	assert want['#span'] == '1..${nd}' && want['sync/x#span'] == '1..${nx}'
	// the rest seals next, once
	assert store_jrun_seal(mut ms) or { panic(err) }
	assert jrs_sealed(j) == 60, '${jrs_sealed(j)} of 60 records sealed after the second seal'
	jrs_same(jrs_entries(j), want, 'after the second seal')
	jrs_close(j)
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'reopened')
	jrs_close(j2)
}

// ── (4) a log due to rotate rotates while appends keep coming ───────────────
// (pjrn-p9u: a background seal installs the log's first n records only; the
// records appended while it ran keep the log holding, and a log that holds
// run records does not rotate — under steady appends it never would, and the
// log's bytes would grow past its bound for good)

fn test_a_due_log_rotates_under_steady_appends_151() {
	root := jrs_root('rotate')
	g_jrun_seal_bytes = 32 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_jrn_run_exp = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jrs_open(url)
	g_jrn_run_exp = 1
	mut ms := jrs_ms(j)
	// a small object bound: the seals' own blobs make the log due to rotate
	ms.obj_pack.set_active_seal(4)
	mut first_cat := ''
	log := jrs_log(root)
	pages := 40
	mut rot := 0
	mut due_run := 0
	mut due_max := 0
	mut prev := i64(0)
	for p in 0 .. pages {
		jrs_all(j, 1 + p * 200, 200)
		if first_cat == '' {
			// (P6: a stream's run list a seal supersedes, as P5's catalog was)
			first_cat = store_alias(ms, jrun_list_alias(jrs_tenant, '')) or { '' }
		}
		sz := os.file_size(log)
		if sz < prev {
			rot++
		}
		prev = sz
		if ms.obj_pack.seal_is_due() {
			due_run++
			if due_run > due_max {
				due_max = due_run
			}
		} else {
			due_run = 0
		}
	}
	n := pages * 200
	eprintln('seal-bg 151 P12 rotate: ${n} records in pages of 200, log rotations ${rot}, longest due streak ${due_max} pages, background seals ${g_jrun_bg_seals}, appending-thread seals ${g_jrun_seals}')
	assert rot >= 1, 'the log never rotated under steady appends (due for ${due_max} pages in a row)'
	assert due_max <= 3, 'the log stayed due to rotate for ${due_max} pages in a row'
	// one list a stream: each background seal retracts the one it supersedes
	assert first_cat != '' && first_cat != (store_alias(ms, jrun_list_alias(jrs_tenant, '')) or { '' })
	assert !store_root_is_blob(ms, first_cat), 'a superseded run list is still a root'
	if _ := store_alias(ms, jrun_catalog_alias) {
		assert false, 'P6 writes no store-wide catalog'
	}
	want := jrs_entries(j)
	assert want['#span'] == '1..${n}'
	jrs_close(j)
	j2 := jrs_open(url)
	jrs_same(jrs_entries(j2), want, 'rotated under appends, reopened')
	jrs_close(j2)
}
