module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/175 STEP 2 (RULING DECIDE-1 02:01 ET 12-11,
// design-store151u): a journal served over the XSP store profile reads and appends on its run
// lane through the daemon. A daemon that confirms the feature token `store-journal-served`
// runs the client's journal reads (read / slice / since / head / verify) and appends on its own
// mount: a single append is a journal-append-all of one event, and a served page takes the run
// lane like a file:// page. Rows (red on store175-ad):
//  1. a journal written on file:// by the default run lane, then served: the client's read,
//     slice, since, head and verify equal the file:// answers (never (), never CXER5029);
//  2. the client's single append chains from the true head (seq 4, prev = seq 3's hash) and
//     the daemon's own handle reads it; a page of 200 after it lands on the run lane;
//  3. a client whose session does not hold the token keeps https://github.com/cx-home/cx-platform-store/issues/188's
//     refusal on that journal (CXER5029 — never () and never a second seq 1).
// The timing rows (pages of 20 / 200 / 2,000, served vs file://, QUAL-1) run under X175_TIME2=1.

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
	jx := journal_stdlib_builtin('journal-attach', [hx, cx.mk_string('acme'), cx.mk_map([
		sw_kv('lane', cx.mk_string('run')),
	])]) or { panic('attach: ${err}') }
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

const x175s_token = 'store-journal-served'

fn x175s_verify(j cx.Node) string {
	v := x175s_call('journal-verify', [j, cx.mk_map([cx.mk_entry('stream', cx.mk_string('s1'))])])
	assert v.contains('valid=true'), v
	return v
}

fn x175s_call(name string, args []cx.Node) string {
	r := journal_stdlib_builtin(name, args) or { cx.mk_null() }
	return render_canonical(r)
}

// the served mount's own journal, written on the run lane before any client attaches
fn x175s_seed(local cx.Node, n int) cx.Node {
	jd := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert !is_err_value(jd), render_canonical(jd)
	for i in 1 .. n + 1 {
		r := journal_stdlib_builtin('journal-append', [jd, x175_ev(i), x175_attr('', -1)]) or {
			cx.mk_null()
		}
		assert !is_err_value(r), render_canonical(r)
	}
	ms := store_for_guard(local) or { panic('store') }
	assert svc_lane_holds(ms, store_handle_of(local) or { -1 }, 'acme', 's1'), 'the seeded stream is on the run lane'
	return jd
}

fn test_a_journal_written_on_the_run_lane_reads_and_appends_through_the_daemon_175() {
	root := x175_root('srv2')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x175_serve(root)
	jd := x175s_seed(local, 3)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	feats := xcl_features(x175_rb(hx)) or { '' }
	assert feats.split(' ').contains(x175s_token), 'the daemon confirms ${x175s_token}: ${feats}'
	s1 := cx.mk_string('s1')
	// 1. reads equal the daemon's own handle's
	for seq in [1, 2, 3, 4] {
		assert x175_read(jx, seq) == x175_read(jd, seq), 'read ${seq}: ${x175_read(jx, seq)}'
	}
	assert x175_read(jx, 3).starts_with('[entry seq=3 ')
	assert x175s_call('journal-slice', [jx, cx.mk_int(1), cx.mk_int(3), s1]) == x175s_call('journal-slice',
		[jd, cx.mk_int(1), cx.mk_int(3), s1])
	assert x175s_call('journal-since', [jx, cx.mk_int(0), s1]) == x175s_call('journal-since',
		[jd, cx.mk_int(0), s1])
	assert x175s_call('journal-head', [jx, s1]) == x175s_call('journal-head', [jd, s1])
	assert x175s_verify(jx) == x175s_verify(jd)
	// 2. a single append chains from the true head
	a := journal_stdlib_builtin('journal-append', [jx, x175_ev(4), x175_attr('', -1)]) or {
		cx.mk_null()
	}
	assert !is_err_value(a), render_canonical(a)
	assert render_canonical(a).starts_with('[entry seq=4 '), render_canonical(a)
	assert x175_read(jd, 4) == render_canonical(a), 'the daemon reads the client\'s seq 4'
	p := x175_append_all(jx, x175_page(5, 200), x175_attr('', 4))
	assert !is_err_value(p), render_canonical(p)
	ms := store_for_guard(local) or { panic('store') }
	assert svc_lane_holds(ms, store_handle_of(local) or { -1 }, 'acme', 's1')
	for seq in [5, 104, 204] {
		assert x175_read(jx, seq) == x175_read(jd, seq)
	}
	// a fresh daemon-side handle (jd's head is the one it read before the client's appends)
	jd2 := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert x175s_verify(jx) == x175s_verify(jd2)
}

fn test_a_session_without_the_token_keeps_the_188_refusal_on_a_laned_journal_175() {
	root := x175_root('srv2n')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x175_serve(root)
	jd := x175s_seed(local, 3)
	time.sleep(50 * time.millisecond)
	hx, jx := x175_client(url)
	// the session as an older client holds it: no token
	sref := xcl_session(x175_rb(hx)) or { panic('session') }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	s.features = s.features.split(' ').filter(it != x175s_token).join(' ')
	s.mu.unlock()
	r := journal_stdlib_builtin('journal-read', [jx, cx.mk_int(2), cx.mk_string('s1')]) or {
		cx.mk_null()
	}
	assert x175_code(r) == 'cx-err:CXER5029', render_canonical(r)
	a := journal_stdlib_builtin('journal-append', [jx, x175_ev(4), x175_attr('', -1)]) or {
		cx.mk_null()
	}
	assert x175_code(a) == 'cx-err:CXER5029', 'never a second seq 1: ${render_canonical(a)}'
	assert !x175_read(jd, 4).starts_with('[entry')
}

// STEP 2's timing rows (QUAL-1): a served page on the run lane against a file:// page, pages of
// 20 / 200 / 2,000 events, x10 each on one box, the medians (ms) as X175-TIME2. Runs only with
// X175_TIME2=1 (a quiet box).
fn test_served_pages_on_the_run_lane_against_file_pages_175() {
	if os.getenv('X175_TIME2') != '1' {
		return
	}
	dur := if os.getenv('X175_DUR') == '' { 'full' } else { os.getenv('X175_DUR') }
	// X175_READ_OFF=1: every request parsed (the daemon's no-parse reader off), the row's base
	g_sxj_aa_read_off = os.getenv('X175_READ_OFF') == '1'
	defer {
		g_sxj_aa_read_off = false
	}
	root := x175_root('time2')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	_, jx := x175_client(url)
	jl := x175_local(root)
	assert !is_err_value(x175_append_all(jx, x175_page(1, 20), x175_attr(dur, -1)))
	assert !is_err_value(x175_append_all(jl, x175_page(1, 20), x175_attr(dur, -1)))
	mut next := 21
	for size in [20, 200, 2000] {
		mut ts := []f64{}
		mut tl := []f64{}
		c0 := g_sxj_aa_calls
		d0, a0, e0 := g_sxj_aa_dec_ns, g_sxj_aa_app_ns, g_sxj_aa_enc_ns
		b0, x0, k0 := g_xcl_aa_build_ns, g_xcl_aa_x_ns, g_xcl_aa_dec_ns
		p0, q0, r0 := g_sxj_aa_parse_ns, g_sxj_aa_parses, g_sxj_aa_reads
		for _ in 0 .. 10 {
			page := x175_page(next, size)
			next += size
			t0 := time.sys_mono_now()
			a := x175_append_all(jl, page, x175_attr(dur, -1))
			t1 := time.sys_mono_now()
			b := x175_append_all(jx, page, x175_attr(dur, -1))
			t2 := time.sys_mono_now()
			assert !is_err_value(a) && !is_err_value(b), render_canonical(b)
			tl << f64(t1 - t0) / 1e6
			ts << f64(t2 - t1) / 1e6
		}
		ts.sort()
		tl.sort()
		ms := (ts[4] + ts[5]) / 2
		ml := (tl[4] + tl[5]) / 2
		println('X175-TIME2 durability=${dur} page=${size} x10: served median ${ms:.3f} ms (min ${ts[0]:.3f} max ${ts[9]:.3f}); file:// median ${ml:.3f} ms (min ${tl[0]:.3f} max ${tl[9]:.3f}); served - file ${ms - ml:.3f} ms (design row: <= 1)')
		calls := f64(g_sxj_aa_calls - c0) * 1e6
		if calls > 0 {
			println('X175-TIME2-PHASES page=${size} ms a page over ${g_sxj_aa_calls - c0} pages: client build ${f64(g_xcl_aa_build_ns - b0) / calls:.3f}, exchange ${f64(g_xcl_aa_x_ns - x0) / calls:.3f} (daemon decode ${f64(g_sxj_aa_dec_ns - d0) / calls:.3f}, append-all ${f64(g_sxj_aa_app_ns - a0) / calls:.3f}, answer encode ${f64(g_sxj_aa_enc_ns - e0) / calls:.3f}), client decode ${f64(g_xcl_aa_dec_ns - k0) / calls:.3f}; daemon request read ${f64(g_sxj_aa_parse_ns - p0) / calls:.3f} (${g_sxj_aa_parses - q0} parsed, ${g_sxj_aa_reads - r0} read with no parse)')
		}
	}
}

// the journal opened by url, as a cx process's $journal:open does (the session's identity rides
// the open opts); every call a fresh store handle and session
fn x175s_open(url string) cx.Node {
	return x175s_open_lane(url, '')
}

// lane "run": the journal's served pages take the daemon's run lane (opt-in, JUDGE-175 (ii))
fn x175s_open_lane(url string, lane string) cx.Node {
	caps_set_all()
	seed := []u8{len: 32, init: 0x75}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_X175_SEED', seed.hex(), true)
	mut es := [
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X175_SEED')),
	]
	if lane != '' {
		es << sw_kv('lane', cx.mk_string(lane))
	}
	opts := cx.mk_map(es)
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme'), opts]) or {
		cx.mk_null()
	}
}

