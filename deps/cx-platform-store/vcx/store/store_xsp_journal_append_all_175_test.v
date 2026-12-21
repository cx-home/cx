module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import cxstore
import encoding.hex
import net
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/175 (DESIGN-175, RULING DECIDE-1 00:47 ET
// 12-10): `$journal:append-all` on a journal whose store is mounted over the XSP store profile
// was refused CXER4610, so sync.cx fell back to one `journal:append` an event — about five
// exchanges and four durable writes on the daemon a record (2,400 records 50 s vs 0.2 s on
// file://). The page now travels as ONE request, `journal-append-all` (xsp_store_profile.md
// §4.3), and the daemon runs the same local append-all on its own mount:
//  1. one page of 200 events is 1 exchange on the store wire and the device flushes of ONE
//     commit on the daemon (a single full append's);
//  2. the entries are byte-equal to the same events appended with append-all on a file://
//     store, and read back over the wire as those;
//  3. a refused page (expect-pos missed) appends nothing, leaves the head, and answers the
//     local refusal's code;
//  4. the same request id sent twice is one page in the journal and the same reply twice;
//  5. an append after it continues the chain.
// The daemon runs in this process (a real listener and the real client session), so its
// flushes count here.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn x175_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn x175_never() bool {
	return false
}

fn x175_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_x175_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// the daemon: one file:// mount served on the XSP store profile; its url and the mount
fn x175_serve(root string) (string, cx.Node) {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := x175_free_port()
	assert port != 0, 'no free port'
	listener := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(listener), 'listen: ${svc_err_text(listener)}'
	cfg := XspConfig{
		enabled:       true
		addr:          '127.0.0.1:${port}'
		identity_did:  me.did
		identity_seed: hex.decode(me.seed_hex) or { panic(err) }
	}
	ctx := ServeContext{
		mounts:   {
			'main': local
		}
		xsp_addr: cfg.addr
		xsp_did:  me.did
		xsp_cfg:  cfg
	}
	mut srv := new_store_xsp_server(cfg, ctx)
	spawn store_xsp_liveness_sweeper(mut srv)
	spawn store_xsp_accept_loop(mut srv, listener, x175_never)
	return 'cx-store+xsp://127.0.0.1:${port}/', local
}

// x175_quiet joins a store's background refs checkpoint (a store handle, or a journal's)
fn x175_quiet(h cx.Node) {
	mut ms := store_for_guard(h) or {
		j, _, ok := jrn_get_open(h)
		assert ok
		store_lookup(j.store_id) or { panic('no store') }
	}
	store_lock_enter(mut ms)
	store_ckpt_join(mut ms)
	store_lock_exit(mut ms)
}

// the client: a store handle on the daemon (a DID-proven session) and a journal on it
fn x175_client(url string) (cx.Node, cx.Node) {
	caps_set_all()
	seed := []u8{len: 32, init: 0x75}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_X175_SEED', seed.hex(), true)
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X175_SEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string(url), idopts]) or {
		panic('xsp open: ${err}')
	}
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	jx := journal_stdlib_builtin('journal-attach', [hx, cx.mk_string('acme')]) or {
		panic('attach: ${err}')
	}
	assert !is_err_value(jx), 'attach: ${render_canonical(jx)}'
	return hx, jx
}

fn x175_local(root string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/local'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn x175_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [v ${i}] [note \'page row ${i}\']]]') or {
		panic('parse')
	}).elements[0]
}

fn x175_page(from int, n int) cx.Node {
	mut evs := []cx.Node{cap: n}
	for i in from .. from + n {
		evs << x175_ev(i)
	}
	return jrn_seq(evs)
}

fn x175_attr(durability string, expect int) cx.Node {
	mut es := [cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('s1'))]
	if durability != '' {
		es << cx.mk_entry('durability', cx.mk_string(durability))
	}
	if expect >= 0 {
		es << cx.mk_entry('expect-pos', cx.mk_int(expect))
	}
	return cx.mk_map(es)
}

fn x175_append_all(j cx.Node, page cx.Node, at cx.Node) cx.Node {
	return journal_stdlib_builtin('journal-append-all', [j, page, at]) or { cx.mk_null() }
}

fn x175_read(j cx.Node, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string('s1')]) or {
		cx.mk_null()
	}
	return render_canonical(r)
}

