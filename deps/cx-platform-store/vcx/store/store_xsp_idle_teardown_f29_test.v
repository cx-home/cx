module store

import code { caps_set_all, did_key_from_seed, is_err_value, net_handle_id, net_mut_handle, render_canonical, ring2_registry_seal }
import cx
import cxnet
import net
import net.http
import os
import sync
import sync.stdatomic
import testenv
import time

// cx-platform-fabric#29 S1 (DESIGN-29, design-fabric29a / design-fabric29c): a cx-store+xsp://
// session idle past the heartbeat's span (xcl_beat_span_ms, 60 s) stayed connected when its
// heartbeat ended. The daemon, hearing no more pings, hung it up a liveness window later; the
// client's descriptor then read CLOSE_WAIT, and 60 s after that CLOSED (macOS), until the
// session's next use — a placed fabric daemon's drains case read that descriptor as a socket the
// daemon never closed. The heartbeat now tears the session down where it ends for the span,
// except while a pipelined page is still owed an answer.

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

// it29_stub_session is a client session connected to a listener that accepts and holds the
// connection open (`hold_ms`), reading what comes
fn it29_stub_peer(mut l net.TcpListener, hold_ms int) {
	mut c := l.accept() or { return }
	c.set_read_timeout(hold_ms * time.millisecond)
	mut buf := []u8{len: 4096}
	t0 := time.now()
	for time.since(t0).milliseconds() < hold_ms {
		c.read(mut buf) or { break }
	}
	c.close() or {}
}

fn it29_stub_session(port int) &XspClientSession {
	caps_set_all()
	conn := cxnet.net_dial_impl('net-dial-tcp', [cx.mk_string('tcp://127.0.0.1:${port}'),
		cx.mk_map([cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_idle_tick_ms)))])])
	assert !is_err_value(conn), 'stub dial: ${render_canonical(conn)}'
	net_id := net_handle_id(conn) or { panic('stub dial: no handle id') }
	mut h := net_mut_handle(conn) or { panic('stub dial: no handle') }
	h.read_deadline_ms = xsp_idle_tick_ms
	return &XspClientSession{
		mu:          sync.new_mutex()
		host:        '127.0.0.1'
		port:        port
		connected:   true
		net_id:      net_id
		handle:      h
		liveness_ms: 300
	}
}

// it29_beat_past_span runs one heartbeat pass on a stub session whose last answer is past the
// span, with `pipe` pipelined pages unanswered: (connected after, pipe errs after)
fn it29_beat_past_span(pipe int) (bool, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	th := spawn it29_stub_peer(mut l, 1500)
	mut s := it29_stub_session(port)
	s.beat_span_ms = 1000
	s.last_used = time.now().unix_milli() - 2000
	for i in 0 .. pipe {
		s.pipe << i64(500 + i)
	}
	s.beating = true
	stdatomic.add_u64(&xcl_beats.live, 1)
	xcl_heartbeat(mut s) // returns at once: the span is past
	connected := s.connected
	errs := s.pipe_errs.len
	assert !s.beating, 'the heartbeat pass past the span did not end the heartbeat'
	s.mu.lock()
	xcl_teardown_locked(mut s)
	s.mu.unlock()
	th.wait()
	l.close() or {}
	return connected, errs
}

fn test_the_heartbeat_ending_for_the_span_tears_the_session_down() {
	connected, errs := it29_beat_past_span(0)
	assert !connected, 'a session idle past the heartbeat span is still connected after its heartbeat ended (want torn down: its daemon hangs it up a window later and the descriptor sits CLOSE_WAIT, then CLOSED)'
	assert errs == 0, '${errs} pipelined errs on a session with no pipelined page'
}

fn test_a_session_owed_a_pipelined_answer_is_left_connected() {
	connected, errs := it29_beat_past_span(2)
	assert connected, 'a session with 2 pipelined pages unanswered was torn down by the heartbeat (want left connected, as before: the run reads those answers)'
	assert errs == 0, 'the heartbeat lost ${errs} pipelined page(s)'
}

// ── end to end: a daemon with a 300 ms window, the client's descriptors read by lsof ──

fn it29_free_ports() (int, int) {
	mut a := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0, 0 }
	mut b := net.listen_tcp(.ip, '127.0.0.1:0') or {
		a.close() or {}
		return 0, 0
	}
	pa := int(a.addr() or { return 0, 0 }.port() or { return 0, 0 })
	pb := int(b.addr() or { return 0, 0 }.port() or { return 0, 0 })
	a.close() or {}
	b.close() or {}
	return pa, pb
}

// it29_boot starts a store daemon with a `window_ms` liveness window: (xsp port, did, tmp, process)
fn it29_boot(window_ms int) (int, string, string, &os.Process) {
	cxbin := testenv.cx_bin()
	tmp := os.join_path(os.temp_dir(), 'cx-it29-${os.getpid()}-${window_ms}')
	sseed := []u8{len: 32, init: 0x76}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_IT29_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x75}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_IT29_CSEED', cseed.hex(), true)
	mut last_log := ''
	for attempt in 1 .. 6 {
		cport, xport := it29_free_ports()
		assert cport != 0 && xport != 0
		os.rmdir_all(tmp) or {}
		os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
		cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_IT29_SEED"]
    [policy mode=floor floor="guest"]
    [limits liveness-ms=${window_ms}]]]'
		cfg_path := os.join_path(tmp, 'svc.cx')
		os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
		log_path := os.join_path(tmp, 'daemon.log')
		mut proc := os.new_process('/bin/sh')
		proc.set_args(['-c',
			'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${xport} --allow-env >"${log_path}" 2>&1'])
		proc.set_redirect_stdio()
		proc.run()
		mut up := false
		mut in_use := false
		for _ in 0 .. 150 {
			time.sleep(100 * time.millisecond)
			if (os.read_file(log_path) or { '' }).contains('ADDR_IN_USE') {
				in_use = true
				break
			}
			r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
			if r0.status_code == 200 && r0.body.contains('[accepting true]') {
				up = true
				break
			}
		}
		last_log = os.read_file(log_path) or { '' }
		if up {
			caps_set_all()
			return xport, cdid, tmp, proc
		}
		proc.signal_kill()
		proc.wait()
		proc.close()
		if !in_use {
			break
		}
		eprintln('idle teardown f29: boot ${attempt} could not bind (ADDR_IN_USE), booting again')
	}
	assert false, 'the store daemon never came up: ${last_log}'
	panic('unreachable')
}

