module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_get_alias_doc_test.v — store.md §6.2 get-alias-doc (cx-platform-store#61):
// the document an alias names, absence for an unbound name, the same answer as
// get-alias then get-doc — locally, and over cx-store+xsp:// in one round trip
// (the store wire's get with alias=).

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

fn gad_two(h cx.Node, name string) string {
	a := store_stdlib_builtin_inner('store-get-alias', [h, store_str(name)]) or { panic('get-alias: ${err}') }
	if !a.is_scalar_node() {
		return render_canonical(a)
	}
	d := store_stdlib_builtin_inner('store-get-doc', [h, a]) or { panic('get-doc: ${err}') }
	return render_canonical(d)
}

fn gad_one(h cx.Node, name string) string {
	r := store_stdlib_builtin_inner('store-get-alias-doc', [h, store_str(name)]) or { panic('get-alias-doc: ${err}') }
	return render_canonical(r)
}

fn gad_fill(h cx.Node) {
	for i in 1 .. 6 {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=d${i} [status held] [n ${i}]]')]) or {
			panic('put: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
		a := store_stdlib_builtin_inner('store-set-alias', [h, store_str('d${i}'), r]) or { panic('alias: ${err}') }
		assert !is_err_value(a), render_canonical(a)
	}
}

fn test_get_alias_doc_answers_get_alias_then_get_doc() {
	caps_set_all()
	h := store_open_impl('mem://gad-local', '', '', false, true, map[string]string{})
	gad_fill(h)
	for name in ['d1', 'd3', 'd5', 'nope'] {
		assert gad_one(h, name) == gad_two(h, name), '`${name}`: ${gad_one(h, name)}'
	}
	assert gad_one(h, 'd3').contains('id=d3')
	assert gad_one(h, 'nope') == gad_two(h, 'nope'), 'an unbound name is absence'
}

fn gad_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

fn test_get_alias_doc_on_a_cx_store_handle_is_one_exchange() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('get-alias-doc wire: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := gad_free_port()
	xport := gad_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-gadw-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x56}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_GADW_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x55}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_GADW_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_GADW_SEED"]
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
		sw_kv('xsp-seed-env', cx.mk_string('CX_GADW_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	gad_fill(hx)
	ms := store_for_guard(hx) or { panic('no store') }
	for name in ['d1', 'd4', 'nope'] {
		assert gad_one(hx, name) == gad_two(hx, name), '`${name}` over the wire: ${gad_one(hx, name)}'
	}
	// one exchange: the wire get with alias= answers the document itself
	hash, text, _, ok, present := xsp_client_get_alias(ms.remote, 'd2')
	assert ok && present && hash.starts_with('sha2-256:') && text.contains('id=d2'), '${hash} ${text}'
	_, _, _, ok2, present2 := xsp_client_get_alias(ms.remote, 'nope')
	assert ok2 && !present2, 'an unbound alias is the daemon asserted miss'
}
