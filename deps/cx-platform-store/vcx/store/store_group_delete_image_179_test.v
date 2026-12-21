module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import encoding.hex
import net
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/179 item 2, a voter behind the cut: the
// voter that applies a delete cuts its group log through the entry before it, and the
// 4,096-entry compaction cuts it as well, so a voter that was down across the delete
// catches up from an image. An image names the streams' heads only: a voter that took the
// payload before the delete would keep it. The image and the group-image-now answer carry
// the group's deleted addresses, and the install (GroupServe.take_image) deletes each one
// the voter has not recorded.
//
// Voter 1 serves (the daemon's group path) and listens on a port of its own, as store-serve
// does (run_store_xsp_serve_loop's shape); voter 2 applies voter 1's log up to the delete,
// is "down" across it, and installs voter 1's image after it through take_image. Each voter
// knows voter 1 as the group's leader with its url, so an install takes the streams it lacks
// from voter 1's journal over the wire (leaseholder_source, image_source, grp_take_stream).
// The image is read as an image of a build before the leaseholder-state install (version=
// dropped): the heads path.

const gi179_marker = 'GDV179mk7Qz'

fn gi179_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_gi179_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
// and its url (xsp://127.0.0.1:<port>): the source a voter's install takes streams from
fn gi179_serving(root string) (&GroupServe, cx.Node, string) {
	return gi179_serving_at(root, .full)
}

fn gi179_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn gi179_never() bool {
	return false
}

fn gi179_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node, string) {
	local := store_open_impl('file://${root}/v1', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	me := svc_mint_xsp_principal() or { panic(err) }
	port := gi179_free_port()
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
	spawn store_xsp_accept_loop(mut srv, listener, gi179_never)
	for _ in 0 .. 500 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			return gs, local, 'xsp://127.0.0.1:${port}'
		}
		time.sleep(10 * time.millisecond)
	}
	panic('group g elected no leaseholder in 5 s')
}

struct Gi179Null {}

fn (mut n Gi179Null) send(to u32, payload []u8) {}

@[heap]
struct Gi179Disk {
mut:
	data []u8
}

