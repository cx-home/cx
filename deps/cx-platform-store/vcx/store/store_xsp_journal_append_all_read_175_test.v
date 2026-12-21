module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import encoding.hex
import net
import os
import time

// https://github.com/cx-home/cx-platform-store/issues/175 STEP 2 (DECIDED (B), design-store151w
// 13:07 ET 12-11): the daemon reads a `journal-append-all` request in exactly the shape the client
// writes it (sxj_append_all_verb) with no text parse, on the docs-put reader's precedent
// (sx_docs_put_request_read, cx-platform-store#60). No wire change. The conditions:
//  1. exact shape or fall back: the attributes in their order, one space between parts, `0x`
//     then an even count of lower-case hex digits, the optional opts child, the closing bracket,
//     nothing after it; an escape, an upper-case digit, an extra or reordered attribute or any
//     other byte takes the parse path;
//  2. the same answer and the same refusal: pages of 1, 200 and 2,000 events with and without
//     opts, a resend, a reused id (CXER5030) and an over-long rid answer byte-equal through the
//     reader and through the parse path, with equal request digests; a malformed request (an
//     odd hex count, a cut frame, a missing child) answers the code the parse path answers.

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

fn r175_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn r175_never() bool {
	return false
}

fn r175_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_r175_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn r175_serve(root string) string {
	caps_set_all()
	local := store_open_impl('file://${root}/served', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := r175_free_port()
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
	spawn store_xsp_accept_loop(mut srv, listener, r175_never)
	return 'cx-store+xsp://127.0.0.1:${port}/'
}

fn r175_client(url string) &RemoteBackend {
	caps_set_all()
	seed := []u8{len: 32, init: 0x76}
	did := code.did_key_from_seed(seed) or { panic('did: ${err}') }
	os.setenv('CX_R175_SEED', seed.hex(), true)
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(did)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_R175_SEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string(url), idopts]) or {
		panic('xsp open: ${err}')
	}
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	jx := journal_stdlib_builtin('journal-attach', [hx, cx.mk_string('acme')]) or {
		panic('attach: ${err}')
	}
	assert !is_err_value(jx), 'attach: ${render_canonical(jx)}'
	ms := store_for_guard(hx) or { panic('no store') }
	assert ms.remote != unsafe { nil }
	return ms.remote
}

fn r175_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [v ${i}] [note \'page row ${i}\']]]') or {
		panic('parse')
	}).elements[0]
}

fn r175_page(from int, n int) cx.Node {
	mut evs := []cx.Node{cap: n}
	for i in from .. from + n {
		evs << r175_ev(i)
	}
	return jrn_seq(evs)
}

fn r175_attr(expect int) cx.Node {
	mut es := [cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('s1'))]
	if expect >= 0 {
		es << cx.mk_entry('expect-pos', cx.mk_int(expect))
	}
	return cx.mk_map(es)
}

fn r175_opts() cx.Node {
	return cx.mk_map([cx.mk_entry('note', cx.mk_string('x'))])
}

// the request texts the client writes, and the parse path's element of each
fn r175_verbs() []string {
	return [
		sxj_append_all_verb('acme', 'rid-1', r175_page(1, 1), r175_attr(-1), none),
		sxj_append_all_verb('acme', 'rid-200', r175_page(1, 200), r175_attr(-1), none),
		sxj_append_all_verb('acme', 'rid-2000', r175_page(1, 2000), r175_attr(-1), none),
		sxj_append_all_verb('acme', 'rid-o', r175_page(1, 200), r175_attr(-1), r175_opts()),
		sxj_append_all_verb('acme', '', r175_page(1, 3), r175_attr(7), none),
		sxj_append_all_verb('acme', 'x'.repeat(129), r175_page(1, 2), r175_attr(-1), none),
		sxj_append_all_verb('tenant <1> é', '123', r175_page(1, 2), r175_attr(-1), none),
		sxj_append_all_verb('true', 'a:b/c', r175_page(1, 2), r175_attr(-1), none),
		// JUDGE (ii): a journal opened with lane "run" writes ` lane="run"` after rid
		sxj_append_all_verb_lane('acme', 'rid-l200', true, r175_page(1, 200), r175_attr(-1), none),
		sxj_append_all_verb_lane('acme', 'rid-lo', true, r175_page(1, 2), r175_attr(3), r175_opts()),
		sxj_append_all_verb_lane('acme', '', true, r175_page(1, 1), r175_attr(-1), none),
	]
}