// it29_lsof is lsof's path, '' when the box has none
fn it29_lsof() string {
	for p in ['/usr/sbin/lsof', '/usr/bin/lsof', '/bin/lsof'] {
		if os.exists(p) {
			return p
		}
	}
	return ''
}

// it29_sockets_to is the TCP states of this process's descriptors connected to 127.0.0.1:`port`
// (one entry a descriptor: ESTABLISHED, CLOSE_WAIT, CLOSED, …)
fn it29_sockets_to(lsof string, port int) []string {
	r := os.execute('${lsof} -nP -a -p ${os.getpid()} -iTCP@127.0.0.1:${port}')
	mut st := []string{}
	for line in r.output.split_into_lines() {
		if !line.contains('->127.0.0.1:${port}') {
			continue
		}
		i := line.last_index('(') or { -1 }
		st << if i >= 0 { line[i + 1..].trim_right(')') } else { '?' }
	}
	return st
}

fn it29_put10(hx cx.Node, row string) string {
	mut docs := []cx.Node{}
	for i in 0 .. 10 {
		docs << (cx.parse('[doc id=${row}-${i} [n ${i}]]') or { return 'parse' }).elements[0]
	}
	got := store_stdlib_builtin_inner('store-put-docs', [hx, store_seq(docs)]) or {
		return 'put-docs: ${err}'
	}
	if is_err_value(got) {
		return render_canonical(got)
	}
	if store_seq_items(got).len != 10 {
		return 'put-docs answered ${render_canonical(got)}'
	}
	return ''
}

// five rounds: open a handle, put 10 (the session's last answer), shorten its span to 1,500 ms,
// wait for its heartbeat to end, then sample this process's sockets to the daemon for 2 s (past
// the daemon's 300 ms window and its sweep): want the session not connected, 0 sockets to the
// daemon, 0 samples in CLOSE_WAIT or CLOSED; then put 10 again (the next use dials and answers)
fn test_a_session_idle_past_the_span_leaves_no_descriptor() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle teardown f29: SKIP — no cx binary')
		return
	}
	lsof := it29_lsof()
	xport, cdid, tmp, mut proc := it29_boot(300)
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_IT29_CSEED')),
	])
	mut reds := []string{}
	for round in 1 .. 6 {
		hx := store_stdlib_builtin_inner('store-open-opts', [
			cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/main'),
			idopts,
		]) or { panic('open: ${err}') }
		assert !is_err_value(hx), 'open: ${render_canonical(hx)}'
		ms, _, ok := store_get_open(hx)
		assert ok && ms.remote != unsafe { nil } && ms.remote.xsp != unsafe { nil }, 'round ${round}: no xsp session behind the handle'
		mut s := unsafe { &XspClientSession(ms.remote.xsp) }
		r0 := it29_put10(hx, 'a${round}')
		assert r0 == '', 'round ${round}: the first put answered ${r0}'
		s.mu.lock()
		s.beat_span_ms = 1500
		s.mu.unlock()
		t0 := time.now()
		for s.beating && time.since(t0).milliseconds() < 8000 {
			time.sleep(100 * time.millisecond)
		}
		ended := time.since(t0).milliseconds()
		s.mu.lock()
		connected := s.connected
		s.mu.unlock()
		mut states := map[string]int{}
		mut most := 0
		if lsof != '' {
			for _ in 0 .. 8 {
				st := it29_sockets_to(lsof, xport)
				if st.len > most {
					most = st.len
				}
				for x in st {
					states[x]++
				}
				time.sleep(250 * time.millisecond)
			}
		}
		bad := states['CLOSE_WAIT'] + states['CLOSED']
		line := 'round ${round}: heartbeat ended ${ended} ms after the span was set; connected ${connected}; ${most} socket(s) to the daemon at most; samples ${states}'
		eprintln('idle teardown f29: ${line}')
		r1 := it29_put10(hx, 'b${round}')
		if connected || most != 0 || bad != 0 || r1 != '' {
			reds << '${line}; the next put: ${if r1 == '' { 'answered 10' } else { r1 }}'
		}
		store_stdlib_builtin_inner('store-close', [hx]) or {}
	}
	if lsof == '' {
		eprintln('idle teardown f29: no lsof on this box — the descriptor samples were not read, the connected flag was')
	}
	log := os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }
	assert reds.len == 0, '${reds.len} of 5 rounds red (want: not connected, 0 sockets to the daemon, 0 samples CLOSE_WAIT or CLOSED, the next put answers 10):\n${reds.join('\n')}\n| daemon: ${log#[..2000]}'
}