fn x175_code(r cx.Node) string {
	if !is_err_value(r) || !r.is_element() {
		return ''
	}
	return sw_attr(r.element(), 'code')
}

fn x175_rb(hx cx.Node) &RemoteBackend {
	ms := store_for_guard(hx) or { panic('no store') }
	assert ms.remote != unsafe { nil }
	return ms.remote
}

fn test_append_all_over_xsp_is_one_request_one_commit_and_byte_equal_175() {
	x175_one_request(true)
}

fn test_append_all_over_xsp_is_one_request_one_commit_and_byte_equal_lane_off_175() {
	x175_one_request(false)
}

fn x175_one_request(lane bool) {
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = true
	}
	root := x175_root('one${lane}')
	defer {
		os.rmdir_all(root) or {}
	}
	url, sroot := x175_serve(root)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	jl := x175_local(root)
	// what one full append's commit flushes on a file:// store
	f0 := cxstore.sync_count_full()
	one := journal_stdlib_builtin('journal-append', [x175_local(root + '/one'), x175_ev(0),
		x175_attr('full', -1)]) or { cx.mk_null() }
	assert !is_err_value(one), render_canonical(one)
	one_flushes := cxstore.sync_count_full() - f0
	assert one_flushes > 0
	store_counting = true
	defer {
		store_counting = false
	}
	mut want_all := []string{}
	for p in 0 .. 3 {
		page := x175_page(p * 200 + 1, 200)
		// a refs checkpoint a commit starts is a background job (one per ~256 appends' refs):
		// held at its start while the page's commit is counted, joined after (the 151 row)
		stdatomic.store_u64(&g_ckpt_gate, 1)
		want := x175_append_all(jl, page, x175_attr('full', -1))
		assert !is_err_value(want), 'local page ${p}: ${render_canonical(want)}'
		x0 := xcl_exchanges
		s0 := cxstore.sync_count_full()
		got := x175_append_all(jx, page, x175_attr('full', -1))
		n := xcl_exchanges - x0
		flushes := cxstore.sync_count_full() - s0
		stdatomic.store_u64(&g_ckpt_gate, 0)
		x175_quiet(sroot)
		x175_quiet(jl)
		println('X175 lane=${lane} page ${p}: 200 events over xsp: ${n} exchanges, ${flushes} full flushes on the daemon (one full append: ${one_flushes})')
		assert !is_err_value(got), 'page ${p} over xsp: ${render_canonical(got)}'
		assert n == 1, 'page ${p}: ${n} exchanges on the store wire (want 1: one journal-append-all)'
		assert flushes == one_flushes, 'page ${p}: ${flushes} full device flushes on the daemon; one commit makes ${one_flushes}'
		assert render_canonical(got) == render_canonical(want), 'page ${p}: the served entries are the file:// ones'
		want_all << render_canonical(want)
	}
	// read back over the wire as the local entries
	for seq in [1, 200, 201, 455, 600] {
		assert x175_read(jx, seq) == x175_read(jl, seq), 'seq ${seq} reads back over the wire as on file://'
	}
	// 5. a single append after it continues the chain, on both
	a1 := journal_stdlib_builtin('journal-append', [jx, x175_ev(601), x175_attr('', -1)]) or {
		cx.mk_null()
	}
	a2 := journal_stdlib_builtin('journal-append', [jl, x175_ev(601), x175_attr('', -1)]) or {
		cx.mk_null()
	}
	assert !is_err_value(a1), render_canonical(a1)
	assert render_canonical(a1) == render_canonical(a2), 'the append after the served pages is the file:// one'
	_ = hx
}

fn test_a_refused_served_page_appends_nothing_175() {
	root := x175_root('refuse')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	_, jx := x175_client(url)
	jl := x175_local(root)
	for j in [jx, jl] {
		r := x175_append_all(j, x175_page(1, 10), x175_attr('', -1))
		assert !is_err_value(r), render_canonical(r)
	}
	// expect-pos missed (the head is 10): the local refusal, its code over the wire
	want := x175_append_all(jl, x175_page(11, 20), x175_attr('', 4))
	got := x175_append_all(jx, x175_page(11, 20), x175_attr('', 4))
	assert x175_code(want) != '', render_canonical(want)
	assert x175_code(got) == x175_code(want), 'over xsp: ${render_canonical(got)}; local: ${render_canonical(want)}'
	// nothing appended: seq 11 is absent and the next page lands at 11 on both
	assert x175_read(jx, 11) == x175_read(jl, 11)
	a := x175_append_all(jx, x175_page(11, 5), x175_attr('', 10))
	b := x175_append_all(jl, x175_page(11, 5), x175_attr('', 10))
	assert !is_err_value(a), render_canonical(a)
	assert render_canonical(a) == render_canonical(b), 'the head did not move on the refused page'
}

