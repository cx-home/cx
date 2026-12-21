module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// cx-platform-store#59 / #60 (store-write-a, 11-28): a put-doc / put-doc-text on a
// cx-store+xsp:// handle is ONE exchange on the store wire — the daemon's docs-put (put-docs
// of one document, the key the local store answers). It was the object wire's push_doc:
// objects-have, objects-put, refs-set — three exchanges, three turns on the daemon's lock,
// for #22's write rows (one put-doc-text and one set-alias a write: four exchanges where
// MongoDB's insertOne is one).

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

fn pd1x_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

const pd1x_texts = [
	'[doc id=w1 lat=1.000 lon=1.000 [status open] [title \'amber basin cedar delta\'] [body \'ember fjord grove heath\'] [t s=w1 p=cites o=d0000001]]',
	'[order id=7 [item sku=a qty=2] [item sku=b qty=5]]',
	'[note "a \\"quoted\\" text" [n 3.25] [k true]]',
	'[doc id=w2 [body]]',
]

fn test_a_put_doc_on_a_cx_store_handle_is_one_exchange() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('put-doc one exchange: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := pd1x_free_port()
	xport := pd1x_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-pd1x-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x56}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_PD1X_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x55}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_PD1X_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_PD1X_SEED"]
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
		sw_kv('xsp-seed-env', cx.mk_string('CX_PD1X_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	hl := store_open_impl('mem://pd1x-local', '', '', false, true, map[string]string{})
	store_counting = true
	defer {
		store_counting = false
	}
	for i, t in pd1x_texts {
		want := store_stdlib_builtin_inner('store-put-doc-text', [hl, store_str(t)]) or { panic('local put: ${err}') }
		assert !is_err_value(want), render_canonical(want)
		x0 := xcl_exchanges
		got := store_stdlib_builtin_inner('store-put-doc-text', [hx, store_str(t)]) or { panic('xsp put: ${err}') }
		n := xcl_exchanges - x0
		assert !is_err_value(got), 'put-doc-text ${i}: ${render_canonical(got)}'
		assert sw_scalar(got) == sw_scalar(want), 'put-doc-text ${i}: the wire key is the local key'
		assert n == 1, 'put-doc-text ${i} took ${n} exchanges on the store wire (want 1: one docs-put)'
		back := store_stdlib_builtin_inner('store-get-doc', [hx, got]) or { panic('get: ${err}') }
		lback := store_stdlib_builtin_inner('store-get-doc', [hl, want]) or { panic('lget: ${err}') }
		assert render_canonical(back) == render_canonical(lback), 'put-doc-text ${i} reads back as the local doc'
		// the node verb: the same document as a node
		node := (cx.parse(t) or { panic('parse') }).elements[0]
		x1 := xcl_exchanges
		gn := store_stdlib_builtin_inner('store-put-doc', [hx, node]) or { panic('xsp put-doc: ${err}') }
		assert !is_err_value(gn), 'put-doc ${i}: ${render_canonical(gn)}'
		assert sw_scalar(gn) == sw_scalar(want), 'put-doc ${i}: the wire key is the local key'
		assert xcl_exchanges - x1 == 1, 'put-doc ${i} took ${xcl_exchanges - x1} exchanges (want 1)'
	}
	// a later alias names the wire-put document, as the write rows do
	k := store_stdlib_builtin_inner('store-put-doc-text', [hx, store_str('[doc id=w9 [n 9]]')]) or { panic('put') }
	a := store_stdlib_builtin_inner('store-set-alias', [hx, store_str('w9'), k]) or { panic('alias') }
	assert !is_err_value(a), render_canonical(a)
	d := store_stdlib_builtin_inner('store-get-alias-doc', [hx, store_str('w9')]) or { panic('gad') }
	assert render_canonical(d).contains('id=w9'), render_canonical(d)
}
