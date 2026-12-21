module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/195: a `since` with wait-ms on a served
// journal opened with lane "run" asked the daemon again every 2 ms until an entry arrived or the
// wait ended — ~15,000 requests for an idle 30 s wait. BAR: an idle wait sends at most 100
// daemon requests per 30 s (counted on the client: g_xcl_served_calls), and an append made
// mid-wait is answered within 60 ms of the append. Rows:
//  1. an idle since wait-ms W (3,000 here; X195_WAIT_MS for the bar read) answers empty after W
//     and asks the daemon at most W / 300 times (100 per 30 s); X195_BAR=1 runs three such waits
//     back to back (the bar read: X195_WAIT_MS=10000, 30 s, at most 100 requests in total);
//  2. an append through a second session mid-wait is answered within 60 ms of the append;
//  3. an append on the daemon's own handle mid-wait is answered within 60 ms as well.
// X195_OUT=<file>: each row appends its numbers there (a passing test's stdout is not shown).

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

fn x195_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn x195_never() bool {
	return false
}

fn x195_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_x195_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn x195_serve(root string) (string, cx.Node) {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := x195_free_port()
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
	spawn store_xsp_accept_loop(mut srv, listener, x195_never)
	return 'cx-store+xsp://127.0.0.1:${port}/', local
}

fn x195_client(url string) (cx.Node, cx.Node) {
	caps_set_all()
	seed := []u8{len: 32, init: 0x95}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_X195_SEED', seed.hex(), true)
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X195_SEED')),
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

fn x195_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [v ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn x195_attr() cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('s1'))])
}

// the served mount's own journal, three entries on the run lane before any client attaches
fn x195_seed(local cx.Node) cx.Node {
	jd := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert !is_err_value(jd), render_canonical(jd)
	for i in 1 .. 4 {
		r := journal_stdlib_builtin('journal-append', [jd, x195_ev(i), x195_attr()]) or {
			cx.mk_null()
		}
		assert !is_err_value(r), render_canonical(r)
	}
	return jd
}

fn x195_wait_ms() int {
	w := os.getenv('X195_WAIT_MS').int()
	return if w > 0 { w } else { 3000 }
}

fn x195_note(line string) {
	out := os.getenv('X195_OUT')
	if out == '' {
		return
	}
	mut f := os.open_append(out) or { return }
	f.writeln(line) or {}
	f.close()
}

struct X195Got {
	text string
	at   i64 // sys_mono_now when the since answered
}

fn x195_since(jx cx.Node, from int, wait int) X195Got {
	r := journal_stdlib_builtin('journal-since', [jx, cx.mk_int(from), cx.mk_string('s1'), cx.mk_map([
		cx.mk_entry('wait-ms', cx.mk_int(wait)),
	])]) or { cx.mk_null() }
	return X195Got{
		text: render_canonical(r)
		at:   i64(time.sys_mono_now())
	}
}

fn test_an_idle_since_wait_asks_the_daemon_at_most_once_per_300_ms_195() {
	root := x195_root('idle')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x195_serve(root)
	x195_seed(local)
	time.sleep(50 * time.millisecond)
	_, jx := x195_client(url)
	wait := x195_wait_ms()
	// X195_BAR=1: the bar read (RULING design-store151z 00:04 ET 12-12 (a)) — three idle waits back
	// to back (wait-ms 10000 each: 30 s, at most 100 daemon requests in total)
	n := if os.getenv('X195_BAR') == '1' { 3 } else { 1 }
	before := stdatomic.load_u64(&g_xcl_served_calls)
	t0 := time.sys_mono_now()
	for _ in 0 .. n {
		got := x195_since(jx, 4, wait)
		assert got.text == render_canonical(jrn_empty()), got.text
	}
	el := i64(time.sys_mono_now() - t0) / 1_000_000
	asks := stdatomic.load_u64(&g_xcl_served_calls) - before
	bar := n * wait / 300
	x195_note('X195-IDLE ${n} x wait-ms ${wait}: ${asks} daemon requests in ${el} ms (bar ${bar}: 100 per 30 s)')
	assert el >= n * (wait - 5), 'answered after ${el} ms of ${n} x ${wait} ms waits'
	assert asks >= u64(n), 'each wait went to the daemon'
	assert asks <= u64(bar), '${n} idle waits of wait-ms ${wait} sent ${asks} daemon requests (bar ${bar})'
	assert stdatomic.load_u64(&g_sxj_parked) == 0, 'every parked since left the daemon'
}

fn test_an_append_through_a_second_session_mid_wait_answers_within_60_ms_195() {
	root := x195_root('mid2')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x195_serve(root)
	x195_seed(local)
	time.sleep(50 * time.millisecond)
	ha, ja := x195_client(url)
	hb, jb := x195_client(url)
	ra := store_for_guard(ha) or { panic('store') }
	rb := store_for_guard(hb) or { panic('store') }
	assert voidptr(ra.remote) != voidptr(rb.remote), 'two sessions'
	for round in 0 .. 3 {
		from := 4 + round
		th := spawn x195_since(ja, from, 3000)
		time.sleep(700 * time.millisecond)
		a := journal_stdlib_builtin('journal-append', [jb, x195_ev(from), x195_attr()]) or {
			cx.mk_null()
		}
		t_app := i64(time.sys_mono_now())
		assert !is_err_value(a), render_canonical(a)
		got := th.wait()
		lat := (got.at - t_app) / 1_000_000
		x195_note('X195-MID second session round ${round}: answered ${lat} ms after the append (bar 60)')
		assert got.text.contains('seq=${from} '), got.text
		assert lat <= 60, 'the since answered ${lat} ms after the append (bar 60)'
	}
}

fn test_an_append_on_the_daemons_own_handle_mid_wait_answers_within_60_ms_195() {
	root := x195_root('midd')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x195_serve(root)
	jd := x195_seed(local)
	time.sleep(50 * time.millisecond)
	_, jx := x195_client(url)
	th := spawn x195_since(jx, 4, 3000)
	time.sleep(700 * time.millisecond)
	a := journal_stdlib_builtin('journal-append', [jd, x195_ev(4), x195_attr()]) or {
		cx.mk_null()
	}
	t_app := i64(time.sys_mono_now())
	assert !is_err_value(a), render_canonical(a)
	got := th.wait()
	lat := (got.at - t_app) / 1_000_000
	x195_note('X195-MID daemon handle: answered ${lat} ms after the append (bar 60)')
	assert got.text.contains('seq=4 '), got.text
	assert lat <= 60, 'the since answered ${lat} ms after the append (bar 60)'
	assert stdatomic.load_u64(&g_sxj_parked) == 0, 'every parked since left the daemon'
}