fn test_the_same_request_id_twice_is_one_page_and_the_same_reply_175() {
	x175_rid_twice(true)
}

fn test_the_same_request_id_twice_is_one_page_and_the_same_reply_lane_off_175() {
	x175_rid_twice(false)
}

fn x175_rid_twice(lane bool) {
	g_jrn_run_lane = lane
	defer {
		g_jrn_run_lane = true
	}
	root := x175_root('rid${lane}')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	first := x175_append_all(jx, x175_page(1, 3), x175_attr('', -1))
	assert !is_err_value(first), render_canonical(first)
	rb := x175_rb(hx)
	verb := sxj_append_all_verb('acme', 'rid-175-a', x175_page(4, 50), x175_attr('', -1),
		none)
	r1, ok1 := xcl_exchange(rb, 'journal-append-all', verb)
	assert ok1, render_canonical(r1)
	r2, ok2 := xcl_exchange(rb, 'journal-append-all', verb)
	assert ok2, render_canonical(r2)
	assert render_canonical(r1) == render_canonical(r2), 'the resend answers the first reply'
	// one page: seq 53 is its last entry, seq 54 is absent and the next page lands there
	assert x175_read(jx, 53).starts_with('[entry seq=53 '), x175_read(jx, 53)
	nxt := x175_append_all(jx, x175_page(54, 2), x175_attr('', 53))
	assert !is_err_value(nxt), 'the resend appended a second page: ${render_canonical(nxt)}'
}

// the design's timing row: a served page against a file:// page, the same durability, x20 on
// one box; the medians (ms) print as X175-TIME. Runs only with X175_TIME=1 (a quiet box).
fn test_a_served_page_against_a_file_page_x20_175() {
	if os.getenv('X175_TIME') != '1' {
		return
	}
	dur := if os.getenv('X175_DUR') == '' { 'full' } else { os.getenv('X175_DUR') }
	root := x175_root('time')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	_, jx := x175_client(url)
	jl := x175_local(root)
	jd := x175_local(root + '/docs')
	// one page each first: the stream's genesis and the session's attach are not timed
	assert !is_err_value(x175_append_all(jx, x175_page(1, 200), x175_attr(dur, -1)))
	assert !is_err_value(x175_append_all(jl, x175_page(1, 200), x175_attr(dur, -1)))
	g_jrn_run_lane = false
	assert !is_err_value(x175_append_all(jd, x175_page(1, 200), x175_attr(dur, -1)))
	g_jrn_run_lane = true
	mut td := []f64{}
	mut ts := []f64{}
	mut tl := []f64{}
	c0 := g_sxj_aa_calls
	d0, a0, e0 := g_sxj_aa_dec_ns, g_sxj_aa_app_ns, g_sxj_aa_enc_ns
	b0, x0, k0 := g_xcl_aa_build_ns, g_xcl_aa_x_ns, g_xcl_aa_dec_ns
	for r in 0 .. 20 {
		page := x175_page(201 + r * 200, 200)
		t0 := time.sys_mono_now()
		a := x175_append_all(jl, page, x175_attr(dur, -1))
		t1 := time.sys_mono_now()
		b := x175_append_all(jx, page, x175_attr(dur, -1))
		t2 := time.sys_mono_now()
		assert !is_err_value(a) && !is_err_value(b)
		tl << f64(t1 - t0) / 1e6
		ts << f64(t2 - t1) / 1e6
		// the documents form on file:// (the form the daemon's served page takes)
		g_jrn_run_lane = false
		t3 := time.sys_mono_now()
		d := x175_append_all(jd, page, x175_attr(dur, -1))
		td << f64(time.sys_mono_now() - t3) / 1e6
		g_jrn_run_lane = true
		assert !is_err_value(d)
	}
	calls := f64(g_sxj_aa_calls - c0) * 1e6
	println('X175-PHASES ms a page over ${g_sxj_aa_calls - c0} pages: client build ${f64(g_xcl_aa_build_ns - b0) / calls:.3f}, exchange ${f64(g_xcl_aa_x_ns - x0) / calls:.3f} (daemon decode ${f64(g_sxj_aa_dec_ns - d0) / calls:.3f}, append-all ${f64(g_sxj_aa_app_ns - a0) / calls:.3f}, answer encode ${f64(g_sxj_aa_enc_ns - e0) / calls:.3f}), client decode ${f64(g_xcl_aa_dec_ns - k0) / calls:.3f}')
	ts.sort()
	tl.sort()
	td.sort()
	md := (td[9] + td[10]) / 2
	println('X175-TIME-DOCS durability=${dur} file:// documents form (no run lane) median ${md:.3f} ms (min ${td[0]:.3f} max ${td[19]:.3f})')
	ms := (ts[9] + ts[10]) / 2
	ml := (tl[9] + tl[10]) / 2
	println('X175-TIME durability=${dur} pages=20x200 served median ${ms:.3f} ms (min ${ts[0]:.3f} max ${ts[19]:.3f}); file:// median ${ml:.3f} ms (min ${tl[0]:.3f} max ${tl[19]:.3f}); served - file ${ms - ml:.3f} ms (bar <= 1)')
}

