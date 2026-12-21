module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import encoding.hex
import net
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/184 bar 3 (RULING 2 design-store151q,
// 18:49 ET 12-10): a put or an append of the same content after the wire's erase is accepted
// and lives; everything written before the erase stays erased (§7b.1 "an insert supersedes a
// tombstone", joined with cx-platform-store#181). Append X (seq 1), erase X, append X again
// (seq 2):
//  1. seq 2 reads X, and X by its address reads X — on every voter;
//  2. seq 1 reads erased on every voter, after a reopen as well (the documents mode: the erase
//     raises the address's erasure count as delete-doc does);
//  3. the single-node wire erase of a laned payload erases its frames as a voter's apply does;
//  4. a second erase after the re-append erases seq 2 too, answered erased=true (no dedup).
// Four voters on a group (the serving node, voters 2 and 3 following the log, voter 4
// installed from an image taken after the whole sequence — take_image, the heads path), and a
// single node; lane off (the documents mode) and lane on (the run store). The 179 image rig.

const gr184_marker = 'GRV184mk3Xr'
fn gr184_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_gr184_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
// and its url (xsp://127.0.0.1:<port>): the source a voter's install takes streams from
fn gr184_serving(root string) (&GroupServe, cx.Node, string) {
	return gr184_serving_at(root, .full)
}

fn gr184_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn gr184_never() bool {
	return false
}

fn gr184_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node, string) {
	local := store_open_impl('file://${root}/v1', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := gr184_free_port()
	assert port != 0, 'no free port'
	listener := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(listener), 'listen: ${svc_err_text(listener)}'
	cfg := XspConfig{
		enabled:       true
		addr:          '127.0.0.1:${port}'
		identity_did:  me.did
		identity_seed: hex.decode(me.seed_hex) or { panic(err) }
		groups:        [
			XspGroup{
				name:           'g'
				node:           1
				mount:          'm'
				tenant:         't'
				dir:            os.join_path(root, 'log')
				voters:         [XspGroupVoter{
					id: 1
				}]
				log_durability: dur
			},
		]
	}
	ctx := ServeContext{
		mounts:   {
			'm': local
		}
		xsp_addr: cfg.addr
		xsp_did:  me.did
		xsp_cfg:  cfg
	}
	mut gs := store_group_serve_start(cfg, ctx) or { panic(err) }
	mut h := gs.host
	h.quiet = true
	mut srv := new_store_xsp_server(cfg, ctx)
	srv.groups = gs
	spawn store_xsp_liveness_sweeper(mut srv)
	spawn store_xsp_accept_loop(mut srv, listener, gr184_never)
	for _ in 0 .. 500 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			return gs, local, 'xsp://127.0.0.1:${port}'
		}
		time.sleep(10 * time.millisecond)
	}
	panic('group g elected no leaseholder in 5 s')
}

struct Gr184Null {}

fn (mut n Gr184Null) send(to u32, payload []u8) {}

@[heap]
struct Gr184Disk {
mut:
	data []u8
}

