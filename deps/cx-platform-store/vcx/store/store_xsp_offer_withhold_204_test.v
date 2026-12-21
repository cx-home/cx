module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os
import time

// https://github.com/cx-home/cx-platform-store/issues/204: a daemon started with
// [xsp [offer withhold="store-journal-served"]] leaves that token out of its offer, so a client
// reads it as not confirmed with the handshake otherwise unchanged — a gate's older-daemon rows
// run against this tree's daemon. Rows:
//  a. the client's confirmed features lack store-journal-served and keep store-journal-append;
//     a journal opened with lane "run" refuses as on an older daemon (E_JOURNAL_ARG_INVALID);
//     the same daemon without the option confirms the token;
//  b. a withheld token the daemon does not offer refuses the config (a misspelling never
//     passes silently).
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

fn x204_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn x204_never() bool {
	return false
}

fn x204_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_x204_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// the daemon: one file:// mount served on the XSP store profile; its url and the mount
fn x204_serve(root string, withhold string) (string, cx.Node) {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := x204_free_port()
	assert port != 0, 'no free port'
	listener := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(listener), 'listen: ${svc_err_text(listener)}'
	cfg := XspConfig{
		enabled:           true
		addr:              '127.0.0.1:${port}'
		identity_did:      me.did
		identity_seed:     hex.decode(me.seed_hex) or { panic(err) }
		withhold_features: withhold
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
	spawn store_xsp_accept_loop(mut srv, listener, x204_never)
	return 'cx-store+xsp://127.0.0.1:${port}/', local
}

// x204_quiet joins a store's background refs checkpoint (a store handle, or a journal's)

fn x204_feats(url string) string {
	caps_set_all()
	seed := []u8{len: 32, init: 0x75}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_X204_SEED', seed.hex(), true)
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X204_SEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string(url), idopts]) or {
		panic('xsp open: ${err}')
	}
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	ms := store_for_guard(hx) or { panic('no store') }
	return xcl_features(ms.remote) or { '' }
}

fn x204_open_lane(url string) cx.Node {
	opts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(code.did_key_from_seed([]u8{len: 32, init: 0x75}) or {
			panic(err)
		})),
		sw_kv('xsp-seed-env', cx.mk_string('CX_X204_SEED')),
		sw_kv('lane', cx.mk_string('run')),
	])
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url),
		cx.mk_string('acme'), opts]) or { cx.mk_null() }
}

fn test_a_withheld_token_reads_as_not_confirmed_204() {
	root := x204_root('a')
	defer {
		os.rmdir_all(root) or {}
	}
	url, _ := x204_serve(root, 'store-journal-served')
	time.sleep(50 * time.millisecond)
	f := x204_feats(url).split(' ')
	assert 'store-journal-served' !in f, 'withheld token confirmed: ${f}'
	assert 'store-journal-append' in f, 'the rest of the offer stays: ${f}'
	assert 'store-journal' in f, 'the rest of the offer stays: ${f}'
	j := x204_open_lane(url)
	assert is_err_value(j), 'lane run on a daemon without the token refuses: ${render_canonical(j)}'
	assert render_canonical(j).contains('E_JOURNAL_ARG_INVALID'), render_canonical(j)
	// the same daemon shape without the option confirms it
	root2 := x204_root('a2')
	defer {
		os.rmdir_all(root2) or {}
	}
	url2, _ := x204_serve(root2, '')
	time.sleep(50 * time.millisecond)
	assert 'store-journal-served' in x204_feats(url2).split(' ')
}

fn test_a_withheld_token_the_daemon_does_not_offer_refuses_the_config_204() {
	el := (cx.parse('[xsp enabled=false [offer withhold="store-journal-sered"]]') or {
		panic('parse')
	}).elements[0].element()
	if _ := svc_parse_xsp(el) {
		assert false, 'a misspelled withheld token parsed'
	} else {
		assert err.msg().contains('does not offer'), err.msg()
	}
	ok := (cx.parse('[xsp enabled=false [offer withhold="store-journal-served store-feed"]]') or {
		panic('parse')
	}).elements[0].element()
	c := svc_parse_xsp(ok) or { panic(err) }
	assert c.withhold_features == 'store-journal-served store-feed'
	assert sx_offer_features(c) == 'credit store-compute store-delta store-journal store-journal-append'
}
