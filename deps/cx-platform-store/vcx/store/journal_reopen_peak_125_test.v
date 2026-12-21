// vtest retry: 0
module store

// journal_reopen_peak_125_test.v — https://github.com/cx-home/v/issues/125 S2 (DESIGN-125 (24),
// design-v125f 21:05 ET 12-16): the reopen adds nothing to the peak. A close that leaves an active
// log of 4 MB or more, its first part sealed by a background seal and not rotated away (the close
// seals only when the dead bytes pass the live ones), then a reopen and a count: the row read
// 4.19 MB allocated and +3.5 MB of peak for it (box-p dv125f/row13.log, 96,000, form L, r=2,3,5).
// Green: the open and the count allocate at most 0.1 B a byte of the log plus 0.5 MB, and
// every entry, the head and the log's own bytes are what they were.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import os

const jrp_page = 1000

fn jrp_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jrp_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jrp_append(j cx.Node, page int) {
	mut evs := []cx.Node{cap: jrp_page}
	for k in page * jrp_page + 1 .. (page + 1) * jrp_page + 1 {
		evs << (cx.parse('[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
	}
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or { panic('append-all') }
	assert !is_err_value(r), render_canonical(r)
}

// jrp_read — every entry of the journal, a hash a page, and its head
fn jrp_read(j cx.Node, pages int) []string {
	mut out := []string{}
	for p in 0 .. pages {
		s := journal_stdlib_builtin('journal-slice', [j, cx.mk_int(i64(p * jrp_page + 1)),
			cx.mk_int(i64((p + 1) * jrp_page))]) or { panic('slice') }
		assert store_seq_items(s).len == jrp_page, 'page ${p}: ${store_seq_items(s).len} entries'
		out << sha256.hexhash(render_canonical(s))
	}
	out << render_canonical(journal_stdlib_builtin('journal-head', [j]) or { panic('head') })
	return out
}

fn jrp_count(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	_, last := jrn_run_span(jj.store_id, 'acme', '')
	return last
}

fn jrp_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_jrp125_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// jrp_case — a log of at least `want` bytes whose first part (about `seal` bytes) a background
// seal took, closed, reopened and counted
fn jrp_case(tag string, seal i64, want i64) {
	root := jrp_root(tag)
	g_jrun_seal_bytes = seal
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	log := os.join_path(root, 's', '.cxpack-active')
	j := jrp_open('file://${root}/s')
	s0 := g_jrun_bg_seals
	mut pages := 0
	for pages < 400 && g_jrun_bg_seals == s0 {
		jrp_append(j, pages)
		pages++
	}
	assert g_jrun_bg_seals > s0, 'no background seal was adopted in ${pages} pages'
	g_jrun_seal_bytes = i64(1) << 40 // no other seal, and no rotation at the close
	for pages < 800 && os.file_size(log) < u64(want) {
		jrp_append(j, pages)
		pages++
	}
	jj, _, _ := jrn_get_open(j)
	ms := store_lookup(jj.store_id) or { panic('store') }
	dead, live := ms.obj_pack.runs_dead_live()
	assert dead > 0, 'the log holds no record the seal took'
	before := jrp_read(j, pages)
	jrp_close(j)
	raw := os.read_bytes(log) or { panic(err) }
	assert raw.len >= want, 'the log the close left is ${raw.len} B'
	sr0 := g_jrun_sealed_reads
	a0 := gc_thread_allocated()
	j2 := jrp_open('file://${root}/s')
	a1 := gc_thread_allocated()
	n := jrp_count(j2)
	a2 := gc_thread_allocated()
	sr := g_jrun_sealed_reads - sr0 // (the reads after it read entries)
	a := a2 - a0
	room := 0.1 * f64(raw.len) + 512.0 * 1024.0
	println('REOPEN-PEAK-125 ${tag}: ${pages} pages, log ${raw.len} B (${dead} B dead, ${live} B live), open ${a1 - a0} B + count ${a2 - a1} B = ${a} B allocated, ${f64(a) / f64(raw.len):.3f} B a log byte; room ${room:.0f} B; ${sr} sealed runs read')
	assert n == pages * jrp_page, '${tag}: counted ${n}'
	after := os.read_bytes(log) or { panic(err) }
	assert after == raw, '${tag}: the open wrote the log'
	assert jrp_read(j2, pages) == before, '${tag}: an entry or the head reads otherwise after the reopen'
	assert sr == 0, '${tag}: the reopen and count decoded ${sr} sealed runs'
	assert f64(a) <= room, '${tag}: the reopen and count allocated ${a} B for a log of ${raw.len} B (room ${room:.0f})'
	jrp_close(j2)
}

fn test_reopen_of_a_4mb_log_sealed_in_part() {
	jrp_case('mid', i64(1) << 20, i64(4) << 20)
}

fn test_reopen_of_a_log_sealed_in_its_larger_part() {
	jrp_case('big', i64(3) << 20, i64(5) << 20)
}