fn (mut d Gr184Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Gr184Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Gr184Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Gr184Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Gr184Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store, with an identity of its own;
// it knows voter 1 at `src` as the group's leader (what a heartbeat tells a voter: its host
// stands alone here and is not started), the source its install takes streams from
fn gr184_voter(root string, id u32, src string) &GroupServe {
	mut h := group_host_open_on(id, &Gr184Disk{}, GrpCfg{}, Gr184Null{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('file://${root}/v${id}', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	mut gs := &GroupServe{
		host: h
		node: id
		did:  me.did
		seed: hex.decode(me.seed_hex) or { panic(err) }
	}
	h.quiet = true
	h.add_group_at('g', [id], 0, 0)
	h.mu.@lock()
	mut n := h.groups['g'] or { panic('no group g on voter ${id}') }
	n.leader = 1
	h.mu.unlock()
	gs.cfgs['g'] = XspGroup{
		name:   'g'
		node:   id
		mount:  'm'
		tenant: 't'
		voters: [XspGroupVoter{
			id:  1
			url: src
		}]
	}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return gs
}

// every data entry of voter 1's group log after `from`, applied on `gs` in log order;
// answers the last index applied
fn gr184_catch_up(mut gs GroupServe, root string, from u64) u64 {
	logs := grp_log_read(os.join_path(root, 'log', 'group.log')) or { panic(err) }
	rest := logs['g'] or { panic('the log holds no group g') }
	mut last := from
	for e in rest.log {
		if e.index <= from {
			continue
		}
		last = e.index
		if e.kind != .data || e.data.len == 0 {
			continue
		}
		gs.apply('g', e)
	}
	return last
}

fn gr184_append(mut gs GroupServe, i int, val string) string {
	ev := cx.parse('[fact n="${i}" k="${val}"]') or { panic('ev') }
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
		cx.mk_entry('authority', cx.mk_string('test')), cx.mk_entry('stream', cx.mk_string('s1'))])
	data :=
		'[journal-append group=g tenant=t [event::bytes 0x${sxj_image(ev.elements[0])}] [attribution::bytes 0x${sxj_image(attr)}]]'.bytes()
	mut h := gs.host
	r := h.propose_stamped('g', data, 30 * time.second, GrpHlc{}) or {
		panic('append ${i}: ${err}')
	}
	d := cx.parse(r) or { panic('append ${i}: ${r}') }
	assert d.elements.len == 1 && d.elements[0].is_element()
		&& d.elements[0].element().name == 'entry', 'append ${i}: ${r}'
	return jrn_entry_attr(d.elements[0].element(), 'payload')
}

fn gr184_journal(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.attach() or { panic(err) }
}

fn gr184_sid(mut gs GroupServe) int {
	j, _, ok := jrn_get_open(gr184_journal(mut gs))
	assert ok
	return j.store_id
}


// the wire's erase on `local` (a group serving it when `gs` is not nil), served as
// sx_dispatch_locked serves it; its answer
fn gr184_erase(gs &GroupServe, local cx.Node, addr string) string {
	mut srv := &StoreXspServer{
		mu:     sync.new_mutex()
		groups: unsafe { gs }
		ctx:    ServeContext{
			mounts: {
				'm': local
			}
		}
	}
	srv.next_conn++
	mut c := &SxConn{
		id:          srv.next_conn
		out:         sx_out_queue()
		open:        true
		established: true
		mount:       'm'
		principal:   'principal:alice'
	}
	srv.conns[c.id] = c
	req := (cx.parse('[erase hash="${addr}" authority="gdpr-17" request="req-184"]') or {
		panic('req')
	}).elements[0].element()
	srv.mu.lock()
	sx_dispatch_verb_locked(mut srv, mut c, 3, req)
	srv.mu.unlock()
	mut b := []u8{}
	for _ in 0 .. 3000 {
		if sx_out_try_pop(c, mut b) {
			return b.bytestr()
		}
		time.sleep(10 * time.millisecond)
	}
	panic('the erase answered nothing in 30 s')
}

// how journal `jh` holds X: its read by address, and for each entry of stream s1 whether
// journal-read answers X's event (`X`) or not (`-`)
// (the entries first: a laned payload is read by its address through the frame an entry
// read resolved last, journal_run_read.v jrun_doc_text — as for any laned payload, erased or
// not; the address read after them is the one the rule is about)
fn gr184_view_of(jh cx.Node, sid int, addr string) string {
	mut seqs := ''
	top := grp_pitr_seq(jh, 's1')
	for q in 1 .. top + 1 {
		r := jrn_read([jh, jrn_int(q), jrn_str('s1')]) or { cx.mk_null() }
		mut ev := false
		if r.is_element() && r.element().name == 'entry' {
			e := jrn_entry_event(r.element())
			ev = e.is_element() && render_canonical(e).contains(gr184_marker)
		}
		seqs += ' seq${q}=${if ev { 'X' } else { '-' }}'
	}
	text, found, _ := jrn_store_get_doc_text_err(sid, addr)
	return 'by-address=${found && text.contains(gr184_marker)}${seqs}'
}

// the run store's durable erased list of a voter (its alias's document), for the log
fn gr184_erased_list(sid int) string {
	h := jrn_store_get_alias(sid, jrun_erased_alias) or { return '<no list>' }
	t, _, _ := jrn_store_get_doc_text_err(sid, h)
	return t.replace('\n', ' ').limit(400)
}

fn gr184_view(mut v GroupServe, addr string) string {
	return gr184_view_of(gr184_journal(mut v), gr184_sid(mut v), addr)
}

// voter `id` restarted: its journal and its store closed, then opened again from disk
fn gr184_restart(mut gs GroupServe, root string, id u32, url string) &GroupServe {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	if gj.open {
		journal_stdlib_builtin('journal-close', [gj.handle]) or { cx.mk_null() }
		gj.open = false
	}
	store_stdlib_builtin('store-close', [gj.local]) or { cx.mk_null() }
	gj.mu.unlock()
	return gr184_voter(root, id, url)
}

// voter 4 installs the serving node's image (the heads path, gi179_install's shape)
fn gr184_install(mut v GroupServe, mut s1 GroupServe) u64 {
	img := s1.image('g')
	d := cx.parse(img.data.bytestr()) or { panic(err) }
	mut el := *d.elements[0].element()
	el.attrs = el.attrs.filter(it.name != 'version')
	through := v.take_image('g', GrpSnapshot{
		index: img.index
		term:  img.term
		data:  render_canonical(cx.mk_element(el)).bytes()
	})
	assert through == img.index, 'the install reaches ${img.index}: ${through}'
	return through
}

// every voter's view of X against `want`, before and after a reopen of voters 2-4; answers
// the wrong lines and the reopened voters
fn gr184_check(mut vs []&GroupServe, root string, url string, x string, want string, what string) []string {
	mut wrong := []string{}
	for i in 0 .. vs.len {
		mut v := vs[i]
		got := gr184_view(mut v, x)
		println('GR-184 ${what} voter ${i + 2}: ${got} | erased list ${gr184_erased_list(gr184_sid(mut v))}')
		if got != want {
			wrong << '${what} voter ${i + 2}: ${got} (want ${want})'
		}
	}
	for i in 0 .. vs.len {
		mut v := vs[i]
		mut r := gr184_restart(mut v, root, u32(i + 2), url)
		got := gr184_view(mut r, x)
		println('GR-184 ${what} voter ${i + 2} reopened: ${got} | erased list ${gr184_erased_list(gr184_sid(mut r))}')
		if got != want {
			wrong << '${what} voter ${i + 2} reopened: ${got} (want ${want})'
		}
		vs[i] = r
	}
	return wrong
}

fn gr184_group(lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gr184_root('grp${lane}')
	mut s1, local, url := gr184_serving(root)
	mut h1 := s1.host
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut v2 := gr184_voter(root, 2, url)
	mut v3 := gr184_voter(root, 3, url)
	mut v4 := gr184_voter(root, 4, url)
	x := gr184_append(mut s1, 1, gr184_marker)
	gr184_catch_up(mut v2, root, 0)
	gr184_catch_up(mut v3, root, 0)
	e1 := gr184_erase(s1, local, x)
	println('GR-184 lane=${lane} group: the first erase answers ${e1}')
	mut wrong := []string{}
	if !e1.contains('erased=true') {
		wrong << 'the first erase answers ${e1}'
	}
	x2 := gr184_append(mut s1, 1, gr184_marker)
	assert x2 == x, 'the same content has the same address: ${x2} ${x}'
	gr184_catch_up(mut v2, root, 0)
	gr184_catch_up(mut v3, root, 0)
	gr184_install(mut v4, mut s1)
	want1 := 'by-address=true seq1=- seq2=X'
	served1 := gr184_view(mut s1, x)
	println('GR-184 lane=${lane} group: the serving node after the re-append: ${served1}')
	if served1 != want1 {
		wrong << 'the serving node after the re-append: ${served1} (want ${want1})'
	}
	mut vs := [v2, v3, v4]
	wrong << gr184_check(mut vs, root, url, x, want1, 'lane=${lane} after the re-append')
	// the second erase: seq 2 erased as well
	e2 := gr184_erase(s1, local, x)
	println('GR-184 lane=${lane} group: the second erase answers ${e2}')
	if !e2.contains('erased=true') {
		wrong << 'the second erase after the re-append answers ${e2} (want erased=true)'
	}
	for i in 0 .. vs.len {
		mut v := vs[i]
		gr184_catch_up(mut v, root, v.applied_index('g'))
	}
	want2 := 'by-address=false seq1=- seq2=-'
	served2 := gr184_view(mut s1, x)
	println('GR-184 lane=${lane} group: the serving node after the second erase: ${served2}')
	if served2 != want2 {
		wrong << 'the serving node after the second erase: ${served2} (want ${want2})'
	}
	wrong << gr184_check(mut vs, root, url, x, want2, 'lane=${lane} after the second erase')
	h1.stop()
	// the serving node reopened
	mut r1 := gr184_restart(mut s1, root, 1, url)
	got1 := gr184_view(mut r1, x)
	println('GR-184 lane=${lane} group: the serving node reopened: ${got1}')
	if got1 != want2 {
		wrong << 'the serving node reopened: ${got1} (want ${want2})'
	}
	assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }} group: append X, erase X, append X again (then erase again):\n  ${wrong.join('\n  ')}'
}

