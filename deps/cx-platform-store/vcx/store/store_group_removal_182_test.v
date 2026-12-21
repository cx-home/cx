module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import compress.deflate
import cx
import cxstore
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/182: the removals other than the wire's
// `[delete hash=]` (cx-platform-store#179) acted on the serving node's store alone on a mount a
// replication group serves — the other voters kept the bytes, and a voter that becomes the
// serving node answers reads from a store that still holds them.
//
// Bar 2: one red test per path the removal-path table marks serving-node-only
// (https://github.com/cx-home/cx-platform-store/issues/182#issuecomment-7600384253):
//   row 2     the wire's `[erase hash= authority= request=]`;
//   rows 3, 4 SQL DELETE and UPDATE over pgwire (pg_write, the listener's write path);
//   row 5     the store-sql builtin's DELETE on the mount's handle;
//   rows 6, 7 the profile delete — the gRPC adapter's request (grpc_synth_req) through
//             svc_profile_route, the core gRPC Delete runs.
// Four voters as in 179's test (voter 1 the daemon's group path; voter 2 follows the log;
// voter 3 comes up from an image taken before the removal and applies the log after it;
// voter 4 from an image taken after it). Each path, lane on and off, ends one of two ways
// (bar 3):
//   - it travelled the group log: after each voter's compaction no file under any voter's
//     store root holds the marker, and each voter that applied the log reads it removed;
//   - it was refused on the group-served mount before anything was written, with an error
//     that names delete-doc: the group log did not grow and the serving node still holds it.
// Answered done on one node is red.

// the SQL facade's finder runs the planar query path, whose prelude needs the platform
// modules registered (store_sql_shapes_test's suite start)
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

const gr182_marker = 'GRV182mk4Wx'

fn gr182_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_gr182_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
fn gr182_serving(root string) (&GroupServe, cx.Node) {
	return gr182_serving_at(root, .full)
}

