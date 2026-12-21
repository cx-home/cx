module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import compress.deflate
import cx
import cxstore
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/184 bar 1: a voter's apply of the wire's
// erase on a group (cx-platform-store#182, [payload-erase hash= tombstone=]) that fails half
// way. The erase's flush on voter 2 fails once (the store's test seam, MemStore.fail_flush_once:
// the T + E records and the group's deleted-list and applied-index writes it held are dropped,
// as a failed write drops them); the entry is applied again in the same process; then voter 2
// restarts (its journal and store closed and opened again from disk) and catches up from the
// group log past the applied index it holds on disk. Every voter — the serving node, voter 2,
// voter 3 following the log, voter 4 installed from an image after the erase — must then answer
// the address as the serving node does (its [erased] tombstone), and hold no marker bytes after
// its compaction. Lane off and on, on the pack store (file://'s default) and on the flat log
// (model document). The 182 rig (four voters).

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

const ge184_marker = 'GEV184mk2Pn'

fn ge184_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_ge184_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
fn ge184_serving(root string) (&GroupServe, cx.Node) {
	return ge184_serving_at(root, .full)
}

fn ge184_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node) {
	local := store_open_impl('file://${root}/v1', '', '', false, true, ge184_opts(root))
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

struct Ge184Null {}

fn (mut n Ge184Null) send(to u32, payload []u8) {}

@[heap]
struct Ge184Disk {
mut:
	data []u8
}

fn (mut d Ge184Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Ge184Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Ge184Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Ge184Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Ge184Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store
fn ge184_voter(root string, id u32) &GroupServe {
	mut h := group_host_open_on(id, &Ge184Disk{}, GrpCfg{}, Ge184Null{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('file://${root}/v${id}', '', '', false, true, ge184_opts(root))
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
fn ge184_catch_up(mut gs GroupServe, root string, from u64) u64 {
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

fn ge184_append(mut gs GroupServe, i int, val string) string {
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
fn ge184_delete(mut gs GroupServe, local cx.Node, addr string) string {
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

fn ge184_journal(mut gs GroupServe) cx.Node {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.attach() or { panic(err) }
}

fn ge184_sid(mut gs GroupServe) int {
	j, _, ok := jrn_get_open(ge184_journal(mut gs))
	assert ok
	return j.store_id
}

// what voter `name` answers for the deleted payload: its text by address, seq 1's event
// (journal-read on stream s1), verify's valid
fn ge184_reads(mut gs GroupServe, name string, addr string) []string {
	jh := ge184_journal(mut gs)
	sid := ge184_sid(mut gs)
	mut out := []string{}
	// the journal's read of a payload by its address (a document, or a laned frame)
	text, found, _ := jrn_store_get_doc_text_err(sid, addr)
	if found && text.contains(ge184_marker) {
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
fn ge184_scan(root string) []string {
	mut hits := []string{}
	for p in os.walk_ext(root, '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		raw := os.read_bytes(p) or {
			hits << 'unreadable:${p}'
			continue
		}
		hits << ge184_scan_bytes(raw, 'file:${p}')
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
				hits << ge184_scan_bytes(obj, 'object:${p}:${h.hex()}')
			}
			rd.close()
		}
	}
	return hits
}

fn ge184_scan_bytes(b []u8, where string) []string {
	mut hits := []string{}
	if b.bytestr().contains(ge184_marker) {
		hits << where
	}
	magic := jrun_blob_magic.bytes()
	mut at := 0
	for at + magic.len + 3 < b.len {
		idx := ge184_index(b, magic, at)
		if idx < 0 {
			break
		}
		at = idx + 1
		if b[idx + magic.len] != jrun_form_zlib {
			continue
		}
		r := deflate.decompress_raw_with_consumed(b[idx + magic.len + 3..]) or { continue }
		if r.decoded.bytestr().contains(ge184_marker) {
			hits << 'zrun:${where}@${idx}'
		}
	}
	return hits
}

fn ge184_index(b []u8, pat []u8, from int) int {
	for i in from .. b.len - pat.len + 1 {
		if b[i] == pat[0] && b[i..i + pat.len] == pat {
			return i
		}
	}
	return -1
}

// the store model of every voter of the case (written by ge184_case beside the stores):
// '' the pack store (file://'s default), 'document' the flat log (MemStore.backend 'file')
fn ge184_opts(root string) map[string]string {
	m := (os.read_file(os.join_path(root, 'model')) or { '' }).trim_space()
	if m == '' {
		return map[string]string{}
	}
	return {
		'model': m
	}
}

fn ge184_compact(mut gs GroupServe) {
	mut ms := store_lookup(ge184_sid(mut gs)) or { panic('store') }
	if ms.backend == 'file' {
		// the flat log: its compaction is the whole-snapshot rewrite (a T record's document
		// leaves the file)
		if g_jrn_run_lane {
			store_jrun_seal(mut ms) or { println('GE-184 flat seal: ${err.msg()}') }
		}
		store_persist(mut ms) or { panic('persist: ${err.msg()}') }
		return
	}
	if g_jrn_run_lane {
		// lane on: the store's own cycle before the fold — the runs sealed (an erased frame
		// is sealed in #176's erased form) and the active log rotated (the run records it
		// held are not carried), as journal_run_erase_disk_176 (b) reads it
		store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
		store_cxpack_seal_log(mut ms) or { panic('rotation: ${err.msg()}') }
	}
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
}

// ge184_take — a voter catching up from the serving node's image (GroupServe.image, as
// GroupHost's install takes it): each head's stream taken from the leaseholder's journal,
// byte-identical, with the payloads the leaseholder's store still holds (grp_take_stream)
fn ge184_take(mut v GroupServe, mut s1 GroupServe, img GrpSnapshot) string {
	doc := cx.parse(img.data.bytestr()) or { panic('image: ${err}') }
	src := ge184_journal(mut s1)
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
fn ge184_log_last(root string) u64 {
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
fn ge184_log_hits(root string) []string {
	mut hits := []string{}
	mhex := ge184_marker.bytes().hex()
	for p in os.walk_ext(os.join_path(root, 'log'), '', hidden: true) {
		if os.is_dir(p) {
			continue
		}
		b := (os.read_bytes(p) or { []u8{} }).bytestr()
		if b.contains(ge184_marker) {
			hits << 'raw:${p}'
		}
		if b.contains(mhex) || b.to_lower().contains(mhex) {
			hits << 'hex:${p}'
		}
	}
	return hits
}


// a removal path: what it answers, and whether that answer is a refusal
struct Ge184Took {
	answer  string
	refused bool
}

fn ge184_principal_conn(mut srv StoreXspServer) &SxConn {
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
fn ge184_erase(mut gs GroupServe, local cx.Node, addr string) Ge184Took {
	mut srv := &StoreXspServer{
		mu:     sync.new_mutex()
		groups: gs
		ctx:    ServeContext{
			mounts: {
				'm': local
			}
		}
	}
	mut c := ge184_principal_conn(mut srv)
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
			return Ge184Took{a, !a.contains('erase-result')}
		}
		time.sleep(10 * time.millisecond)
	}
	panic('the erase answered nothing in 30 s')
}


fn ge184_hash_in(mut gs GroupServe, addr string) bool {
	ms := store_lookup(ge184_sid(mut gs)) or { return false }
	return addr in ms.erased
}

// the text a voter's store answers for the address ('<absent>' when none)
fn ge184_text(mut gs GroupServe, addr string) string {
	t, found, _ := jrn_store_get_doc_text_err(ge184_sid(mut gs), addr)
	return if found { t } else { '<absent>' }
}

// voter `id` restarted: its journal and its store closed, then opened again from disk
fn ge184_restart(mut gs GroupServe, root string, id u32) &GroupServe {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	if gj.open {
		journal_stdlib_builtin('journal-close', [gj.handle]) or { cx.mk_null() }
		gj.open = false
	}
	store_stdlib_builtin('store-close', [gj.local]) or { cx.mk_null() }
	gj.mu.unlock()
	return ge184_voter(root, id)
}

// the group log's [payload-erase] entry after index `from`
fn ge184_erase_entry(root string, from u64) GrpEntry {
	logs := grp_log_read(os.join_path(root, 'log', 'group.log')) or { panic(err) }
	rest := logs['g'] or { panic('the log holds no group g') }
	for e in rest.log {
		if e.index > from && e.kind == .data && grp_is_payload_erase(e.data) {
			return e
		}
	}
	panic('no [payload-erase] entry after ${from}')
}

fn ge184_case(lane bool, model string, fault string) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := ge184_root('${if lane { 'on' } else { 'off' }}${model}${fault}')
	os.write_file(os.join_path(root, 'model'), model) or { panic(err) }
	mut s1, local := ge184_serving(root)
	mut h1 := s1.host
	defer {
		h1.stop()
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut v2 := ge184_voter(root, 2)
	mut v3 := ge184_voter(root, 3)
	mut v4 := ge184_voter(root, 4)
	addr := ge184_append(mut s1, 1, ge184_marker)
	for i in 2 .. 6 {
		ge184_append(mut s1, i, 'v${i}')
	}
	at := ge184_catch_up(mut v2, root, 0)
	ge184_catch_up(mut v3, root, 0)
	took := ge184_erase(mut s1, local, addr)
	assert took.answer.contains('erased=true'), 'the serving node erases: ${took.answer}'
	e := ge184_erase_entry(root, at)
	// voter 2 applies the erase with its flush failing once, then the same entry again
	mut ms2 := store_lookup(ge184_sid(mut v2)) or { panic('store 2') }
	mut failed := false
	mut first := ''
	if fault == 'laned' {
		// the laned erase's write fails (the run store's seam, journal_run_erase.v), on voter
		// 2's first apply only (RULING design-store151q 18:06 ET 12-10)
		g_jrun_erase_write_fail = true
		first = v2.apply('g', e)
		g_jrun_erase_write_fail = false
		failed = first.contains('err')
	} else {
		ms2.fail_flush_once = true
		first = v2.apply('g', e)
		failed = ms2.fail_flush_once == false
	}
	again := v2.apply('g', e)
	println('GE-184 lane=${lane} model=${model} fault=${fault} voter 2: the apply with its ${fault} write failing answered ${first.limit(200)} (the seam fired: ${failed}); applied again: ${again.limit(200)}')
	assert failed, 'the ${fault} failure was not reached by the apply: ${first}'
	ge184_catch_up(mut v3, root, at)
	t4 := ge184_take(mut v4, mut s1, s1.image('g'))
	// voter 2 restarts and catches up from the group log past the applied index it holds on disk
	v2 = ge184_restart(mut v2, root, 2)
	a2 := v2.applied_index('g')
	ge184_catch_up(mut v2, root, a2)
	println('GE-184 lane=${lane} model=${model} voter 2 restarted at applied index ${a2} (the erase is entry ${e.index})')
	mut wrong := []string{}
	if t4 != '' {
		wrong << 'voter 4: ${t4}'
	}
	want := ge184_text(mut s1, addr)
	mut voters := [s1, v2, v3, v4]
	for i in 0 .. 4 {
		mut gs := voters[i]
		name := 'voter ${i + 1}'
		got := ge184_text(mut gs, addr)
		println('GE-184 lane=${lane} model=${model} ${name}: the address answers ${got.limit(160)}')
		if got != want {
			wrong << '${name}: the address answers ${got.limit(160)}, the serving node ${want.limit(160)}'
		}
		if !ge184_hash_in(mut gs, addr) {
			wrong << '${name}: no [erased] tombstone for the address'
		}
		wrong << ge184_reads(mut gs, name, addr)
		ge184_compact(mut gs)
		hits := ge184_scan('${root}/v${i + 1}')
		println('GE-184 lane=${lane} model=${model} ${name}: ${hits.len} marker hits after the compaction ${hits}')
		if hits.len > 0 {
			wrong << '${name}: the payload is on disk after the compaction: ${hits}'
		}
	}
	assert wrong.len == 0, 'lane ${if lane { 'on' } else { 'off' }} model ${if model == '' { 'pack' } else { model }}: voter 2\'s erase apply failed half way and was applied again; after its restart:\n  ${wrong.join('\n  ')}'
}

fn test_an_erase_apply_that_fails_half_way_is_durable_once_applied_again_lane_off() {
	ge184_case(false, '', 'flush')
}

fn test_an_erase_apply_that_fails_half_way_is_durable_once_applied_again_lane_on() {
	ge184_case(true, '', 'flush')
}

// the flat log (model document): its flush writes only the records the apply held, which a
// failed flush drops
fn test_an_erase_apply_that_fails_half_way_on_a_flat_store_lane_off() {
	ge184_case(false, 'document', 'flush')
}

fn test_an_erase_apply_that_fails_half_way_on_a_flat_store_lane_on() {
	ge184_case(true, 'document', 'flush')
}

// the fault the issue names: the laned erase's write fails on voter 2 (run store on, the pack
// store), the entry applied again with it off, voter 2 restarted
fn test_an_erase_apply_whose_laned_erase_fails_is_durable_once_applied_again() {
	ge184_case(true, '', 'laned')
}