fn gr184_single_append(jh cx.Node) string {
	ev := (cx.parse('[fact n="1" k="${gr184_marker}"]') or { panic('ev') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
		cx.mk_entry('authority', cx.mk_string('test')), cx.mk_entry('stream', cx.mk_string('s1'))])
	r := journal_stdlib_builtin('journal-append', [jh, ev, at]) or { panic('append: none') }
	assert r.is_element() && r.element().name == 'entry', 'append: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn gr184_single_open(root string) (cx.Node, cx.Node, int) {
	local := store_open_impl('file://${root}/s', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	jh := jrn_attach([local, store_str('t'), cx.mk_empty_map()]) or { panic('attach') }
	assert !is_err_value(jh), render_canonical(jh)
	j, _, ok := jrn_get_open(jh)
	assert ok
	return local, jh, j.store_id
}

fn gr184_single_close(local cx.Node, jh cx.Node) {
	journal_stdlib_builtin('journal-close', [jh]) or { cx.mk_null() }
	store_stdlib_builtin('store-close', [local]) or { cx.mk_null() }
}

// the single node: the same sequence through the wire's erase on a store no group serves
fn gr184_single(lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gr184_root('one${lane}')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut local, mut jh, mut sid := gr184_single_open(root)
	x := gr184_single_append(jh)
	mut wrong := []string{}
	e1 := gr184_erase(unsafe { nil }, local, x)
	println('GR-184 lane=${lane} single: the first erase answers ${e1}')
	if !e1.contains('erased=true') {
		wrong << 'the first erase answers ${e1}'
	}
	assert gr184_single_append(jh) == x
	want1 := 'by-address=true seq1=- seq2=X'
	mut got := gr184_view_of(jh, sid, x)
	println('GR-184 lane=${lane} single after the re-append: ${got}')
	if got != want1 {
		wrong << 'after the re-append: ${got} (want ${want1})'
	}
	gr184_single_close(local, jh)
	local, jh, sid = gr184_single_open(root)
	got = gr184_view_of(jh, sid, x)
	println('GR-184 lane=${lane} single after the re-append, reopened: ${got}')
	if got != want1 {
		wrong << 'after the re-append, reopened: ${got} (want ${want1})'
	}
	e2 := gr184_erase(unsafe { nil }, local, x)
	println('GR-184 lane=${lane} single: the second erase answers ${e2}')
	if !e2.contains('erased=true') {
		wrong << 'the second erase after the re-append answers ${e2} (want erased=true)'
	}
	want2 := 'by-address=false seq1=- seq2=-'
	got = gr184_view_of(jh, sid, x)
	println('GR-184 lane=${lane} single after the second erase: ${got}')
	if got != want2 {
		wrong << 'after the second erase: ${got} (want ${want2})'
	}
	gr184_single_close(local, jh)
	local, jh, sid = gr184_single_open(root)
	got = gr184_view_of(jh, sid, x)
	println('GR-184 lane=${lane} single after the second erase, reopened: ${got}')
	if got != want2 {
		wrong << 'after the second erase, reopened: ${got} (want ${want2})'
	}
	gr184_single_close(local, jh)
	assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }} single node: append X, erase X, append X again (then erase again):\n  ${wrong.join('\n  ')}'
}

fn test_a_re_append_after_an_erase_lives_and_the_erased_seq_stays_erased_group_lane_off() {
	gr184_group(false)
}

fn test_a_re_append_after_an_erase_lives_and_the_erased_seq_stays_erased_group_lane_on() {
	gr184_group(true)
}

fn test_a_re_append_after_an_erase_lives_and_the_erased_seq_stays_erased_single_lane_off() {
	gr184_single(false)
}

fn test_a_re_append_after_an_erase_lives_and_the_erased_seq_stays_erased_single_lane_on() {
	gr184_single(true)
}