fn gr182_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node) {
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

struct Gr182Null {}

fn (mut n Gr182Null) send(to u32, payload []u8) {}

@[heap]
struct Gr182Disk {
mut:
	data []u8
}

fn (mut d Gr182Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Gr182Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Gr182Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Gr182Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Gr182Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store
fn gr182_voter(root string, id u32) &GroupServe {
	mut h := group_host_open_on(id, &Gr182Disk{}, GrpCfg{}, Gr182Null{}, unsafe { nil }, 1) or {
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
fn gr182_catch_up(mut gs GroupServe, root string, from u64) u64 {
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

fn gr182_append(mut gs GroupServe, i int, val string) string {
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
fn gr182_delete(mut gs GroupServe, local cx.Node, addr string) string {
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

fn gr182_journal(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.attach() or { panic(err) }
}

fn gr182_sid(mut gs GroupServe) int {
	j, _, ok := jrn_get_open(gr182_journal(mut gs))
	assert ok
	return j.store_id
}

// what voter `name` answers for the deleted payload: its text by address, seq 1's event
// (journal-read on stream s1), verify's valid
fn gr182_reads(mut gs GroupServe, name string, addr string) []string {
	jh := gr182_journal(mut gs)
	sid := gr182_sid(mut gs)
	mut out := []string{}
	// the journal's read of a payload by its address (a document, or a laned frame)
	text, found, _ := jrn_store_get_doc_text_err(sid, addr)
	if found && text.contains(gr182_marker) {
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
fn gr182_scan(root string) []string {
	mut hits := []string{}
	for p in os.walk_ext(root, '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		raw := os.read_bytes(p) or {
			hits << 'unreadable:${p}'
			continue
		}
		hits << gr182_scan_bytes(raw, 'file:${p}')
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
				hits << gr182_scan_bytes(obj, 'object:${p}:${h.hex()}')
			}
			rd.close()
		}
	}
	return hits
}

fn gr182_scan_bytes(b []u8, where string) []string {
	mut hits := []string{}
	if b.bytestr().contains(gr182_marker) {
		hits << where
	}
	magic := jrun_blob_magic.bytes()
	mut at := 0
	for at + magic.len + 3 < b.len {
		idx := gr182_index(b, magic, at)
		if idx < 0 {
			break
		}
		at = idx + 1
		if b[idx + magic.len] != jrun_form_zlib {
			continue
		}
		r := deflate.decompress_raw_with_consumed(b[idx + magic.len + 3..]) or { continue }
		if r.decoded.bytestr().contains(gr182_marker) {
			hits << 'zrun:${where}@${idx}'
		}
	}
	return hits
}

fn gr182_index(b []u8, pat []u8, from int) int {
	for i in from .. b.len - pat.len + 1 {
		if b[i] == pat[0] && b[i..i + pat.len] == pat {
			return i
		}
	}
	return -1
}

fn gr182_compact(mut gs GroupServe) {
	mut ms := store_lookup(gr182_sid(mut gs)) or { panic('store') }
	if g_jrn_run_lane {
		// lane on: the store's own cycle before the fold — the runs sealed (an erased frame
		// is sealed in #176's erased form) and the active log rotated (the run records it
		// held are not carried), as journal_run_erase_disk_176 (b) reads it
		store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
		store_cxpack_seal_log(mut ms) or { panic('rotation: ${err.msg()}') }
	}
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
}

// gr182_take — a voter catching up from the serving node's image (GroupServe.image, as
// GroupHost's install takes it): each head's stream taken from the leaseholder's journal,
// byte-identical, with the payloads the leaseholder's store still holds (grp_take_stream)
fn gr182_take(mut v GroupServe, mut s1 GroupServe, img GrpSnapshot) string {
	doc := cx.parse(img.data.bytestr()) or { panic('image: ${err}') }
	src := gr182_journal(mut s1)
	mut gj := v.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	h := gj.attach() or { panic(err) }
	for it in doc.elements[0].element().items {
		if !it.is_element() || it.element().name != 'head' {
			continue
		}
		he := it.element()
		grp_take_stream(h, src, he.attr('stream'), 0, he.attr('seq').i64(), he.attr('hash')) or {
			gj.mu.unlock()
			return 'the install of stream ${he.attr('stream')} from the image at ${img.index} failed: ${err}'
		}
	}
	gj.mu.unlock()
	return ''
}

// the group log's newest index (voter 1's log, every entry committed; a cut keeps its index)
fn gr182_log_last(root string) u64 {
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
fn gr182_log_hits(root string) []string {
	mut hits := []string{}
	mhex := gr182_marker.bytes().hex()
	for p in os.walk_ext(os.join_path(root, 'log'), '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		b := (os.read_bytes(p) or { []u8{} }).bytestr()
		if b.contains(gr182_marker) {
			hits << 'raw:${p}'
		}
		if b.contains(mhex) || b.to_lower().contains(mhex) {
			hits << 'hex:${p}'
		}
	}
	return hits
}


// a removal path: what it answers, and whether that answer is a refusal
struct Gr182Took {
	answer  string
	refused bool
}

fn gr182_principal_conn(mut srv StoreXspServer) &SxConn {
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
	return c
}

// row 2: the wire's erase, served as sx_dispatch_locked serves it
fn gr182_erase(mut gs GroupServe, local cx.Node, addr string) Gr182Took {
	mut srv := &StoreXspServer{
		mu:     sync.new_mutex()
		groups: gs
		ctx:    ServeContext{
			mounts: {
				'm': local
			}
		}
	}
	mut c := gr182_principal_conn(mut srv)
	req := (cx.parse('[erase hash="${addr}" authority="gdpr-17" request="req-182"]') or {
		panic('req')
	}).elements[0].element()
	srv.mu.lock()
	sx_dispatch_verb_locked(mut srv, mut c, 3, req)
	srv.mu.unlock()
	mut b := []u8{}
	for _ in 0 .. 3000 {
		if sx_out_try_pop(c, mut b) {
			a := b.bytestr()
			return Gr182Took{a, !a.contains('erase-result')}
		}
		time.sleep(10 * time.millisecond)
	}
	panic('the erase answered nothing in 30 s')
}

// rows 3 and 4: a SQL write over pgwire (the listener's write path)
fn gr182_pg(local cx.Node, q string) Gr182Took {
	mut s := PgSession{
		local: local
		mount: 'm'
		user:  'alice'
	}
	tag, perr := pg_write(mut s, q, []?string{}, []int{})
	if m := perr {
		return Gr182Took{'ERR ' + m.bytestr().replace('\0', '|'), true}
	}
	return Gr182Took{tag, false}
}

// row 5: the store-sql builtin's write on the mount's handle
fn gr182_sql_builtin(local cx.Node, q string) Gr182Took {
	r := store_sql_write_builtin([local, cx.mk_string(q),
		cx.mk_map([cx.mk_entry('writer', cx.mk_string('principal:alice'))])], q)
	return Gr182Took{render_canonical(r), is_err_value(r)}
}

// rows 6 and 7: the profile delete — the gRPC adapter's Delete request through the profile core
fn gr182_profile(local cx.Node, addr string) Gr182Took {
	r := svc_profile_route(grpc_synth_req('delete', '', '', {
		'hash': addr
	}, '', ''), local)
	a := render_canonical(r)
	return Gr182Took{a, !a.contains('status="200"') && !a.contains('status=200')}
}

fn gr182_hash_in(mut gs GroupServe, addr string) bool {
	ms := store_lookup(gr182_sid(mut gs)) or { return false }
	return addr in ms.erased
}

fn gr182_case(lane bool, path string) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gr182_root('${path}_${if lane { 'on' } else { 'off' }}')
	mut s1, local := gr182_serving(root)
	mut h1 := s1.host
	defer {
		h1.stop()
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut v2 := gr182_voter(root, 2)
	mut v3 := gr182_voter(root, 3)
	mut v4 := gr182_voter(root, 4)
	addr := gr182_append(mut s1, 1, gr182_marker)
	for i in 2 .. 6 {
		gr182_append(mut s1, i, 'v${i}')
	}
	mut at2 := gr182_catch_up(mut v2, root, 0)
	img_before := s1.image('g')
	t3 := gr182_take(mut v3, mut s1, img_before)
	assert t3 == '', 'voter 3 before the removal: ${t3}'
	mut voters := [s1, v2, v3, v4]
	for i in 0 .. 3 {
		mut gs := voters[i]
		name := 'voter ${i + 1}'
		pre := gr182_reads(mut gs, name, addr)
		assert pre.any(it.contains('answers its event')), '${name} reads the payload before the removal: ${pre}'
	}
	assert gr182_scan('${root}/v1').len > 0 && gr182_scan('${root}/v2').len > 0, 'the scan sees the payload'
	n0 := gr182_log_last(root)
	took := match path {
		'erase' { gr182_erase(mut s1, local, addr) }
		'sql-delete' { gr182_pg(local, "DELETE FROM fact WHERE k = '${gr182_marker}'") }
		'sql-update' { gr182_pg(local, "UPDATE fact SET n = '9' WHERE k = '${gr182_marker}'") }
		'sql-builtin' { gr182_sql_builtin(local, "DELETE FROM fact WHERE k = '${gr182_marker}'") }
		'profile' { gr182_profile(local, addr) }
		else { panic('path ${path}') }
	}
	n1 := gr182_log_last(root)
	println('GR-182 lane=${lane} ${path}: answered ${took.answer.limit(400)} (refused=${took.refused}; group log ${n0} -> ${n1})')
	mut wrong := []string{}
	if took.refused {
		// bar 3 (b): refused before anything was written, the error names delete-doc
		if !took.answer.contains('delete-doc') {
			wrong << 'refused with an error that does not name delete-doc: ${took.answer}'
		}
		if n1 != n0 {
			wrong << 'the refusal moved the group log from ${n0} to ${n1}'
		}
		pre := gr182_reads(mut s1, 'voter 1', addr)
		if !pre.any(it.contains('answers its event')) {
			wrong << 'the refusal left the serving node without the payload: ${pre}'
		}
		assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }} ${path}:\n  ${wrong.join('\n  ')}'
		return
	}
	// bar 3 (a): the removal travelled the group log to every voter
	if n1 != n0 + 1 {
		wrong << 'answered with the group log at ${n1}, ${i64(n1) - i64(n0)} past ${n0} (want one entry, committed before the answer)'
	}
	at2 = gr182_catch_up(mut v2, root, at2)
	gr182_catch_up(mut v3, root, img_before.index)
	img_after := s1.image('g')
	// a voter that comes up from an image after the removal installs it
	t4 := gr182_take(mut v4, mut s1, img_after)
	if t4 != '' {
		wrong << 'voter 4: ${t4}'
	}
	for i in 0 .. 4 {
		mut gs := voters[i]
		name := 'voter ${i + 1}'
		wrong << gr182_reads(mut gs, name, addr)
		// the erase records its tombstone on every voter that applied the log
		if path == 'erase' && i < 3 && !gr182_hash_in(mut gs, addr) {
			wrong << '${name}: no [erased] tombstone for the address'
		}
		gr182_compact(mut gs)
		hits := gr182_scan('${root}/v${i + 1}')
		println('GR-182 lane=${lane} ${path} ${name}: ${hits.len} marker hits after the compaction ${hits}')
		if hits.len > 0 {
			wrong << '${name}: the payload is on disk after the compaction: ${hits}'
		}
	}
	lhits := gr182_log_hits(root)
	println('GR-182 lane=${lane} ${path} group log: ${lhits.len} marker hits ${lhits}')
	if lhits.len > 0 {
		wrong << 'the serving node\'s group log holds the removed event: ${lhits}'
	}
	if path == 'erase' {
		// a retried erase dedups and proposes nothing
		again := gr182_erase(mut s1, local, addr)
		n2 := gr182_log_last(root)
		if !again.answer.contains('deduped=true') {
			wrong << 'a second erase: ${again.answer}'
		}
		if n2 != n1 {
			wrong << 'the retried erase moved the group log from ${n1} to ${n2}'
		}
	}
	assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }} ${path}: answered ${took.answer} on a group-served mount and did not reach every voter:\n  ${wrong.join('\n  ')}'
}

fn test_the_wire_erase_on_a_group_erases_on_every_voter_lane_off() {
	gr182_case(false, 'erase')
}

fn test_the_wire_erase_on_a_group_erases_on_every_voter_lane_on() {
	gr182_case(true, 'erase')
}

fn test_a_sql_delete_over_pgwire_on_a_group_lane_off() {
	gr182_case(false, 'sql-delete')
}

fn test_a_sql_delete_over_pgwire_on_a_group_lane_on() {
	gr182_case(true, 'sql-delete')
}

fn test_a_sql_update_over_pgwire_on_a_group_lane_off() {
	gr182_case(false, 'sql-update')
}

fn test_a_sql_update_over_pgwire_on_a_group_lane_on() {
	gr182_case(true, 'sql-update')
}

fn test_the_store_sql_builtin_delete_on_a_group_lane_off() {
	gr182_case(false, 'sql-builtin')
}

fn test_the_store_sql_builtin_delete_on_a_group_lane_on() {
	gr182_case(true, 'sql-builtin')
}

fn test_the_profile_and_grpc_delete_on_a_group_lane_off() {
	gr182_case(false, 'profile')
}

fn test_the_profile_and_grpc_delete_on_a_group_lane_on() {
	gr182_case(true, 'profile')
}