// JUDGED 02:15 (1): a recorded request whose entries cannot be read back is refused with a
// code — never appended a second time
fn test_a_recorded_request_whose_entries_cannot_be_read_is_refused_not_appended_again_175() {
	root := x175_root('ridfault')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	rb := x175_rb(hx)
	verb := sxj_append_all_verb('acme', 'rid-175-f', x175_page(1, 20), x175_attr('', -1),
		none)
	r1, ok1 := xcl_exchange(rb, 'journal-append-all', verb)
	assert ok1 && !xcl_is_err(r1), render_canonical(r1)
	g_sxj_rid_read_fault = true
	r2, _ := xcl_exchange(rb, 'journal-append-all', verb)
	g_sxj_rid_read_fault = false
	println('X175-RIDFAULT the resend answers ${render_canonical(r2)}')
	assert x175_code(r2) == 'cx-err:CXER5015', 'a resend whose recorded entries cannot be read: ${render_canonical(r2)}'
	// one page: seq 21 is absent and the next page lands there
	assert !x175_read(jx, 21).starts_with('[entry'), 'the resend appended the page again: ${x175_read(jx,
		21)}'
	nxt := x175_append_all(jx, x175_page(21, 2), x175_attr('', 20))
	assert !is_err_value(nxt), 'the resend appended a second page: ${render_canonical(nxt)}'
}

// JUDGED 02:15 (2): a request id is bound to its page — the same id with another page is
// refused CXER5030, never answered the first page's entries; the journal is unchanged
fn test_the_same_request_id_with_another_page_is_refused_175() {
	root := x175_root('ridreuse')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	rb := x175_rb(hx)
	v1 := sxj_append_all_verb('acme', 'rid-175-r', x175_page(1, 5), x175_attr('', -1),
		none)
	r1, ok1 := xcl_exchange(rb, 'journal-append-all', v1)
	assert ok1 && !xcl_is_err(r1), render_canonical(r1)
	for v2 in [
		sxj_append_all_verb('acme', 'rid-175-r', x175_page(6, 5), x175_attr('', -1), none),
		sxj_append_all_verb('acme', 'rid-175-r', x175_page(1, 5), x175_attr('', 4), none),
		sxj_append_all_verb('acme', 'rid-175-r', x175_page(1, 5), x175_attr('', -1),
			cx.mk_map([cx.mk_entry('note', cx.mk_string('x'))])),
	] {
		r2, _ := xcl_exchange(rb, 'journal-append-all', v2)
		assert x175_code(r2) == 'cx-err:CXER5030', 'the same rid, another page: ${render_canonical(r2)}'
	}
	// the resend of the first page still answers it
	r3, ok3 := xcl_exchange(rb, 'journal-append-all', v1)
	assert ok3 && render_canonical(r3) == render_canonical(r1), render_canonical(r3)
	assert !x175_read(jx, 6).starts_with('[entry')
	nxt := x175_append_all(jx, x175_page(6, 2), x175_attr('', 5))
	assert !is_err_value(nxt), render_canonical(nxt)
}