// the default stream's attribution
fn x175s_attr0() cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
}

// JUDGE-175 step 2 (design-store151x 16:15 ET 12-11; store_remote_umbrella_test.v
// test_xsp_client_journal_over_profile red on 3517e914): a fresh client opens a served journal
// another client wrote on the daemon's run lane, and reads, slices, verifies and appends at
// seq 3 — the open reads the head through journal-head, never the head alias over the object
// wire (CXER5029 on a laned stream). A session without the token keeps 188's refusal.
fn test_a_fresh_client_opens_a_served_journal_another_client_wrote_175() {
	root := x175_root('srv2o')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x175_serve(root)
	time.sleep(50 * time.millisecond)
	// session 1: open with lane "run", two appends on the default stream (the daemon's run lane)
	j1 := x175s_open_lane(url, 'run')
	assert !is_err_value(j1), 'session 1 open: ${render_canonical(j1)}'
	for i in 1 .. 3 {
		a := journal_stdlib_builtin('journal-append', [j1, x175_ev(i), x175s_attr0()]) or {
			cx.mk_null()
		}
		assert render_canonical(a).starts_with('[entry seq=${i} '), render_canonical(a)
	}
	ms := store_for_guard(local) or { panic('store') }
	assert svc_lane_holds(ms, store_handle_of(local) or { -1 }, 'acme', jrn_default_stream), 'the default stream is on the run lane'
	journal_stdlib_builtin('journal-close', [j1]) or { cx.mk_null() }
	// session 2: a fresh open of the same journal, as a second sync:run would open it (lane "run")
	j2 := x175s_open_lane(url, 'run')
	assert !is_err_value(j2), 'a fresh open of a served journal: ${render_canonical(j2)}'
	r1 := x175s_call('journal-read', [j2, cx.mk_int(1)])
	assert r1.starts_with('[entry seq=1 '), r1
	sl := x175s_call('journal-slice', [j2, cx.mk_int(1), cx.mk_int(2)])
	assert sl.contains('seq=1 ') && sl.contains('seq=2 '), sl
	v := x175s_call('journal-verify', [j2])
	assert v.contains('valid=true'), v
	h := x175s_call('journal-head', [j2])
	assert h.starts_with('[entry seq=2 '), h
	a3 := journal_stdlib_builtin('journal-append', [j2, x175_ev(3), x175s_attr0()]) or {
		cx.mk_null()
	}
	assert render_canonical(a3).starts_with('[entry seq=3 '), 'seq 3, never a second seq 1: ${render_canonical(a3)}'
	jd := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert x175s_call('journal-read', [jd, cx.mk_int(3)]) == render_canonical(a3), 'the daemon reads the fresh client\'s seq 3'
	// journal:source of the stream (journal_refused_read_test.v's read): the three entries, through
	// the daemon — never the refused alias read
	src := journal_stdlib_builtin('journal-source', [j2]) or { cx.mk_null() }
	assert !is_err_value(src), 'source: ${render_canonical(src)}'
	assert src.is_element() && src.element().items.len == 3, 'source reads seq 1 to 3: ${render_canonical(src)}'
	assert render_canonical(src) == x175s_call('journal-source', [jd]), 'source equals the daemon handle\'s'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	// a session without the token: attach answers 188's refusal on the laned default stream
	caps_set_all()
	seed := []u8{len: 32, init: 0x75}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string(url), cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X175_SEED')),
	])]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), render_canonical(hx)
	sref := xcl_session(x175_rb(hx)) or { panic('session') }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	s.features = s.features.split(' ').filter(it != x175s_token).join(' ')
	s.mu.unlock()
	jn := journal_stdlib_builtin('journal-attach', [hx, cx.mk_string('acme')]) or { cx.mk_null() }
	assert x175_code(jn) == 'cx-err:CXER5029', 'no token: ${render_canonical(jn)}'
}

