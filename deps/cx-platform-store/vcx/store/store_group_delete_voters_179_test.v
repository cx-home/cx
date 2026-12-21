module store

import code { caps_set_all, is_err_value, render_canonical }
import compress.deflate
import cx
import cxstore
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/179: delete-doc on a store a group
// serves erased the payload on the serving node only; every other voter kept its bytes, and
// a voter that became the serving node answered reads of the deleted payload.
//
// The group here: voter 1 is the daemon's own group path (store_group_serve_start over a
// file:// mount, one voter in its host, so it commits alone); voters 2 and 3 are voters of
// the same group with their own file:// stores, applying the entries voter 1's group log
// holds, in log order, as a voter's drainer applies them (GroupServe.apply). Voter 3 applies
// them only after the delete: a voter that was down catches up from the log.
//
// A document is appended through the serving node (its payload carries a marker), then
// deleted through the serving node's delete verb (the daemon's `[delete hash=]`, the wire
// form of store:delete-doc on a cx-store+xsp:// handle). Then, on every voter:
//   - the payload reads erased by its address, and journal-read of its seq is event-less;
//   - verify stays valid (the chain is unchanged);
//   - after the store's compaction no file under the voter's store root holds the marker
//     (lane on: the runs sealed and the active log rotated first, #176's erased form).
// Lane on and lane off.

const gd179_marker = 'GDV179mk7Qz'

fn gd179_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_gd179_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
fn gd179_serving(root string) (&GroupServe, cx.Node) {
	return gd179_serving_at(root, .full)
}

