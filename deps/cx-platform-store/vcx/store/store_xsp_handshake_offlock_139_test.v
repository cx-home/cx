module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os
import time

// cx-platform-store#139 (DESIGN-139b cause A): the bar read's run 3 (box-2, test-vcx-suite at
// load1 >= 15) failed store_remote_umbrella_test's slow client 5 with 'xsp attach: no M2'; on
// box-d3 an umbrella run failed 'xsp attach: no M4'. A fresh attach took the daemon's srv.mu
// four times before the client saw M4 — the accept loop's registration (before the reader is
// spawned, so M1 sat unread), the hello's config read, the hello turn, the prove turn — and each
// waited behind the slow clients' 4,000-document docs-put turns, which hold srv.mu whole. The
// client waits for each handshake reply xsp_handshake_turn_reads x xsp_handshake_budget_ms
// (2 x 5,000 ms = 10 s, RULED 1317-h): under suite load the waits summed past it. The
// daemon now answers M2 and M4 off srv.mu; the session's first locked turn (its [session] read,
// its verbs) waits for the lock like any turn, on the reply budget.
//
// The daemon here runs in this process so the test can hold srv.mu itself: a turn that holds the
// lock hs139_hold_ms while a client opens and puts. Before the fix the open's attach gives up at
// 10 s (the open does not surface it) and the put's own attach gives up at 20 s: 'xsp attach: no
// M2', with no load at all. A 6,000 ms hold, and a 12,000 ms one (the put redialed after the
// open's 10 s and met the hold's end), read green on the base.

const hs139_hold_ms = 22000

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

struct Hs139Daemon {
mut:
	srv  &StoreXspServer = unsafe { nil }
	port int
	tmp  string
	cdid string
}

fn hs139_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn hs139_never() bool {
	return false
}

// hs139_daemon is a store-serve XSP listener in this process (run_store_xsp_serve_loop's shape:
// the server state, its sweeper and its accept loop) over one local store mounted as 'main', and
// a client principal whose seed is in CX_HS139_CSEED
fn hs139_daemon(tag string) !Hs139Daemon {
	caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-hs139-${os.getpid()}-${tag}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp)!
	local := store_stdlib_builtin_inner('store-open', [
		cx.mk_string('file://${tmp}/store'),
	]) or { return error('store-open: none') }
	if is_err_value(local) {
		return error('store-open: ${render_canonical(local)}')
	}
	host := svc_mint_xsp_principal()!
	client := svc_mint_xsp_principal()!
	os.setenv('CX_HS139_CSEED', client.seed_hex, true)
	port := hs139_free_port()
	if port == 0 {
		return error('no free port')
	}
	listener := svc_listen('tcp://127.0.0.1:${port}')
	if svc_is_err(listener) {
		return error('listen: ${svc_err_text(listener)}')
	}
	cfg := XspConfig{
		enabled:       true
		addr:          '127.0.0.1:${port}'
		identity_did:  host.did
		identity_seed: hex.decode(host.seed_hex)!
	}
	ctx := ServeContext{
		mounts:   {
			'main': local
		}
		xsp_addr: cfg.addr
		xsp_did:  host.did
		xsp_cfg:  cfg
	}
	mut srv := new_store_xsp_server(cfg, ctx)
	spawn store_xsp_liveness_sweeper(mut srv)
	spawn store_xsp_accept_loop(mut srv, listener, hs139_never)
	return Hs139Daemon{
		srv:  srv
		port: port
		tmp:  tmp
		cdid: client.did
	}
}

struct Hs139Put {
	answer   string
	open_ms  i64
	total_ms i64
}

// hs139_open_put opens a cx-store+xsp:// handle on the daemon (the attach: M1..M4, then its
// [session] read) and puts one document
fn hs139_open_put(port int, cdid string, k int) Hs139Put {
	t0 := time.now()
	opts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_HS139_CSEED')),
	])
	h := store_stdlib_builtin_inner('store-open-opts', [
		cx.mk_string('cx-store+xsp://127.0.0.1:${port}/main'),
		opts,
	]) or { return Hs139Put{
		answer: 'open: none'
	} }
	open_ms := time.since(t0).milliseconds()
	if is_err_value(h) {
		return Hs139Put{
			answer:  'open: ${render_canonical(h)}'
			open_ms: open_ms
		}
	}
	doc := (cx.parse('[doc id=hs139-${k} [n ${k}]]') or { panic('parse') }).elements[0]
	got := store_stdlib_builtin_inner('store-put-docs', [h, store_seq([doc])]) or {
		cx.mk_string('none')
	}
	store_stdlib_builtin_inner('store-close', [h]) or {}
	return Hs139Put{
		answer:   if is_err_value(got) { 'put: ${render_canonical(got)}' } else { '' }
		open_ms:  open_ms
		total_ms: time.since(t0).milliseconds()
	}
}

// the row the bar read's run 3 reds on, without load: a turn holds srv.mu past the 10 s a
// handshake reply may take while a client attaches — the attach must complete (M2 and M4 answered off the lock), and
// its put answers once the turn ends
fn test_an_attach_behind_a_turn_that_holds_the_lock_past_the_handshake_budget_completes() {
	mut d := hs139_daemon('hold')!
	defer {
		os.rmdir_all(d.tmp) or {}
	}
	// a first client attaches and puts with the lock free: the daemon is up
	first := hs139_open_put(d.port, d.cdid, 0)
	assert first.answer == '', 'the daemon serves an attach with the lock free: ${first.answer}'
	for k in 1 .. 3 {
		d.srv.mu.lock() // a long turn: 4,000-document docs-put turns hold srv.mu whole
		th := spawn hs139_open_put(d.port, d.cdid, k)
		time.sleep(hs139_hold_ms * time.millisecond)
		d.srv.mu.unlock()
		r := th.wait()
		eprintln('handshake offlock 139: attach ${k} behind a ${hs139_hold_ms} ms hold: open ${r.open_ms} ms, open + put ${r.total_ms} ms, answer "${r.answer}"')
		assert r.answer == '', 'attach ${k} behind a turn that holds srv.mu ${hs139_hold_ms} ms (past the 10 s a handshake reply may take): ${r.answer}'
		assert r.total_ms >= hs139_hold_ms - 500, 'the put waits for the turn (${r.total_ms} ms): it is a locked turn like any verb'
	}
}

// a connection that hangs up mid-handshake (after M1, before M3) is torn down by its reader and
// leaves no entry in srv.conns, whether or not the lock was held when it left
fn test_connections_dropped_mid_handshake_leave_no_connection() {
	mut d := hs139_daemon('drop')!
	defer {
		os.rmdir_all(d.tmp) or {}
	}
	for _ in 0 .. 50 {
		mut c := net.dial_tcp('127.0.0.1:${d.port}') or { panic('dial: ${err}') }
		c.close() or {}
	}
	time.sleep(1000 * time.millisecond)
	d.srv.mu.lock()
	n := d.srv.conns.len
	d.srv.mu.unlock()
	assert n == 0, '${n} connection(s) left in srv.conns after 50 peers hung up before their attach'
	r := hs139_open_put(d.port, d.cdid, 20)
	assert r.answer == '', 'the daemon still attaches after them: ${r.answer}'
}
