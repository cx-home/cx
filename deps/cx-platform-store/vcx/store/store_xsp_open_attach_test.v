module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_xsp_open_attach_test.v — store.md §6.4 (cx-platform-store#63, #64): an open of a
// cx-store:// / cx-store+xsp:// handle attaches its session (XSP-AUTH M1-M4) at the open, so the
// first operation is an operation, not a dial and a handshake. The session attached lazily, inside
// the first exchange: cx-platform-reference#22's query rows open a handle per run and time each
// query, and the first query of every run read ~8 ms of attach (100,000 documents: phrase
// 8.2 ms then 0.7-1.0 ms; 1,000,000: 14.2 ms then 6.0-7.8 ms) — the row's p99. A daemon that is not
// there still opens: the first operation answers CXER1101 as before.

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

fn oa_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

fn oa_connected(h cx.Node) bool {
	ms := store_for_guard(h) or { return false }
	s := xcl_session(ms.remote) or { return false }
	return s.connected
}

fn test_an_open_of_a_store_wire_handle_attaches_its_session() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('open attach: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := oa_free_port()
	xport := oa_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-oatt-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x56}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_OATT_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x55}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_OATT_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_OATT_SEED"]
    [policy mode=floor floor="guest"]]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${xport} --allow-env >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	mut up := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	assert up, 'the store daemon never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or {
		''
	}}'
	caps_set_all()
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_OATT_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	assert oa_connected(hx), 'the open left the session unattached: the first operation would dial and attach'
	r := store_stdlib_builtin_inner('store-put-doc-text', [hx, store_str('[doc id=a1]')]) or { panic('put') }
	assert !is_err_value(r), render_canonical(r)
	// no daemon on the port: the open still answers a handle, the first operation the transport error
	dead := oa_free_port()
	hd := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${dead}/'),
		idopts]) or { panic('dead open: ${err}') }
	assert !is_err_value(hd), 'an open with no daemon there still opens: ${render_canonical(hd)}'
	assert !oa_connected(hd)
	rd := store_stdlib_builtin_inner('store-put-doc-text', [hd, store_str('[doc id=a2]')]) or { panic('dead put') }
	assert is_err_value(rd) && render_canonical(rd).contains('CXER1101'), 'the first operation answers the transport error: ${render_canonical(rd)}'
}