fn gd179_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node) {
	local := store_open_impl('file://${root}/v1', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	cfg := XspConfig{
		groups: [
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
	mut gs := store_group_serve_start(cfg, ServeContext{
		mounts: {
			'm': local
		}
	}) or { panic(err) }
	mut h := gs.host
	h.quiet = true
	for _ in 0 .. 500 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			return gs, local
		}
		time.sleep(10 * time.millisecond)
	}
	panic('group g elected no leaseholder in 5 s')
}

struct Gd179Null {}

fn (mut n Gd179Null) send(to u32, payload []u8) {}

@[heap]
struct Gd179Disk {
mut:
	data []u8
}

fn (mut d Gd179Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Gd179Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Gd179Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Gd179Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Gd179Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store
fn gd179_voter(root string, id u32) &GroupServe {
	mut h := group_host_open_on(id, &Gd179Disk{}, GrpCfg{}, Gd179Null{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('file://${root}/v${id}', '', '', false, true, map[string]string{})
	assert !is_err_value(local), render_canonical(local)
	mut gs := &GroupServe{
		host: h
	}
	h.quiet = true
	h.add_group_at('g', [id], 0, 0)
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 't'
		local:  local
	}
	return gs
}

// every data entry of voter 1's group log after `from`, applied on `gs` in log order;
// answers the last index applied
fn gd179_catch_up(mut gs GroupServe, root string, from u64) u64 {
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

fn gd179_append(mut gs GroupServe, i int, val string) string {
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
fn gd179_delete(mut gs GroupServe, local cx.Node, addr string) string {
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

fn gd179_journal(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.attach() or { panic(err) }
}

fn gd179_sid(mut gs GroupServe) int {
	j, _, ok := jrn_get_open(gd179_journal(mut gs))
	assert ok
	return j.store_id
}

// what voter `name` answers for the deleted payload: its text by address, seq 1's event
// (journal-read on stream s1), verify's valid
fn gd179_reads(mut gs GroupServe, name string, addr string) []string {
	jh := gd179_journal(mut gs)
	sid := gd179_sid(mut gs)
	mut out := []string{}
	// the journal's read of a payload by its address (a document, or a laned frame)
	text, found, _ := jrn_store_get_doc_text_err(sid, addr)
	if found && text.contains(gd179_marker) {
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

// every place under `root` holding the marker: a file's raw bytes, a zlib run body found raw
// in a file, a pack object (its compression undone) and a zlib run body inside one
fn gd179_scan(root string) []string {
	mut hits := []string{}
	for p in os.walk_ext(root, '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		raw := os.read_bytes(p) or {
			hits << 'unreadable:${p}'
			continue
		}
		hits << gd179_scan_bytes(raw, 'file:${p}')
		if p.ends_with('.cxpack') {
			rd := cxstore.open_pack(p) or {
				hits << 'pack-unreadable:${p}'
				continue
			}
			for h in rd.hashes() {
				obj := rd.get(h) or {
					hits << 'object-unreadable:${p}:${h.hex()}'
					continue
				}
				hits << gd179_scan_bytes(obj, 'object:${p}:${h.hex()}')
			}
			rd.close()
		}
	}
	return hits
}

fn gd179_scan_bytes(b []u8, where string) []string {
	mut hits := []string{}
	if b.bytestr().contains(gd179_marker) {
		hits << where
	}
	magic := jrun_blob_magic.bytes()
	mut at := 0
	for at + magic.len + 3 < b.len {
		idx := gd179_index(b, magic, at)
		if idx < 0 {
			break
		}
		at = idx + 1
		if b[idx + magic.len] != jrun_form_zlib {
			continue
		}
		r := deflate.decompress_raw_with_consumed(b[idx + magic.len + 3..]) or { continue }
		if r.decoded.bytestr().contains(gd179_marker) {
			hits << 'zrun:${where}@${idx}'
		}
	}
	return hits
}

fn gd179_index(b []u8, pat []u8, from int) int {
	for i in from .. b.len - pat.len + 1 {
		if b[i] == pat[0] && b[i..i + pat.len] == pat {
			return i
		}
	}
	return -1
}

fn gd179_compact(mut gs GroupServe) {
	mut ms := store_lookup(gd179_sid(mut gs)) or { panic('store') }
	if g_jrn_run_lane {
		// lane on: the store's own cycle before the fold — the runs sealed (an erased frame
		// is sealed in #176's erased form) and the active log rotated (the run records it
		// held are not carried), as journal_run_erase_disk_176 (b) reads it
		store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
		store_cxpack_seal_log(mut ms) or { panic('rotation: ${err.msg()}') }
	}
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
}

// gd179_take — a voter catching up from the serving node's image (GroupServe.image, as
// GroupHost's install takes it): each head's stream taken from the leaseholder's journal,
// byte-identical, with the payloads the leaseholder's store still holds (grp_take_stream)
fn gd179_take(mut v GroupServe, mut s1 GroupServe, img GrpSnapshot) {
	doc := cx.parse(img.data.bytestr()) or { panic('image: ${err}') }
	src := gd179_journal(mut s1)
	mut gj := v.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	h := gj.attach() or { panic(err) }
	for it in doc.elements[0].element().items {
		if !it.is_element() || it.element().name != 'head' {
			continue
		}
		he := it.element()
		grp_take_stream(h, src, he.attr('stream'), 0, he.attr('seq').i64(), he.attr('hash')) or {
			panic('take ${he.attr('stream')}: ${err}')
		}
	}
	gj.mu.unlock()
}

// the group log's newest index (voter 1's log, every entry committed; a cut keeps its index)
fn gd179_log_last(root string) u64 {
	logs := grp_log_read(os.join_path(root, 'log', 'group.log')) or { panic(err) }
	rest := logs['g'] or { panic('the log holds no group g') }
	mut last := rest.snap.index
	for e in rest.log {
		if e.index > last {
			last = e.index
		}
	}
	return last
}

// every file of the group log's directory holding the marker, raw or as hex (an entry's
// [event::bytes 0x…])
fn gd179_log_hits(root string) []string {
	mut hits := []string{}
	mhex := gd179_marker.bytes().hex()
	for p in os.walk_ext(os.join_path(root, 'log'), '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		b := (os.read_bytes(p) or { []u8{} }).bytestr()
		if b.contains(gd179_marker) {
			hits << 'raw:${p}'
		}
		if b.contains(mhex) || b.to_lower().contains(mhex) {
			hits << 'hex:${p}'
		}
	}
	return hits
}

fn gd179_case(lane bool) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gd179_root(if lane { 'on' } else { 'off' })
	mut s1, local := gd179_serving(root)
	mut h1 := s1.host
	defer {
		h1.stop()
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut v2 := gd179_voter(root, 2)
	mut v3 := gd179_voter(root, 3)
	mut v4 := gd179_voter(root, 4)
	addr := gd179_append(mut s1, 1, gd179_marker)
	for i in 2 .. 6 {
		gd179_append(mut s1, i, 'v${i}')
	}
	mut at2 := gd179_catch_up(mut v2, root, 0)
	// voter 3 comes up from an image taken BEFORE the delete; the delete reaches it from the
	// log after the image
	img_before := s1.image('g')
	gd179_take(mut v3, mut s1, img_before)
	// every voter holds the payload before the delete (the scan sees it)
	mut voters := [s1, v2, v3, v4]
	for i in 0 .. 3 {
		mut gs := voters[i]
		name := 'voter ${i + 1}'
		pre := gd179_reads(mut gs, name, addr)
		assert pre.any(it.contains('answers its event')), '${name} reads the payload before the delete: ${pre}'
	}
	assert gd179_scan('${root}/v1').len > 0 && gd179_scan('${root}/v2').len > 0, 'the scan sees the payload'
	n0 := gd179_log_last(root)
	assert gd179_log_hits(root).len > 0, 'the group log holds the appended event before the delete (the scan sees it)'
	ans := gd179_delete(mut s1, local, addr)
	assert ans.contains('delete-result') && ans.contains('deleted=true'), 'the serving node deletes: ${ans}'
	// the answer came once the entry was in the group log (committed)
	n1 := gd179_log_last(root)
	// voter 2 follows the log; voter 3 applies the log after its image
	at2 = gd179_catch_up(mut v2, root, at2)
	gd179_catch_up(mut v3, root, img_before.index)
	// voter 4 comes up from an image taken AFTER the delete: it takes no payload
	img_after := s1.image('g')
	gd179_take(mut v4, mut s1, img_after)
	mut wrong := []string{}
	if n1 != n0 + 1 {
		wrong << 'the delete answered with the group log at ${n1}, ${n1 - n0} past ${n0} (want one entry, committed before the answer)'
	}
	for img in [img_before, img_after] {
		if img.data.bytestr().contains(gd179_marker) || img.data.hex().contains(gd179_marker.bytes().hex()) {
			wrong << 'the image at ${img.index} holds the payload'
		}
	}
	for i in 0 .. 4 {
		mut gs := voters[i]
		name := 'voter ${i + 1}'
		// a read on this voter is what it answers once it is the serving node
		wrong << gd179_reads(mut gs, name, addr)
		gd179_compact(mut gs)
		vroot := '${root}/v${i + 1}'
		hits := gd179_scan(vroot)
		println('GD-179 lane=${lane} ${name}: ${hits.len} marker hits after the compaction ${hits}')
		// lane on and off: no file of any voter holds the payload (JUDGED design-store151o
		// 12:53 ET 12-10 (4): the laned bytes leave disk on every voter too)
		if hits.len > 0 {
			wrong << '${name}: the payload is on disk after the compaction: ${hits}'
		}
	}
	// the group log itself: the entry that appended the event carried its bytes; once the
	// delete is answered no file of the serving node's log directory holds them (RULING
	// design-store151o 10:14 ET 12-10)
	lhits := gd179_log_hits(root)
	println('GD-179 lane=${lane} group log: ${lhits.len} marker hits after the delete ${lhits}')
	if lhits.len > 0 {
		wrong << 'the serving node\'s group log holds the deleted event: ${lhits}'
	}
	// a delete retried, and a delete of an address no voter holds: false, the log unchanged
	again := gd179_delete(mut s1, local, addr)
	none_held := gd179_delete(mut s1, local, 'sha2-256:' + '0'.repeat(64))
	n2 := gd179_log_last(root)
	if !again.contains('deleted=false') {
		wrong << 'a second delete: ${again}'
	}
	if !none_held.contains('deleted=false') {
		wrong << 'a delete of an address no voter holds: ${none_held}'
	}
	if n2 != n1 {
		wrong << 'the retried and the absent delete moved the group log from ${n1} to ${n2}'
	}
	assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }}: the delete through the serving node did not reach every voter:\n  ${wrong.join('\n  ')}'
}

fn test_a_delete_through_the_serving_node_erases_on_every_voter_lane_off() {
	gd179_case(false)
}

fn test_a_delete_through_the_serving_node_erases_on_every_voter_lane_on() {
	gd179_case(true)
}