fn r175_parsed(v string) cx.Element {
	d := cx.parse(v) or { panic('parse: ${err}') }
	assert d.elements.len == 1 && d.elements[0].is_element()
	return *d.elements[0].element()
}

fn r175_render(e cx.Element) string {
	return render_canonical(cx.mk_element(e))
}

// 1. the client's shape is read with no parse, into the parse path's element (canonical text,
// the framed values and the request digest equal)
fn test_the_client_shape_is_read_with_no_parse_into_the_parsed_element_175() {
	for v in r175_verbs() {
		want := r175_parsed(v)
		got := sxj_append_all_request_read(v) or {
			assert false, 'the no-parse reader refused the client shape: ${v[..80]}'
			return
		}
		assert r175_render(got) == r175_render(want), 'the reader element differs from the parsed one'
		assert got.attr('tenant') == want.attr('tenant') && got.attr('rid') == want.attr('rid')
		assert got.attr('lane') == want.attr('lane'), 'lane attribute'
		assert got.attrs.len == want.attrs.len, 'attribute count'
		assert sxj_req_digest(got) == sxj_req_digest(want), 'request digest'
		for name in ['events', 'attribution', 'opts'] {
			a := sx_bytes_child(got, name) or { []u8{} }
			b := sx_bytes_child(want, name) or { []u8{} }
			assert a == b, '${name} bytes'
		}
	}
}

// 1. any other shape falls back to the parse path: the reader answers none
fn test_any_other_shape_falls_back_to_the_parse_path_175() {
	v := sxj_append_all_verb('acme', 'rid-f', r175_page(1, 3), r175_attr(-1), none)
	ev := v.index('[events::bytes 0x') or { panic('no events') }
	mut hxi := ev + '[events::bytes 0x'.len
	for v[hxi] >= `0` && v[hxi] <= `9` {
		hxi++
	}
	upper := v[..hxi] + v[hxi..hxi + 1].to_upper() + v[hxi + 1..]
	at := v.index(' [attribution::bytes') or { panic('no attribution') }
	no_attr := v[..at] + ']'
	odd := v[..ev + '[events::bytes 0x'.len] + v[ev + '[events::bytes 0x'.len + 1..]
	others := {
		'upper-case hex':        upper
		'reordered attributes':  v.replace_once('tenant="acme" rid="rid-f"', 'rid="rid-f" tenant="acme"')
		'extra attribute':       v.replace_once('rid="rid-f"', 'rid="rid-f" x="1"')
		'escape in tenant':      sxj_append_all_verb('ac\\me', 'rid-f', r175_page(1, 3),
			r175_attr(-1), none)
		'entity in rid':         sxj_append_all_verb('acme', 'a&amp;b', r175_page(1, 3),
			r175_attr(-1), none)
		'two spaces':            v.replace_once('" [events', '"  [events')
		'space before bracket':  v[..v.len - 1] + ' ]'
		'text after':            v + ' '
		'odd hex count':         odd
		'missing attribution':   no_attr
		'cut frame':             v[..v.len - 1]
		'empty hex':             v[..ev + '[events::bytes 0x'.len] + v[at - 1..]
		'unknown child':         v[..v.len - 1] + ' [extra::bytes 0x00]]'
		'opts twice':            v[..v.len - 1] + ' [opts::bytes 0x00] [opts::bytes 0x00]]'
		'single-quoted tenant':  v.replace_once('tenant="acme"', "tenant='acme'")
		'another verb':          v.replace_once('[journal-append-all ', '[journal-append-al ')
		'lane before rid':       v.replace_once('tenant="acme" rid="rid-f"', 'tenant="acme" lane="run" rid="rid-f"')
		'attribute after lane':  v.replace_once('rid="rid-f"', 'rid="rid-f" lane="run" x="1"')
		'lane twice':            v.replace_once('rid="rid-f"', 'rid="rid-f" lane="run" lane="run"')
	}
	for name, t in others {
		if got := sxj_append_all_request_read(t) {
			assert false, '${name}: the reader took a shape it must leave to the parse path: ${r175_render(got)}'
		}
	}
}