// the fold the fresh-client rows run (a pure sum of each page row's v)
const x175d_fold_src = '[?def x175d-sum (\$acc \$e) [+ \$acc \$e//v]]'

// JUDGE-175 step 2 (design-store151x 18:16 ET 12-11, DECIDED (ii)): a client that did not ask for
// the run form keeps main's documents form — after its served append-all pages (the default
// stream and a named one) a fresh client's query, streams, source of the stream set, and the
// named stream's read / head / since / slice answer as the daemon's own handle does (as on store
// main 880dfa4f), never CXER5029. A journal opened with lane "run" takes the run lane.
fn test_a_client_without_lane_run_keeps_the_documents_form_175() {
	root := x175_root('srv2d')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x175_serve(root)
	time.sleep(50 * time.millisecond)
	j1 := x175s_open(url)
	assert !is_err_value(j1), 'open: ${render_canonical(j1)}'
	p1 := x175_append_all(j1, x175_page(1, 20), x175s_attr0())
	assert !is_err_value(p1), render_canonical(p1)
	p2 := x175_append_all(j1, x175_page(21, 20), x175_attr('', -1))
	assert !is_err_value(p2), render_canonical(p2)
	ms := store_for_guard(local) or { panic('store') }
	sid := store_handle_of(local) or { -1 }
	assert !svc_lane_holds(ms, sid, 'acme', jrn_default_stream), 'no lane asked: the documents form'
	assert !svc_lane_holds(ms, sid, 'acme', 's1'), 'no lane asked: the documents form (s1)'
	journal_stdlib_builtin('journal-close', [j1]) or { cx.mk_null() }
	jf := x175s_open(url)
	assert !is_err_value(jf), 'fresh open: ${render_canonical(jf)}'
	jd := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	calls := {
		'query':      ['journal-query', '/delta']
		'streams':    ['journal-streams']
		'source-all': ['journal-source', ':all']
		'read-s1':    ['journal-read', 'i:3', 's1']
		'head-s1':    ['journal-head', 's1']
		'since-s1':   ['journal-since', 'i:0', 's1']
		'slice-s1':   ['journal-slice', 'i:1', 'i:5', 's1']
		'source-s1':  ['journal-source', 's1']
	}
	for label, c in calls {
		mut fa := [jf]
		mut da := [jd]
		for a in c[1..] {
			v := if a.starts_with('i:') { cx.mk_int(a[2..].i64()) } else { cx.mk_string(a) }
			fa << v
			da << v
		}
		rf := x175s_call(c[0], fa)
		rd := x175s_call(c[0], da)
		assert !rf.contains('CXER5029'), '${label}: a client that did not ask for the run form answers as main: ${rf}'
		assert rf == rd, '${label}: fresh client ${rf} vs the daemon handle ${rd}'
	}
	// JUDGE design-store151y 20:23 (1): the rest of the 18:16 list — fold, fold-slice, replay,
	// seq-at, subscribe (its first event) and since with wait-ms — on the default stream and on
	// s1: the open path changed for every client (jrn_open through journal-head), so each verb
	// answers as the daemon handle does, never CXER5029
	mut env := code.new_env()
	prog := cx.parse_program(x175d_fold_src) or { panic('parse: ${err}') }
	code.eval(prog.body, mut env) or { panic('reg: ${err}') }
	fv := code.mk_closure_sentinel('x175d-sum')
	zero := cx.mk_int(i64(0))
	s1 := cx.mk_string('s1')
	s1o := cx.mk_map([cx.mk_entry('stream', s1)])
	far := cx.mk_string('2999-01-01T00:00:00Z')
	w5 := cx.mk_map([cx.mk_entry('wait-ms', cx.mk_string('5'))])
	ecalls := {
		'fold':             ['journal-fold', 'fv', 'zero']
		'fold-s1':          ['journal-fold', 'fv', 'zero', 's1']
		'fold-slice':       ['journal-fold-slice', 'fv', 'zero', 'i:1', 'i:5']
		'fold-slice-s1':    ['journal-fold-slice', 'fv', 'zero', 'i:1', 'i:5', 's1']
		'replay':           ['journal-replay', 'fv', 'zero']
		'replay-s1':        ['journal-replay', 'fv', 'zero', 's1o']
		'seq-at':           ['journal-seq-at', 'far']
		'seq-at-s1':        ['journal-seq-at', 'far', 's1o']
		'since-wait':       ['journal-since', 'i:0', ':default', 'w5']
		'since-wait-s1':    ['journal-since', 'i:0', 's1', 'w5']
		'subscribe':        ['journal-subscribe', 'from0']
		'subscribe-s1':     ['journal-subscribe', 'from0s1']
	}
	for label, c in ecalls {
		mut fa := [jf]
		mut da := [jd]
		for a in c[1..] {
			v := match a {
				'fv' { fv }
				'zero' { zero }
				's1o' { s1o }
				'far' { far }
				'w5' { w5 }
				'from0' { cx.mk_map([cx.mk_entry('from', cx.mk_string('0'))]) }
				'from0s1' { cx.mk_map([cx.mk_entry('from', cx.mk_string('0')), cx.mk_entry('stream', s1)]) }
				else { if a.starts_with('i:') { cx.mk_int(a[2..].i64()) } else { cx.mk_string(a) } }
			}
			fa << v
			da << v
		}
		mut rf := ''
		mut rd := ''
		if c[0] == 'journal-subscribe' {
			// the first event each subscription receives
			sf := journal_stdlib_builtin_env(c[0], fa, mut env) or { cx.mk_null() }
			sd := journal_stdlib_builtin_env(c[0], da, mut env) or { cx.mk_null() }
			assert !is_err_value(sf), '${label}: ${render_canonical(sf)}'
			assert !is_err_value(sd), '${label}: ${render_canonical(sd)}'
			rf = render_canonical(jrn_sub_receive(sf, 0, 2000, mut env))
			rd = render_canonical(jrn_sub_receive(sd, 0, 2000, mut env))
			assert rd.contains('seq="1"') || rd.contains('seq=1'), '${label}: the daemon handle\'s first event is seq 1: ${rd}'
		} else if c[0] in ['journal-since', 'journal-seq-at'] {
			rf = x175s_call(c[0], fa)
			rd = x175s_call(c[0], da)
		} else {
			rf = render_canonical(journal_stdlib_builtin_env(c[0], fa, mut env) or { cx.mk_null() })
			rd = render_canonical(journal_stdlib_builtin_env(c[0], da, mut env) or { cx.mk_null() })
		}
		assert !rf.contains('CXER5029'), '${label}: a client that did not ask for the run form answers as main: ${rf}'
		assert !rd.contains('cx-err') && rd != 'null', '${label}: the daemon handle answers a value, so equality proves something: ${rd}'
		assert rf == rd, '${label}: fresh client ${rf} vs the daemon handle ${rd}'
	}
	// lane "run": the pages take the run lane
	jr := x175s_open_lane(url, 'run')
	assert !is_err_value(jr), 'open lane run: ${render_canonical(jr)}'
	p3 := x175_append_all(jr, x175_page(41, 5), cx.mk_map([cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')), cx.mk_entry('stream', cx.mk_string('s2'))]))
	assert !is_err_value(p3), render_canonical(p3)
	assert svc_lane_holds(ms, sid, 'acme', 's2'), 'lane run: the run lane'
}

// pc75-p5a 22:14 12-11 / JUDGED design-store151y 22:16: each routed verb at the arity
// stdlib/journal.cx calls it with (stream "" and opts {} by default) on a journal attached with
// lane "run" goes to the daemon and answers as the daemon's own handle does — never the object
// wire's CXER5029 on the laned stream. slice's at-seq refusal is the local one; since's wait-ms
// is honoured (an entry at once, else empty after the wait), never CXER5029.
fn x175a_map(k string, v int) cx.Node {
	return cx.mk_map([cx.mk_entry(k, cx.mk_int(v))])
}

fn test_since_with_the_stdlib_opts_map_routes_on_the_run_lane_175() {
	root := x175_root('srv-since4')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x175_serve(root)
	jd := x175s_seed(local, 3)
	time.sleep(50 * time.millisecond)
	_, jx := x175_client(url)
	s1 := cx.mk_string('s1')
	none_s := cx.mk_string('')
	o := cx.mk_empty_map()
	rows := {
		'read-s1':     ['journal-read', 'i:2', 's1']
		'slice-s1':    ['journal-slice', 'i:1', 'i:3', 's1', 'o']
		'since-s1':    ['journal-since', 'i:1', 's1', 'o']
		'since-2-s1':  ['journal-since', 'i:2', 's1', 'o']
		'source-s1':   ['journal-source', 's1']
		'head-s1':     ['journal-head', 's1']
		'head-fresh':  ['journal-head-fresh', 's1']
		'read-dflt':   ['journal-read', 'i:1', '']
		'since-dflt':  ['journal-since', 'i:1', '', 'o']
		'slice-dflt':  ['journal-slice', 'i:1', 'i:3', '', 'o']
		'head-dflt':   ['journal-head', '']
		'slice-atseq': ['journal-slice', 'i:1', 'i:3', 's1', 'at']
	}
	for label, c in rows {
		mut ax := [jx]
		mut ad := [jd]
		for a in c[1..] {
			n := if a.starts_with('i:') {
				cx.mk_int(a[2..].int())
			} else if a == 'o' {
				o
			} else if a == 'at' {
				x175a_map('at-seq', 1)
			} else if a == 's1' {
				s1
			} else {
				none_s
			}
			ax << n
			ad << n
		}
		before := stdatomic.load_u64(&g_xcl_served_calls)
		got := x175s_call(c[0], ax)
		want := x175s_call(c[0], ad)
		assert !got.contains('CXER5029'), '${label}: the stdlib arity on the run lane: ${got}'
		assert got == want, '${label}: served ${got} vs the daemon handle ${want}'
		assert stdatomic.load_u64(&g_xcl_served_calls) > before, '${label}: went to the daemon'
	}
	vv := x175s_call('journal-verify', [jx, cx.mk_map([cx.mk_entry('stream', s1)])])
	assert vv == x175s_verify(jd), vv
	// since wait-ms on the run lane: an entry there answers at once; past the head, empty after the wait
	w := x175a_map('wait-ms', 40)
	got := x175s_call('journal-since', [jx, cx.mk_int(1), s1, w])
	assert got == x175s_call('journal-since', [jd, cx.mk_int(1), s1]), got
	t0 := time.now()
	past := journal_stdlib_builtin('journal-since', [jx, cx.mk_int(99), s1, w]) or { cx.mk_null() }
	el := time.since(t0)
	assert !render_canonical(past).contains('CXER5029'), render_canonical(past)
	assert render_canonical(past) == render_canonical(jrn_empty()), render_canonical(past)
	assert el >= 35 * time.millisecond, 'waited ${el}'
	bad := x175s_call('journal-since', [jx, cx.mk_int(1), s1, x175a_map('wait-ms', 0)])
	assert bad.contains('wait-ms'), bad
}

// https://github.com/cx-home/cx-platform-store/issues/175 lever (P) (JUDGED design-store151z 00:27 ET
// 12-12): a run's pages on a served run-lane journal go PIPELINED — `{pipeline: true}` sends page
// k and then collects page k-1's answer, so the daemon appends page k-1 while the client builds
// page k; an empty batch with the opt collects every answer still on the wire. Rows:
//  1. three pipelined pages + the drain land byte-equal to the same pages sent one at a time on a
//     second daemon (each entry read back), and pages 2 and 3 left with page 1 / 2 unanswered;
//  2. a page the daemon refuses (expect-pos) answers the same one err as the one-at-a-time twin
//     (at the next call or the drain), and both journals hold the same head after page 3;
//  3. a journal without lane "run" ignores the opt: one page at a time, nothing pipelined.
fn x175p_opt() cx.Node {
	return cx.mk_map([cx.mk_entry('pipeline', cx.mk_bool(true))])
}

fn x175p_append(j cx.Node, page cx.Node, at cx.Node) cx.Node {
	return journal_stdlib_builtin('journal-append-all', [j, page, at, x175p_opt()]) or {
		cx.mk_null()
	}
}

fn x175p_head(j cx.Node) string {
	r := journal_stdlib_builtin('journal-head', [j, cx.mk_string('s1')]) or { cx.mk_null() }
	return render_canonical(r)
}

fn test_pipelined_pages_land_byte_equal_to_pages_sent_one_at_a_time_175() {
	root := x175_root('pipe1')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(os.join_path(root, 'p'))
	url2, _ := x175_serve(os.join_path(root, 'q'))
	time.sleep(50 * time.millisecond)
	_, jp := x175_client(url)
	_, jq := x175_client(url2)
	at := x175_attr('full', -1)
	p0 := g_xcl_aa_pipelined
	for k in 0 .. 3 {
		page := x175_page(1 + 50 * k, 50)
		a := x175p_append(jp, page, at)
		assert !is_err_value(a), 'pipelined page ${k + 1}: ${render_canonical(a)}'
		b := x175_append_all(jq, page, at)
		assert !is_err_value(b), 'one-at-a-time page ${k + 1}: ${render_canonical(b)}'
	}
	d := x175p_append(jp, jrn_seq([]cx.Node{}), at)
	assert !is_err_value(d), 'the drain: ${render_canonical(d)}'
	assert g_xcl_aa_pipelined - p0 == 2, 'cx-platform-store#175 (P): pages 2 and 3 go while the page before them is unanswered (pipeline: true on a served run-lane journal); ${g_xcl_aa_pipelined - p0} did'
	for seq in [1, 50, 51, 100, 101, 150] {
		assert x175_read(jp, seq) == x175_read(jq, seq), 'seq ${seq}: pipelined ${x175_read(jp, seq)} vs one at a time ${x175_read(jq, seq)}'
	}
	assert x175p_head(jp) == x175p_head(jq), 'heads: ${x175p_head(jp)} vs ${x175p_head(jq)}'
}

fn test_a_refused_pipelined_page_answers_the_same_err_as_one_at_a_time_175() {
	root := x175_root('pipe2')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(os.join_path(root, 'p'))
	url2, _ := x175_serve(os.join_path(root, 'q'))
	time.sleep(50 * time.millisecond)
	_, jp := x175_client(url)
	_, jq := x175_client(url2)
	mut ep := []string{}
	mut eq := []string{}
	p0 := g_xcl_aa_pipelined
	for k in 0 .. 3 {
		// page 2 expects position 7: the daemon refuses it (the stream is at 50)
		at := x175_attr('full', if k == 1 { 7 } else { -1 })
		page := x175_page(1 + 50 * k, 50)
		a := x175p_append(jp, page, at)
		if is_err_value(a) {
			ep << x175_code(a)
		}
		b := x175_append_all(jq, page, at)
		if is_err_value(b) {
			eq << x175_code(b)
		}
	}
	d := x175p_append(jp, jrn_seq([]cx.Node{}), x175_attr('full', -1))
	if is_err_value(d) {
		ep << x175_code(d)
	}
	assert eq.len == 1, 'the one-at-a-time twin refuses page 2 alone: ${eq}'
	assert ep == eq, 'cx-platform-store#175 (P): the pipelined run answers the same errs ${eq}, read ${ep}'
	assert g_xcl_aa_pipelined - p0 == 2, 'pages 2 and 3 pipelined: ${g_xcl_aa_pipelined - p0}'
	assert x175p_head(jp) == x175p_head(jq), 'heads: ${x175p_head(jp)} vs ${x175p_head(jq)}'
}

fn test_a_journal_without_lane_run_ignores_pipeline_175() {
	root := x175_root('pipe3')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x175_serve(root)
	time.sleep(50 * time.millisecond)
	j := x175s_open(url)
	assert !is_err_value(j), render_canonical(j)
	p0 := g_xcl_aa_pipelined
	for k in 0 .. 3 {
		a := x175p_append(j, x175_page(1 + 20 * k, 20), x175_attr('full', -1))
		assert !is_err_value(a), render_canonical(a)
	}
	d := x175p_append(j, jrn_seq([]cx.Node{}), x175_attr('full', -1))
	assert !is_err_value(d), render_canonical(d)
	assert g_xcl_aa_pipelined == p0, 'a journal without lane "run" sends one page at a time'
	assert x175_read(j, 60) != render_canonical(cx.mk_null()), 'every page landed'
}
