module store

// cx-platform-store#172: a file:// journal store reopened when its
// .cxpack-active is ~2.4 MB made every append allocate ~3.5x the active pack
// (~8.6 MB a 1 KB append; a served bus loop's audit store: 11.2 GB over 1,300
// publishes against 167 MB before the #151 P10 board). A fresh store of the
// same size does not; what triggers it is the store's size at open.
//
// (1) lane on (the default): 2,400 appends of ~1 KB, close, reopen, 200
//     appends: the reopened appends allocate <= 64 KB each, and no more than
//     2x the fresh store's last 200;
// (2) the same at `background` (a served audit store's level);
// (3) the same with the lane off (the classic form) — the A/B arm.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const ra_pad = 'x'.repeat(900)

fn ra_event(i int) cx.Node {
	src := '[audit kind=:publish identity="m-${i}" [record [id "m-${i}"] [body "${ra_pad}"] [n ${i}]]]'
	return (cx.parse(src) or { panic('parse') }).elements[0]
}

fn ra_open(url string, level string) cx.Node {
	mut args := [cx.mk_string(url), cx.mk_string('acme')]
	if level != '' {
		args << cx.mk_map([cx.mk_entry('durability', cx.mk_string(level)),
			cx.mk_entry('flush-interval-ms', cx.mk_string('10'))])
	}
	return journal_stdlib_builtin('journal-open', args) or { panic('open ${url}') }
}

fn ra_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn ra_append(j cx.Node, i int) {
	at := cx.mk_map([cx.mk_entry('stream', cx.mk_string('audit/bus')),
		cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
	r := journal_stdlib_builtin('journal-append', [j, ra_event(i), at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

// ra_appends — n appends from seq i0; answers the bytes allocated (every
// thread: a background seal or checkpoint counts) per append
fn ra_appends(j cx.Node, i0 int, n int) i64 {
	gc_collect()
	a0 := gc_total_allocated()
	for i in i0 .. i0 + n {
		ra_append(j, i)
	}
	return i64(gc_total_allocated() - a0) / n
}

fn ra_active_size(root string) i64 {
	mut sz := i64(0)
	for f in os.ls(root) or { []string{} } {
		if f.contains('cxpack-active') {
			sz += os.file_size(os.join_path(root, f))
		}
	}
	return sz
}

fn ra_case(lane bool, level string) {
	caps_set_all()
	was := g_jrn_run_lane
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = was
	}
	root := os.join_path(os.temp_dir(), 'cx-ra-172-${lane}${level}-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := ra_open(url, level)
	ra_appends(j, 0, 2200)
	fresh := ra_appends(j, 2200, 200)
	ra_close(j)
	act := ra_active_size('${root}/s')
	j2 := ra_open(url, level)
	reopened := ra_appends(j2, 2400, 200)
	ra_close(j2)
	println('REOPEN-172 lane=${lane} level=${level}: active ${act} B at open; fresh ${fresh} B an append, reopened ${reopened} B an append')
	assert reopened <= 64 * 1024, 'lane=${lane}: a reopened store (active ${act} B) allocates ${reopened} B an append (fresh: ${fresh} B)'
	assert reopened <= 2 * fresh + 16 * 1024, 'lane=${lane}: reopened ${reopened} B an append against fresh ${fresh} B'
}

fn test_a_reopened_laned_store_allocates_what_a_fresh_one_does_172() {
	ra_case(true, '')
}

fn test_a_reopened_laned_background_store_allocates_what_a_fresh_one_does_172() {
	ra_case(true, 'background')
}

fn test_a_reopened_classic_store_allocates_what_a_fresh_one_does_172() {
	ra_case(false, '')
}

// (4) the cause (design-connector88f, #172 issuecomment-7560257642): a log
// whose run records a seal holds (sealed, not yet rotated away) reopens
// through jrun_dir_load, which decoded the whole sealed run once PER log run
// record (jrun_sealed_hash_at). 600 one-entry appends sealed in place: the
// reopen decodes the sealed run once, and its journal:open allocates no more
// than 2x the open of the same log never sealed (+1 MB): today 3.15 GB, 564x
fn ra_sealed_open(seal bool) (i64, i64, u64) {
	caps_set_all()
	was := g_jrn_run_lane
	g_jrn_run_lane = true
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case makes
	root := os.join_path(os.temp_dir(), 'cx-ra-172-seal-${seal}-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = was
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := ra_open(url, '')
	for i in 0 .. 600 {
		ra_append(j, i)
	}
	if seal {
		jj, _, _ := jrn_get_open(j)
		mut ms := store_lookup(jj.store_id) or { panic('store') }
		assert store_jrun_seal(mut ms) or { panic(err) }, 'the seal did not run'
	}
	ra_close(j)
	act := ra_active_size('${root}/s')
	gc_collect()
	r0 := g_jrun_sealed_reads
	a0 := gc_total_allocated()
	j2 := ra_open(url, '')
	opened := i64(gc_total_allocated() - a0)
	reads := g_jrun_sealed_reads - r0
	ra_append(j2, 600)
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('audit/bus')]) or { panic('head') }
	assert jrn_entry_attr(h.element(), 'seq') == '601', 'seal=${seal}: head after the reopen: ${render_canonical(h)}'
	ra_close(j2)
	return act, opened, reads
}

fn test_a_reopen_decodes_each_sealed_run_once_172() {
	act0, plain, _ := ra_sealed_open(false)
	act, opened, reads := ra_sealed_open(true)
	println('REOPEN-172 sealed in place: active ${act} B; journal:open allocated ${opened} B, ${reads} sealed-run decodes (never sealed: ${plain} B over ${act0} B)')
	assert reads <= 1, 'a reopen over 600 sealed-in-place records decoded the sealed run ${reads} times'
	assert opened <= 2 * plain + 1024 * 1024, 'a reopen over 600 sealed-in-place records allocated ${opened} B; the same log never sealed opens in ${plain} B'
}