// the answer each request gets from a daemon, the reader on or off
fn r175_answers(read_off bool) ([]string, u64, u64) {
	g_sxj_aa_read_off = read_off
	defer {
		g_sxj_aa_read_off = false
	}
	root := r175_root('ans${read_off}')
	defer {
		os.rmdir_all(root) or {}
	}
	url := r175_serve(root)
	time.sleep(50 * time.millisecond)
	rb := r175_client(url)
	p200 := sxj_append_all_verb('acme', 'rid-200', r175_page(2, 200), r175_attr(-1), none)
	v := sxj_append_all_verb('acme', 'rid-m', r175_page(1, 3), r175_attr(-1), none)
	ev := v.index('[events::bytes 0x') or { panic('no events') }
	at := v.index(' [attribution::bytes') or { panic('no attribution') }
	reqs := [
		sxj_append_all_verb('acme', 'rid-1', r175_page(1, 1), r175_attr(-1), none),
		p200,
		// a resend: the same reply, nothing appended
		p200,
		// a reused id with another page: CXER5030
		sxj_append_all_verb('acme', 'rid-200', r175_page(202, 200), r175_attr(-1), none),
		sxj_append_all_verb('acme', 'rid-o', r175_page(202, 200), r175_attr(201), r175_opts()),
		sxj_append_all_verb('acme', 'rid-2000', r175_page(402, 2000), r175_attr(-1), none),
		sxj_append_all_verb('acme', '', r175_page(2402, 3), r175_attr(2401), none),
		// a missed expect-pos: the local refusal
		sxj_append_all_verb('acme', 'rid-x', r175_page(2405, 3), r175_attr(7), none),
		sxj_append_all_verb('acme', 'x'.repeat(129), r175_page(2405, 2), r175_attr(-1), none),
		// malformed: an odd hex count, a cut frame, a missing child
		v[..ev + '[events::bytes 0x'.len] + v[ev + '[events::bytes 0x'.len + 1..],
		v[..v.len - 1],
		v[..at] + ']',
		sxj_append_all_verb('acme', 'rid-after', r175_page(2405, 2), r175_attr(-1), none),
	]
	r0, q0 := g_sxj_aa_reads, g_sxj_aa_parses
	mut out := []string{}
	for i, t in reqs {
		r, _ := xcl_exchange(rb, 'journal-append-all', t)
		out << '${i}: ${render_canonical(r)}'
	}
	return out, g_sxj_aa_reads - r0, g_sxj_aa_parses - q0
}

// 2. the same answer and the same refusal through the reader and through the parse path
fn test_the_reader_answers_byte_equal_to_the_parse_path_175() {
	want, wr, wp := r175_answers(true)
	got, gr, gp := r175_answers(false)
	println('X175-READ parse path: ${wp} parsed, ${wr} read; reader on: ${gp} parsed, ${gr} read')
	assert wr == 0, 'the reader ran with the reader off'
	assert gr == 10, 'the reader took ${gr} of the 10 client-shaped requests (want 10)'
	assert want.len == got.len
	for i in 0 .. want.len {
		assert got[i] == want[i], 'request ${i}: reader ${got[i][..120]} vs parse ${want[i][..120]}'
	}
	// the answers are what the steps name
	assert want[2] == want[1].replace_once('1: ', '2: '), 'the resend answers the first reply'
	assert want[3].contains('CXER5030'), want[3]
	assert want[9].contains('cx-err'), want[9]
	assert want[10].contains('cx-err'), want[10]
	assert want[11].contains('cx-err'), want[11]
}
