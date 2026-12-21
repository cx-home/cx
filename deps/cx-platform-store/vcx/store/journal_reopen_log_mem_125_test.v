// vtest retry: 0
module store

// journal_reopen_log_mem_125_test.v — https://github.com/cx-home/v/issues/125 V11
// (design-v125d 16:01 ET 12-15): what a journal's reopen allocates for the active log its last
// close left. The open read the whole log into memory, copied every record out of it, read each
// run record again and decoded every frame (red: ~7 to 9 bytes a byte of the log). It walks the
// log in one window and keeps what the run directory needs: at most 1 byte a byte of the log.
//   (1) a log of run records no seal has taken;
//   (2) a log whose first part a background seal has sealed and no rotation has dropped;
//   (3) after either reopen every entry, the head, and the log's own bytes are what they were.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import os

const jrm_page = 1000

fn jrm_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jrm_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jrm_append(j cx.Node, page int) {
	mut evs := []cx.Node{cap: jrm_page}
	for k in page * jrm_page + 1 .. (page + 1) * jrm_page + 1 {
		evs << (cx.parse('[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
	}
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or { panic('append-all') }
	assert !is_err_value(r), render_canonical(r)
}

// jrm_read — every entry of the journal, a hash a page, and its head
fn jrm_read(j cx.Node, pages int) []string {
	mut out := []string{}
	for p in 0 .. pages {
		s := journal_stdlib_builtin('journal-slice', [j, cx.mk_int(i64(p * jrm_page + 1)),
			cx.mk_int(i64((p + 1) * jrm_page))]) or { panic('slice') }
		assert store_seq_items(s).len == jrm_page, 'page ${p}: ${store_seq_items(s).len} entries'
		out << sha256.hexhash(render_canonical(s))
	}
	out << render_canonical(journal_stdlib_builtin('journal-head', [j]) or { panic('head') })
	return out
}

fn jrm_count(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	_, last := jrn_run_span(jj.store_id, 'acme', '')
	return last
}

// jrm_row — the reopen of the journal at `root`: the bytes it allocates a byte of the log
fn jrm_row(what string, root string, pages int, before []string) {
	log := os.join_path(root, 's', '.cxpack-active')
	raw := os.read_bytes(log) or { panic(err) }
	a0 := gc_thread_allocated()
	j := jrm_open('file://${root}/s')
	n := jrm_count(j)
	a := gc_thread_allocated() - a0
	per := f64(a) / f64(raw.len)
	println('REOPEN-125 ${what}: log ${raw.len} B, open and count ${a} B allocated, ${per:.2f} B a log byte, ${n} records')
	assert n == pages * jrm_page
	after := os.read_bytes(log) or { panic(err) }
	assert after == raw, '${what}: the open wrote the log'
	assert jrm_read(j, pages) == before, '${what}: an entry or the head reads otherwise after the reopen'
	assert per <= 1.0, '${what}: the reopen allocated ${per:.2f} bytes a byte of the active log'
	jrm_close(j)
}

fn jrm_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_jrm125_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn test_reopen_of_an_unsealed_log() {
	root := jrm_root('live')
	g_jrun_seal_bytes = i64(1) << 40
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	pages := 40
	j := jrm_open('file://${root}/s')
	for p in 0 .. pages {
		jrm_append(j, p)
	}
	before := jrm_read(j, pages)
	jrm_close(j)
	jrm_row('unsealed', root, pages, before)
}

fn test_reopen_of_a_log_a_background_seal_has_taken_part_of() {
	root := jrm_root('dead')
	g_jrun_seal_bytes = i64(1) << 20
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jrm_open('file://${root}/s')
	s0 := g_jrun_bg_seals
	mut pages := 0
	for pages < 45 && g_jrun_bg_seals == s0 {
		jrm_append(j, pages)
		pages++
	}
	assert g_jrun_bg_seals > s0, 'no background seal was adopted in ${pages} pages'
	g_jrun_seal_bytes = i64(1) << 40 // no other seal, and no rotation at the close
	for _ in 0 .. 12 {
		jrm_append(j, pages)
		pages++
	}
	jj, _, _ := jrn_get_open(j)
	ms := store_lookup(jj.store_id) or { panic('store') }
	dead, live := ms.obj_pack.runs_dead_live()
	println('REOPEN-125 sealed in part: ${pages} pages, ${dead} B dead, ${live} B live in the log')
	assert dead > 0, 'the log holds no record the seal took'
	before := jrm_read(j, pages)
	jrm_close(j)
	jrm_row('sealed in part', root, pages, before)
}
