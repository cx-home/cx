module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os

import time

// https://github.com/cx-home/cx-platform-store/issues/203: over a store wire, the privileged
// append (audit:emit's record, audit_privileged_append -> jrn_append_privileged) on a journal
// attached with lane "run" read the cx:audit head through the documents-form alias
// cx-journal/head/<tenant>/s/cx:audit, which a daemon holding that stream on its run lane
// refuses (CXER5029, cx-platform-store#188). Rows (red on store main 789e4817):
//  a. the daemon's mount holds cx:audit on the run lane (a local emit first); the client's
//     privileged append chains at seq 3 from the lane's head, and the daemon's own handle reads it;
//  b. a public append onto cx:audit over the same wire still refuses (E_AUDIT_RECORD_RESERVED),
//     and the daemon's reserved form lifts only cx:audit: a hand-sent one for cx:erasure refuses.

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

fn x203_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn x203_never() bool {
	return false
}

fn x203_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_x203_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// the daemon: one file:// mount served on the XSP store profile; its url and the mount
fn x203_serve(root string) (string, cx.Node) {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := x203_free_port()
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
	spawn store_xsp_accept_loop(mut srv, listener, x203_never)
	return 'cx-store+xsp://127.0.0.1:${port}/', local
}

// x203_quiet joins a store's background refs checkpoint (a store handle, or a journal's)
fn x203_quiet(h cx.Node) {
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
fn x203_client(url string) (cx.Node, cx.Node) {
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

fn x203_local(root string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/local'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}


fn x203_attr(stream string) cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('audit:emit')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string(stream))])
}

fn x203_read(j cx.Node, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string(audit_default_stream)]) or {
		cx.mk_null()
	}
	return render_canonical(r)
}

fn x203_code(r cx.Node) string {
	if !is_err_value(r) || !r.is_element() {
		return ''
	}
	return sw_attr(r.element(), 'code')
}

// the served mount's own journal: two privileged records on cx:audit, on the run lane
fn x203_seed(local cx.Node) cx.Node {
	jd := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert !is_err_value(jd), render_canonical(jd)
	for i in 1 .. 3 {
		r := jrn_append_privileged([jd, x203_ev(i), x203_attr(audit_default_stream)]) or {
			cx.mk_null()
		}
		assert !is_err_value(r), render_canonical(r)
	}
	ms := store_for_guard(local) or { panic('store') }
	assert svc_lane_holds(ms, store_handle_of(local) or { -1 }, 'acme', audit_default_stream), 'the seeded cx:audit is on the run lane'
	return jd
}

fn test_a_privileged_append_on_a_laned_wire_chains_from_the_lane_head_203() {
	root := x203_root('a')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x203_serve(root)
	jd := x203_seed(local)
	time.sleep(50 * time.millisecond)
	_, jx := x203_client(url)
	a := jrn_append_privileged([jx, x203_ev(3), x203_attr(audit_default_stream)]) or {
		cx.mk_null()
	}
	assert x203_code(a) == '', 'privileged append over the laned wire: ${render_canonical(a)}'
	assert render_canonical(a).starts_with('[entry seq=3 '), render_canonical(a)
	jd2 := journal_stdlib_builtin('journal-attach', [local, cx.mk_string('acme')]) or {
		panic('attach')
	}
	assert x203_read(jd2, 3) == render_canonical(a), 'the daemon reads the client\'s seq 3'
	s2 := x203_read(jd, 2)
	assert s2.starts_with('[entry seq=2 '), s2
	v := render_canonical(journal_stdlib_builtin('journal-verify', [jd2, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string(audit_default_stream)),
	])]) or { cx.mk_null() })
	assert v.contains('valid=true'), v
}

fn test_the_reserved_form_lifts_only_cx_audit_203() {
	root := x203_root('b')
	defer {
		os.rmdir_all(root) or {}
	}
	url, local := x203_serve(root)
	x203_seed(local)
	time.sleep(50 * time.millisecond)
	hx, jx := x203_client(url)
	p := journal_stdlib_builtin('journal-append', [jx, x203_ev(3), x203_attr(audit_default_stream)]) or {
		cx.mk_null()
	}
	assert is_err_value(p), 'a public append onto cx:audit over the wire refuses: ${render_canonical(p)}'
	assert render_canonical(p).contains('E_AUDIT_RECORD_RESERVED'), render_canonical(p)
	// the reserved form sent by hand for cx:erasure: the daemon lifts only cx:audit's refusal
	ms := store_for_guard(hx) or { panic('no store') }
	rb := ms.remote
	verb := sxj_append_all_verb_lane('acme', 'r203b', true, jrn_seq([x203_ev(4)]), x203_attr(jrn_erase_stream),
		none).replace_once('[journal-append-all ', '[journal-append-all reserved="audit" ')
	r, okx := xcl_exchange(rb, 'journal-append-all', verb)
	assert okx, 'exchange'
	assert xcl_is_err(r), 'cx:erasure over the reserved wire form refuses: ${render_canonical(r)}'
	assert render_canonical(r).contains('E_ERASURE_RECORD_RESERVED'), render_canonical(r)
}

fn x203_ev(i int) cx.Node {
	return (cx.parse('[audit-record seq-hint=${i} [decision allow] [note \'record ${i}\']]') or {
		panic('parse')
	}).elements[0]
}