fn (mut d Gi179Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Gi179Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Gi179Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Gi179Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Gi179Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store, with an identity of its own;
// it knows voter 1 at `src` as the group's leader (what a heartbeat tells a voter: its host
// stands alone here and is not started), the source its install takes streams from
fn gi179_voter(root string, id u32, src string) &GroupServe {
	mut h := group_host_open_on(id, &Gi179Disk{}, GrpCfg{}, Gi179Null{}, unsafe { nil }, 1) or {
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
fn gi179_catch_up(mut gs GroupServe, root string, from u64) u64 {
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

fn gi179_append(mut gs GroupServe, i int, val string) string {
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

// the serving node's delete verb, served as sx_dispatch_locked serves it; its answer
fn gi179_delete(mut gs GroupServe, local cx.Node, addr string) string {
	mut srv := &StoreXspServer{
		mu:     sync.new_mutex()
		groups: gs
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
	}
	srv.conns[c.id] = c
	req := (cx.parse('[delete hash="${addr}"]') or { panic('req') }).elements[0].element()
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
	panic('the delete answered nothing in 30 s')
}

fn gi179_journal(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.attach() or { panic(err) }
}

fn gi179_sid(mut gs GroupServe) int {
	j, _, ok := jrn_get_open(gi179_journal(mut gs))
	assert ok
	return j.store_id
}

// what voter `name` answers for the deleted payload: its text by address, seq 1's event
// (journal-read on stream s1), verify's valid
fn gi179_reads(mut gs GroupServe, name string, addr string) []string {
	jh := gi179_journal(mut gs)
	sid := gi179_sid(mut gs)
	mut out := []string{}
	// the journal's read of a payload by its address (a document, or a laned frame)
	text, found, _ := jrn_store_get_doc_text_err(sid, addr)
	if found && text.contains(gi179_marker) {
		out << '${name}: the payload reads by its address'
	}
	r := jrn_read([jh, jrn_int(1), jrn_str('s1')]) or { cx.mk_null() }
	if r.is_element() && r.element().name == 'entry' {
		if jrn_entry_event(r.element()).is_element() {
			out << '${name}: journal-read of seq 1 answers its event'
		}
	} else {
		out << '${name}: journal-read of seq 1: ${render_canonical(r)}'
	}
	v := journal_stdlib_builtin('journal-verify', [jh, cx.mk_map([])]) or { cx.mk_null() }
	if !(v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true') {
		out << '${name}: verify ${render_canonical(v)}'
	}
	return out
}


fn test_a_voter_behind_the_cut_installs_the_delete_from_the_image() {
	for lane in [false, true] {
		caps_set_all()
		g_jrn_run_lane = lane
		root := gi179_root('img${lane}')
		mut s1, local, url := gi179_serving(root)
		mut h1 := s1.host
		mut v2 := gi179_voter(root, 2, url)
		addr := gi179_append(mut s1, 1, gi179_marker)
		for i in 2 .. 6 {
			gi179_append(mut s1, i, 'v${i}')
		}
		gi179_catch_up(mut v2, root, 0)
		pre := gi179_reads(mut v2, 'voter 2', addr)
		assert pre.any(it.contains('answers its event')), 'voter 2 holds the payload before the delete: ${pre}'
		ans := gi179_delete(mut s1, local, addr)
		assert ans.contains('deleted=true'), 'the serving node deletes: ${ans}'
		// both images carry the deleted address
		now := s1.image_now('g') or { panic(err) }
		assert grp_image_deleted(now).starts_with('${addr}@'), 'group-image-now carries the deleted list: ${render_canonical(cx.mk_element(now))}'
		img := s1.image('g')
		d := cx.parse(img.data.bytestr()) or { panic(err) }
		mut el := *d.elements[0].element()
		assert grp_image_deleted(el).starts_with('${addr}@'), 'the image carries the deleted list: ${img.data.bytestr()}'
		assert !img.data.bytestr().contains(gi179_marker), 'the image holds the payload'
		el.attrs = el.attrs.filter(it.name != 'version')
		old := GrpSnapshot{
			index: img.index
			term:  img.term
			data:  render_canonical(cx.mk_element(el)).bytes()
		}
		through := v2.take_image('g', old)
		assert through == img.index, 'voter 2 installs the image at ${img.index}: ${through}'
		wrong := gi179_reads(mut v2, 'voter 2', addr)
		assert wrong.len == 0, 'lane ${lane}: the voter behind the cut keeps the payload: ${wrong}'
		// a second install of the same list deletes nothing again (the voter recorded it)
		assert v2.take_image('g', old) == img.index
		h1.stop()
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
}

// gi179_install — voter `v` installs `s1`'s image as an image of an earlier build (no version:
// the heads path), and answers the index it reached
fn gi179_install(mut v GroupServe, mut s1 GroupServe) u64 {
	img := s1.image('g')
	d := cx.parse(img.data.bytestr()) or { panic(err) }
	mut el := *d.elements[0].element()
	el.attrs = el.attrs.filter(it.name != 'version')
	old := GrpSnapshot{
		index: img.index
		term:  img.term
		data:  render_canonical(cx.mk_element(el)).bytes()
	}
	through := v.take_image('g', old)
	assert through == img.index, 'the install reaches ${img.index}: ${through}'
	return through
}

fn gi179_holds(mut v GroupServe, addr string) bool {
	text, found, _ := jrn_store_get_doc_text_err(gi179_sid(mut v), addr)
	return found && text.contains(gi179_marker)
}

// gi179_seq — the seq of stream s1's newest entry on voter `v`
fn gi179_seq(mut v GroupServe) i64 {
	return grp_pitr_seq(gi179_journal(mut v), 's1')
}

// gi179_view — how voter `v` holds X: its read by address, and for each entry of stream s1
// whether journal-read answers X's event (`X`) or not (`-`)
fn gi179_view(mut v GroupServe, addr string) string {
	jh := gi179_journal(mut v)
	mut out := 'by-address=${gi179_holds(mut v, addr)}'
	for q in 1 .. gi179_seq(mut v) + 1 {
		r := jrn_read([jh, jrn_int(q), jrn_str('s1')]) or { cx.mk_null() }
		mut ev := false
		if r.is_element() && r.element().name == 'entry' {
			e := jrn_entry_event(r.element())
			ev = e.is_element() && render_canonical(e).contains(gi179_marker)
		}
		out += ' seq${q}=${if ev { 'X' } else { '-' }}'
	}
	return out
}

// JUDGED design-store151p 13:59 and 14:05 ET 12-10. X is appended, deleted, and the same
// payload appended again on the serving node; voter 2 took X's first append only.
//  arm A: voter 2, behind the cut, installs the image: the delete, then stream s1 from the
//         serving node — it holds X exactly as the serving node does.
//  arm B: voter 2 applies delete 1 of X and the second append from the log, then falls behind
//         a cut that dropped delete 2 of X (a delete of Y made it); it installs the image and
//         reads X erased.
//  arm C: arm A's install stops after stream s1 landed (the image names a second stream the
//         serving node cannot give: take_image answers 0 and records no applied index); the
//         install is run again — the voter holds X exactly as the serving node does.
// Each arm reads lane off and lane on as its own test function; "holds X" is gi179_view.
fn gi179_arm(arm string, lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gi179_root('arm${arm}${lane}')
	mut s1, local, url := gi179_serving(root)
	mut h1 := s1.host
	mut v := gi179_voter(root, 2, url)
	x := gi179_append(mut s1, 1, gi179_marker)
	at := gi179_catch_up(mut v, root, 0)
	assert gi179_seq(mut v) == 1, 'lane ${lane} arm ${arm}: voter 2 took the first append'
	assert gi179_delete(mut s1, local, x).contains('deleted=true')
	x2 := gi179_append(mut s1, 1, gi179_marker)
	assert x2 == x, 'the same payload has the same address: ${x2} ${x}'
	served := gi179_view(mut s1, x)
	println('GI-179 lane=${lane} arm ${arm}: the serving node after the delete and the second append: ${served}')
	println('GI-179 lane=${lane} arm ${arm}: voter 2 before its install: ${gi179_view(mut v, x)}')
	match arm {
		'A' {
			gi179_install(mut v, mut s1)
			got := gi179_view(mut v, x)
			println('GI-179 lane=${lane} arm A: voter 2 after the install: ${got}')
			assert got == served, 'lane ${lane} arm A: the voter behind the cut holds X as [${got}], the serving node as [${served}]'
		}
		'B' {
			gi179_catch_up(mut v, root, at)
			mine := gi179_view(mut v, x)
			println('GI-179 lane=${lane} arm B: voter 2 after delete 1 and the second append from the log: ${mine}')
			assert mine == served, 'lane ${lane} arm B: voter 2 after delete 1 + the second append holds X as [${mine}], the serving node as [${served}]'
			// delete 2 of X, then a delete of Y cuts through delete 2
			ans2 := gi179_delete(mut s1, local, x)
			println('GI-179 lane=${lane} arm B: delete 2 of X answers ${ans2}')
			assert ans2.contains('deleted='), ans2
			y := gi179_append(mut s1, 7, 'y7')
			assert gi179_delete(mut s1, local, y).contains('deleted=true')
			after := gi179_view(mut s1, x)
			println('GI-179 lane=${lane} arm B: the serving node after delete 2: ${after}')
			assert !after.contains('=X') && !after.contains('=true'), 'lane ${lane} arm B: the serving node holds X after delete 2: ${after}'
			gi179_install(mut v, mut s1)
			got := gi179_view(mut v, x)
			println('GI-179 lane=${lane} arm B: voter 2 after the install: ${got}')
			assert got == after, 'lane ${lane} arm B: voter 2 keeps X after its second delete: [${got}], the serving node [${after}]'
		}
		'C' {
			// the first install: the delete, stream s1 taken, then a stream it cannot take
			img := s1.image('g')
			d := cx.parse(img.data.bytestr()) or { panic(err) }
			mut el := *d.elements[0].element()
			el.attrs = el.attrs.filter(it.name != 'version')
			el.items << (cx.parse('[head stream="zz" seq=1 hash="none"]') or { panic(err) }).elements[0]
			first := v.take_image('g', GrpSnapshot{
				index: img.index
				term:  img.term
				data:  render_canonical(cx.mk_element(el)).bytes()
			})
			assert first == 0, 'lane ${lane} arm C: the first install stops at the stream the serving node does not hold: ${first}'
			mid := gi179_view(mut v, x)
			println('GI-179 lane=${lane} arm C: voter 2 after the stopped install: ${mid}')
			assert mid == served, 'lane ${lane} arm C: the stopped install took stream s1 and holds X as [${mid}], the serving node as [${served}]'
			// the install again
			gi179_install(mut v, mut s1)
			got := gi179_view(mut v, x)
			println('GI-179 lane=${lane} arm C: voter 2 after the second install: ${got}')
			assert got == served, 'lane ${lane} arm C: the retried install deleted again what the first attempt took back: voter 2 holds X as [${got}], the serving node as [${served}]'
		}
		else {
			panic('arm ${arm}')
		}
	}
	h1.stop()
	g_jrn_run_lane = false
	os.rmdir_all(root) or {}
}

fn test_an_install_applies_each_address_at_its_newest_delete_arm_a_lane_off() {
	gi179_arm('A', false)
}

fn test_an_install_applies_each_address_at_its_newest_delete_arm_a_lane_on() {
	gi179_arm('A', true)
}

fn test_an_install_applies_each_address_at_its_newest_delete_arm_b_lane_off() {
	gi179_arm('B', false)
}

fn test_an_install_applies_each_address_at_its_newest_delete_arm_b_lane_on() {
	gi179_arm('B', true)
}

fn test_a_retried_install_does_not_delete_what_its_first_attempt_took_back_arm_c_lane_off() {
	gi179_arm('C', false)
}

fn test_a_retried_install_does_not_delete_what_its_first_attempt_took_back_arm_c_lane_on() {
	gi179_arm('C', true)
}

// cx-platform-store#181 PRE-READ 2 design-store151q (S2-3): voter 2 took an unrelated first
// append only; on the serving node X is appended, deleted, appended again, deleted again and
// appended a third time. Voter 2 installs the image: it never held X, so its own deletes find
// no document — it reads seq 2 and seq 3 erased and seq 4 X only if the image carries X's
// erasure count (the entries it takes were stamped with the serving node's).
fn gi179_two_deletes(lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gi179_root('twodel${lane}')
	mut s1, local, url := gi179_serving(root)
	mut h1 := s1.host
	mut v := gi179_voter(root, 2, url)
	gi179_append(mut s1, 0, 'v0')
	gi179_catch_up(mut v, root, 0)
	assert gi179_seq(mut v) == 1, 'lane ${lane}: voter 2 took the first append'
	x := gi179_append(mut s1, 1, gi179_marker)
	assert gi179_delete(mut s1, local, x).contains('deleted=true')
	assert gi179_append(mut s1, 1, gi179_marker) == x
	assert gi179_delete(mut s1, local, x).contains('deleted=true')
	assert gi179_append(mut s1, 1, gi179_marker) == x
	served := gi179_view(mut s1, x)
	println('GI-181 lane=${lane} two deletes: the serving node: ${served}')
	assert served.contains('seq2=- seq3=- seq4=X'), 'lane ${lane}: the serving node: ${served}'
	gi179_install(mut v, mut s1)
	got := gi179_view(mut v, x)
	println('GI-181 lane=${lane} two deletes: voter 2 after the install: ${got}')
	assert got == served, 'lane ${lane}: voter 2 after the install holds X as [${got}], the serving node as [${served}]'
	h1.stop()
	g_jrn_run_lane = false
	os.rmdir_all(root) or {}
}

fn test_an_install_carries_two_deletes_with_an_append_between_lane_off() {
	gi179_two_deletes(false)
}

fn test_an_install_carries_two_deletes_with_an_append_between_lane_on() {
	gi179_two_deletes(true)
}

// cx-platform-store#181 PRE-READ 3 design-store151q (S2-5): the two-deletes shape; voter 2's
// first install cannot write the erasure it takes from the image (g_jrun_erase_write_fail):
// the install fails (take_image answers 0) rather than going on to read X; the install run
// again holds X as the serving node does
fn gi179_install_write_fails(lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gi179_root('wfail${lane}')
	mut s1, local, url := gi179_serving(root)
	mut h1 := s1.host
	mut v := gi179_voter(root, 2, url)
	gi179_append(mut s1, 0, 'v0')
	gi179_catch_up(mut v, root, 0)
	x := gi179_append(mut s1, 1, gi179_marker)
	assert gi179_delete(mut s1, local, x).contains('deleted=true')
	assert gi179_append(mut s1, 1, gi179_marker) == x
	assert gi179_delete(mut s1, local, x).contains('deleted=true')
	assert gi179_append(mut s1, 1, gi179_marker) == x
	served := gi179_view(mut s1, x)
	img := s1.image('g')
	d := cx.parse(img.data.bytestr()) or { panic(err) }
	mut el := *d.elements[0].element()
	el.attrs = el.attrs.filter(it.name != 'version')
	old := GrpSnapshot{
		index: img.index
		term:  img.term
		data:  render_canonical(cx.mk_element(el)).bytes()
	}
	g_jrun_erase_write_fail = true
	first := v.take_image('g', old)
	g_jrun_erase_write_fail = false
	mid := gi179_view(mut v, x)
	println('GI-181 lane=${lane} install write fails: take_image answers ${first}; voter 2 then: ${mid}')
	assert first == 0, 'lane ${lane}: an install that could not write the erasure answered ${first}'
	gi179_install(mut v, mut s1)
	got := gi179_view(mut v, x)
	println('GI-181 lane=${lane} install write fails: voter 2 after the install run again: ${got}')
	assert got == served, 'lane ${lane}: voter 2 holds X as [${got}], the serving node as [${served}]'
	h1.stop()
	g_jrn_run_lane = false
	os.rmdir_all(root) or {}
}

fn test_an_install_that_cannot_write_the_erasure_fails_lane_off() {
	gi179_install_write_fails(false)
}

fn test_an_install_that_cannot_write_the_erasure_fails_lane_on() {
	gi179_install_write_fails(true)
}
