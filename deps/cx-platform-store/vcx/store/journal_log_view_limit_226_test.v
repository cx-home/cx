// vtest retry: 0
@[has_globals]
module store

// journal_log_view_limit_226_test.v — https://github.com/cx-home/cx-platform-store/issues/226
// S4 (RULING dispatcher 11:51 ET 12-20; DESIGN-226 S4): a single page whose one flush would take
// the active log past its view limit (2 GiB: one []u8 view, the #223 guard) must never answer
// rc 0 and leave a store the reopen refuses (CXER1120). At test scale the view limit is 16 MiB and
// the file cap 4 MiB:
//   arm 1: a few small pages, then one page of ~20 MiB. It is refused with a typed error before
//          it answers (E_JOURNAL_OPEN_FAILED, #221's drop path), the log's length is unchanged by
//          it, one more small page appends, and after the close the reopen counts every record
//          but the refused page's.
//   arm 2: one page of ~10 MiB (past two caps, under the limit) is accepted, the log rotates on
//          its own flush, and the reopen counts every record.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

const vl226_cap = i64(4 * 1024 * 1024)
const vl226_view = i64(16 * 1024 * 1024)
const vl226_small = 2000

fn vl226_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrn_viewlim226_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn vl226_out(line string) {
	eprintln(line)
	out := os.getenv('CX_VL226_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn vl226_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn vl226_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn vl226_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// vl226_page — one append-all of n row events named from `from`: its answer
fn vl226_page(j cx.Node, from int, n int) cx.Node {
	return vl226_page_pad(j, from, n, 0)
}

// vl226_page_pad — the same with a `note` of `pad` bytes a record (a batch holds at most 65,536
// events, so a page of MiBs at test scale is wide records)
fn vl226_page_pad(j cx.Node, from int, n int, pad int) cx.Node {
	note := if pad > 0 { ' [note "${"n".repeat(pad)}"]' } else { '' }
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	mut sb := []string{cap: n}
	for i in from .. from + n {
		sb << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]${note}]]'
	}
	evs := (cx.parse(sb.join(' ')) or { panic('parse') }).elements
	assert evs.len == n
	return journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
}

// vl226_reopen_span — the stream's span after a reopen (a refused open: 0, 0 and its error)
fn vl226_reopen_span(url string) (int, int, string) {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		return 0, 0, 'none'
	}
	if is_err_value(j) {
		return 0, 0, render_canonical(j)
	}
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	vl226_close(j)
	return first, last, ''
}

fn vl226_reset() {
	g_jrn_run_lane = false
	cxstore.pack_active_file_cap_set(0)
	cxstore.active_log_view_max_set(0)
}

fn test_a_page_past_the_view_limit_is_refused_before_it_answers_226() {
	root := vl226_root('big')
	defer {
		vl226_reset()
		os.rmdir_all(root) or {}
	}
	cxstore.pack_active_file_cap_set(vl226_cap)
	cxstore.active_log_view_max_set(vl226_view)
	url := 'file://${root}/s'
	j := vl226_open(url)
	ms := vl226_ms(j)
	mut n := 0
	e0 := ms.obj_pack.log_end()
	r0 := vl226_page(j, n + 1, vl226_small)
	assert !is_err_value(r0), 'small page: ${render_canonical(r0)}'
	n += vl226_small
	per := f64(ms.obj_pack.log_end() - e0) / f64(vl226_small)
	for _ in 0 .. 2 {
		r := vl226_page(j, n + 1, vl226_small)
		assert !is_err_value(r), 'small page: ${render_canonical(r)}'
		n += vl226_small
	}
	// one page of ~20 MiB of log: 512 B wider records
	big := int(f64(20 * 1024 * 1024) / (per + 512))
	e1 := ms.obj_pack.log_end()
	cxstore.pack_active_226_reset()
	rb := vl226_page_pad(j, n + 1, big, 512)
	e2 := ms.obj_pack.log_end()
	// the largest log end a flush left: past the view limit, the file on disk was one a crash
	// before the seal's rotation leaves for a reopen that refuses it (CXER1120)
	_, lmax, _ := cxstore.pack_active_226_counts()
	refused := is_err_value(rb)
	ans := if refused { render_canonical(rb) } else { 'rc 0' }
	if !refused {
		n += big
	}
	rs := vl226_page(j, n + 1, vl226_small)
	small_ok := !is_err_value(rs)
	if small_ok {
		n += vl226_small
	}
	vl226_close(j)
	first, last, oerr := vl226_reopen_span(url)
	vl226_out('VIEW-LIMIT-226 arm 1: ${per:.1f} B a record; big page ${big} records (~${f64(big) * (per + 512) / 1048576.0:.1f} MiB; view limit ${vl226_view} B, cap ${vl226_cap} B): ${ans}; log end ${e1} -> ${e2} B, largest a flush left ${lmax} B; next small page ok ${small_ok}; reopen span ${first}..${last} (want 1..${n}) ${oerr}')
	assert refused, 'the ~20 MiB page past the view limit answered rc 0 (log end ${e1} -> ${e2} B; a flush left the file at ${lmax} B, past the limit ${vl226_view} B); reopen: ${first}..${last} ${oerr}'
	assert lmax <= vl226_view, 'a flush left the log at ${lmax} B, past the view limit ${vl226_view} B'
	assert ans.contains('E_JOURNAL_OPEN_FAILED') && ans.contains('view limit'), 'the refusal is not the typed one: ${ans}'
	assert e2 == e1, 'the refused page moved the log end ${e1} -> ${e2} B'
	assert small_ok, 'the small page after the refusal: ${render_canonical(rs)}'
	assert oerr == '' && first == 1 && last == n, 'reopen: ${first}..${last} want 1..${n} ${oerr}'
}

fn test_a_page_past_two_caps_under_the_view_limit_is_taken_226() {
	root := vl226_root('mid')
	defer {
		vl226_reset()
		os.rmdir_all(root) or {}
	}
	cxstore.pack_active_file_cap_set(vl226_cap)
	cxstore.active_log_view_max_set(vl226_view)
	url := 'file://${root}/s'
	j := vl226_open(url)
	ms := vl226_ms(j)
	mut n := 0
	e0 := ms.obj_pack.log_end()
	r0 := vl226_page(j, n + 1, vl226_small)
	assert !is_err_value(r0), 'small page: ${render_canonical(r0)}'
	n += vl226_small
	per := f64(ms.obj_pack.log_end() - e0) / f64(vl226_small)
	rot0, _, _ := cxstore.pack_active_226_counts()
	mid := int(f64(10 * 1024 * 1024) / (per + 512))
	e1 := ms.obj_pack.log_end()
	rm := vl226_page_pad(j, n + 1, mid, 512)
	e2 := ms.obj_pack.log_end()
	rot1, _, _ := cxstore.pack_active_226_counts()
	ok := !is_err_value(rm)
	if ok {
		n += mid
	}
	vl226_close(j)
	first, last, oerr := vl226_reopen_span(url)
	vl226_out('VIEW-LIMIT-226 arm 2: page ${mid} records (~${f64(mid) * (per + 512) / 1048576.0:.1f} MiB): ok ${ok}; log end ${e1} -> ${e2} B; rotations ${rot1 - rot0}; reopen span ${first}..${last} (want 1..${n}) ${oerr}')
	assert ok, 'the ~10 MiB page under the view limit: ${render_canonical(rm)}'
	assert rot1 > rot0, 'the log did not rotate on the page\'s flush (log end ${e1} -> ${e2} B)'
	assert oerr == '' && first == 1 && last == n, 'reopen: ${first}..${last} want 1..${n} ${oerr}'
}
