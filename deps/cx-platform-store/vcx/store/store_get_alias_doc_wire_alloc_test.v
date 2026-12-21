module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_get_alias_doc_wire_alloc_test.v — cx-platform-store#61 (store-read-a, 11-28): the read row's
// p99 is the client's collector (a cycle every ~31-39 gets, 11-23 / 11-25 traces), so the bytes ONE
// wire get-alias-doc allocates on the calling thread are the row's tail lever. This meters them for
// the read row's own document (corpus d0000001, a 368-byte ast_bin image) over cx-store+xsp:// against
// a live daemon, and bounds them: 19,059 bytes a get on store main 927e6ce, 13,800 after the frame
// read's one copy (store-read-a/frame-read3, box-p 11-28); the reply's [frame …] element (seven string
// attributes, the payload copied again) is most of what is left of the transport's share.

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

fn gwa_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

const gwa_doc = "[doc id=d0000001 lat=-52.081 lon=-75.271 [status closed] [title 'paddle gong wharf nook'] [body 'yard orchard fjord spoke dial rope ink zenith pier grove tappet flange saddle jar anvil quarry heath valve gear trowel kettle bell ridge inlet winch hinge urn loom candle shoal'] [t s=d0000001 p=cites o=d0000032]]"

// gwa_bound: the bytes a wire get-alias-doc may allocate on the client (12 KiB)
const gwa_bound = u64(12288)

fn test_a_wire_get_alias_doc_of_the_read_rows_document_allocates_a_bounded_number_of_bytes_on_the_client() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('get-alias-doc wire alloc: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := gwa_free_port()
	xport := gwa_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-gadwa-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x56}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_GADWA_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x55}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_GADWA_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_GADWA_SEED"]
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
		sw_kv('xsp-seed-env', cx.mk_string('CX_GADWA_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	r := store_stdlib_builtin_inner('store-put-doc-text', [hx, store_str(gwa_doc)]) or { panic('put: ${err}') }
	assert !is_err_value(r), render_canonical(r)
	a := store_stdlib_builtin_inner('store-set-alias', [hx, store_str('d0000001'), r]) or { panic('alias: ${err}') }
	assert !is_err_value(a), render_canonical(a)
	name := store_str('d0000001')
	mut first := ''
	for i in 0 .. 50 {
		g := store_stdlib_builtin_inner('store-get-alias-doc', [hx, name]) or { panic('get: ${err}') }
		if i == 0 {
			first = render_canonical(g)
		}
	}
	assert first.contains('id=d0000001') && first.contains('candle shoal'), first
	n := 400
	b0 := gc_thread_allocated()
	for _ in 0 .. n {
		g := store_stdlib_builtin_inner('store-get-alias-doc', [hx, name]) or { panic('get: ${err}') }
		assert g.is_element()
	}
	spent := gc_thread_allocated() - b0
	if spent == 0 {
		eprintln('get-alias-doc wire alloc: SKIP — this collector counts no thread allocation')
		return
	}
	per := spent / u64(n)
	line := 'METER wire get-alias-doc client bytes a get: ${per} (${spent} for ${n})'
	eprintln(line)
	if mp := os.getenv_opt('CX_GWA_METER') {
		mut f := os.open_append(mp) or { panic('meter: ${err}') }
		f.writeln(line) or {}
		f.close()
	}
	assert per <= gwa_bound, 'a wire get-alias-doc of the read row\'s document allocated ${per} bytes on the client (bound ${gwa_bound})'
}
