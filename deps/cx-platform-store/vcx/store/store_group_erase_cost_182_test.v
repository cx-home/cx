module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync
import time

// https://github.com/cx-home/cx-platform-store/issues/182 bar 4: the wire's erase on a group (it
// travels the group log as one [payload-erase] entry, store_group_delete.v) — its cost on the
// serving node and on a voter's apply at three sizes, the group log's cut and rewrite included,
// and the erase of a sealed first payload. The rig is 179's cost test (its watchdog too).

const gc182_marker = 'GRV182mk4Wx'

fn gc182_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_gc182_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// voter 1: the serving node — the daemon's group path, its log at <root>/log
fn gc182_serving(root string) (&GroupServe, cx.Node) {
	return gc182_serving_at(root, .full)
}

fn gc182_serving_at(root string, dur cxstore.Durability) (&GroupServe, cx.Node) {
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

struct Gc182Null {}

fn (mut n Gc182Null) send(to u32, payload []u8) {}

@[heap]
struct Gc182Disk {
mut:
	data []u8
}

fn (mut d Gc182Disk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d Gc182Disk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d Gc182Disk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d Gc182Disk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d Gc182Disk) close() {}

// voters 2 and 3: a voter of group g over its own file:// store
fn gc182_voter(root string, id u32) &GroupServe {
	mut h := group_host_open_on(id, &Gc182Disk{}, GrpCfg{}, Gc182Null{}, unsafe { nil }, 1) or {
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
fn gc182_catch_up(mut gs GroupServe, root string, from u64) u64 {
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

fn gc182_append(mut gs GroupServe, i int, val string) string {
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

// the serving node's erase verb (the session principal alice), served as sx_dispatch_locked
// serves it; its answer
fn gc182_erase(mut gs GroupServe, local cx.Node, addr string) string {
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
		principal:   'principal:alice'
	}
	srv.conns[c.id] = c
	req := (cx.parse('[erase hash="${addr}" authority="gdpr-17" request="req-182"]') or {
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

// bar 4 (QUAL-1, as 179's): the erase's cost on a group at three sizes — a journal of n entries
// (8 writers through the serving node), one erase through the serving node (its wall, the
// propose and the serving node's apply), and voter 2's apply of the erase entry after it caught
// up. Lane off, the erase is a document's tombstone on each voter: its cost must not grow with
// the journal (bound: the 64x row within 4x the 1x row + 20 ms). Lane on, the laned payload's
// erasure is delete-doc's (#176's first-miss bound, read there); the rows are printed here.
fn gc182_cost_row(lane bool, n int) (f64, f64) {
	return gc182_row(lane, n, false)
}

// gc182_row — `first`: the marker is the stream's FIRST payload, the fill goes to the same
// stream after it, and every run of the serving node and of voter 2 is sealed before the
// erase (179's regression arm, JUDGED design-store151o 12:53 ET 12-10 (3), for the erase)
fn gc182_row(lane bool, n int, first bool) (f64, f64) {
	caps_set_all()
	g_jrn_run_lane = lane
	root := gc182_root('cost${n}${lane}${first}')
	mut s1, local := gc182_serving_at(root, .nosync)
	mut h1 := s1.host
	defer {
		h1.stop()
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	mut first_addr := ''
	if first {
		first_addr = gc182_append(mut s1, 0, gc182_marker)
	}
	mut ths := []thread{}
	for w in 0 .. 8 {
		ths << spawn fn [mut h1, w, n, first] () {
			for i in 0 .. n / 8 {
				ev := cx.parse('[fact w="${w}" i="${i}" pad="${'x'.repeat(200)}"]') or {
					panic('ev')
				}
				attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('alice')),
					cx.mk_entry('authority', cx.mk_string('test')),
					cx.mk_entry('stream', cx.mk_string(if first { 's1' } else { 'w${w}' }))])
				data :=
					'[journal-append group=g tenant=t [event::bytes 0x${sxj_image(ev.elements[0])}] [attribution::bytes 0x${sxj_image(attr)}]]'.bytes()
				h1.propose_stamped('g', data, 60 * time.second, GrpHlc{}) or { panic(err) }
			}
		}()
	}
	ths.wait()
	eprintln('ERASE-182 lane=${lane} n=${n} filled at ${time.now().format_ss()}')
	// the erased payload is the newest
	addr := if first { first_addr } else { gc182_append(mut s1, 0, gc182_marker) }
	mut v2 := gc182_voter(root, 2)
	at := gc182_catch_up(mut v2, root, 0)
	if first {
		gc182_seal(mut s1)
		gc182_seal(mut v2)
	}
	t0 := time.now()
	ans := gc182_erase(mut s1, local, addr)
	serve_ms := f64(time.since(t0).microseconds()) / 1000.0
	assert ans.contains('erased=true'), 'erase at n=${n}: ${ans}'
	logs := grp_log_read(os.join_path(root, 'log', 'group.log')) or { panic(err) }
	rest := logs['g'] or { panic('no g') }
	mut apply_ms := 0.0
	for e in rest.log {
		if e.index <= at || e.kind != .data || e.data.len == 0 {
			continue
		}
		t1 := time.now()
		r := v2.apply('g', e)
		apply_ms += f64(time.since(t1).microseconds()) / 1000.0
		assert r == 'true', 'voter 2 applies the erase at n=${n}: ${r}'
	}
	if first {
		t1, _, _ := jrn_store_get_doc_text_err(gc182_sid(mut s1), addr)
		assert !t1.contains(gc182_marker), 'the serving node reads the first payload after the erase: ${t1}'
		t2, _, _ := jrn_store_get_doc_text_err(gc182_sid(mut v2), addr)
		assert !t2.contains(gc182_marker), 'voter 2 reads the first payload after the erase: ${t2}'
	}
	println('ERASE-182 lane=${lane} first=${first} entries=${n + 1} serving-erase-ms=${serve_ms:.2f} voter-apply-ms=${apply_ms:.2f}')
	return serve_ms, apply_ms
}

fn test_the_erase_on_a_group_costs_the_same_at_three_sizes() {
	spawn fn () {
		time.sleep(600 * time.second)
		eprintln('ERASE-182 WATCHDOG: a row did not end in 600 s')
		exit(3)
	}()
	sizes := [1000, 8000, 64000]
	mut rows := [][]f64{}
	for n in sizes {
		s, a := gc182_cost_row(false, n)
		rows << [s, a]
	}
	for n in sizes {
		gc182_cost_row(true, n)
	}
	for k in 0 .. 2 {
		assert rows[2][k] <= 4.0 * rows[0][k] + 20.0, 'lane off: the erase grows with the journal (${if k == 0 {
			'serving'
		} else {
			'voter apply'
		}} ms at ${sizes}: ${rows.map(it[k])})'
	}
}

fn gc182_sid(mut gs GroupServe) int {
	mut gj := gs.journals['g'] or { panic('no journal g') }
	gj.mu.@lock()
	jh := gj.attach() or { panic(err) }
	gj.mu.unlock()
	j, _, ok := jrn_get_open(jh)
	assert ok
	return j.store_id
}

// every run of the voter's store sealed (lane on; lane off seals nothing)
fn gc182_seal(mut gs GroupServe) {
	mut ms := store_lookup(gc182_sid(mut gs)) or { panic('store') }
	store_jrun_seal(mut ms) or { panic('seal: ${err.msg()}') }
}

// 179's regression arm for the erase: the stream's first payload, wholly sealed, 8,000 appends
// after it -> erased=true on the serving node, voter 2 applies it, both read it erased; lane on
// and off
fn test_the_erase_of_a_sealed_first_payload_on_a_group() {
	spawn fn () {
		time.sleep(600 * time.second)
		eprintln('ERASE-182 WATCHDOG: the first-payload arm did not end in 600 s')
		exit(3)
	}()
	for lane in [false, true] {
		gc182_row(lane, 8000, true)
	}
}
