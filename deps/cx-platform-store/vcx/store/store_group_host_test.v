module store

import os
import sync
import time

// cx-private#784 S2: a node's group host (store_group_host.v) — three hosts
// in one process over an in-process network, each with its own group log on
// disk: a leaseholder is elected, proposals from many threads apply in the
// same order everywhere, a stopped leaseholder is replaced and catches up
// from its log when it comes back, and the log replays across a reopen.

@[heap]
struct HostNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	cut   map[u32]bool
}

struct HostLink {
	from u32
mut:
	net &HostNet
}

fn (mut t HostLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	if t.net.cut[to] || t.net.cut[t.from] {
		t.net.mu.unlock()
		return
	}
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

// what a host's state machine holds (it survives the host's stop, as a store does)
@[heap]
struct HostApplied {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []string
}

fn (a &HostApplied) snapshot() []string {
	a.mu.@lock()
	defer {
		a.mu.unlock()
	}
	return a.data.clone()
}

fn (mut a HostApplied) add(s string) string {
	a.mu.@lock()
	a.data << s
	n := a.data.len
	a.mu.unlock()
	return 'applied ${n}'
}

fn host_root(tag string, id u32) string {
	return os.join_path(os.temp_dir(), 'cx_grp_host_${tag}_${os.getpid()}', 'n${id}')
}

fn host_start(mut net HostNet, tag string, id u32, apply GroupApplyFn, applied u64) &GroupHost {
	mut h := group_host_open(id, host_root(tag, id), GrpCfg{}, HostLink{
		from: id
		net:  net
	}, apply) or { panic(err) }
	h.add_group('g', [u32(1), 2, 3], applied)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn host_leaseholder(mut net HostNet, wait_ms int) u32 {
	for _ in 0 .. wait_ms / 10 {
		net.mu.@lock()
		ids := net.hosts.keys()
		net.mu.unlock()
		for id in ids {
			net.mu.@lock()
			mut h := net.hosts[id] or {
				net.mu.unlock()
				continue
			}
			net.mu.unlock()
			if net.cut[id] {
				continue
			}
			st := h.status('g') or { continue }
			if st.leaseholder {
				return id
			}
		}
		time.sleep(10 * time.millisecond)
	}
	return 0
}

fn test_three_hosts_replicate_proposals_in_one_order() {
	tag := 'order'
	defer {
		os.rmdir_all(os.join_path(os.temp_dir(), 'cx_grp_host_${tag}_${os.getpid()}')) or {}
	}
	mut net := &HostNet{}
	mut apps := []&HostApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &HostApplied{}
		apps << a
		host_start(mut net, tag, id, fn [mut a] (group string, e GrpEntry) string {
			return a.add(e.data.bytestr())
		}, 0)
	}
	lh := host_leaseholder(mut net, 3000)
	assert lh != 0, 'a leaseholder within 3 s'
	mut leader := net.hosts[lh] or { panic('') }
	mut ths := []thread int{}
	for w in 0 .. 8 {
		ths << spawn fn [mut leader, w] () int {
			mut ok := 0
			for i in 0 .. 40 {
				leader.propose('g', 'w${w}-${i}'.bytes(), 5 * time.second) or { continue }
				ok++
			}
			return ok
		}()
	}
	oks := ths.wait()
	mut total := 0
	for o in oks {
		total += o
	}
	assert total == 320, 'acknowledged ${total} of 320'
	// every host applies the same 320 entries in the same order
	for _ in 0 .. 300 {
		if apps.all(it.snapshot().len == 320) {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	want := apps[0].snapshot()
	assert want.len == 320
	for a in apps {
		assert a.snapshot() == want
	}
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		h.stop()
	}
}

fn test_a_stopped_leaseholder_is_replaced_and_catches_up_from_its_log() {
	tag := 'restart'
	defer {
		os.rmdir_all(os.join_path(os.temp_dir(), 'cx_grp_host_${tag}_${os.getpid()}')) or {}
	}
	mut net := &HostNet{}
	mut apps := map[u32]&HostApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &HostApplied{}
		apps[id] = a
		host_start(mut net, tag, id, fn [mut a] (group string, e GrpEntry) string {
			return a.add(e.data.bytestr())
		}, 0)
	}
	lh := host_leaseholder(mut net, 3000)
	assert lh != 0
	mut leader := net.hosts[lh] or { panic('') }
	for i in 0 .. 50 {
		leader.propose('g', 'a${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	// the leaseholder stops; its applied count is what its store holds
	st := leader.status('g') or { panic('') }
	leader.stop()
	net.mu.@lock()
	net.cut[lh] = true
	net.hosts.delete(lh)
	net.mu.unlock()
	t0 := time.now()
	lh2 := host_leaseholder(mut net, 3000)
	assert lh2 != 0 && lh2 != lh, 'a new leaseholder'
	took := time.since(t0)
	assert took < 2 * time.second, 'replaced in ${took}'
	mut l2 := net.hosts[lh2] or { panic('') }
	for i in 0 .. 50 {
		l2.propose('g', 'b${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	// it comes back from its own log and catches up
	net.mu.@lock()
	net.cut.delete(lh)
	net.mu.unlock()
	mut back := apps[lh] or { panic('') }
	host_start(mut net, tag, lh, fn [mut back] (group string, e GrpEntry) string {
		return back.add(e.data.bytestr())
	}, st.applied)
	for _ in 0 .. 300 {
		if back.snapshot().len == 100 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	other := apps[lh2] or { panic('') }
	assert back.snapshot() == other.snapshot(), 'the restarted host applied the same 100'
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		h.stop()
	}
}

fn test_the_group_log_replays_hard_state_cuts_and_entries() {
	path := os.join_path(os.temp_dir(), 'cx_grp_log_${os.getpid()}.log')
	defer {
		os.rm(path) or {}
	}
	mut rec := []u8{}
	e := fn (t u64, i u64, d string) GrpEntry {
		return GrpEntry{
			term:  t
			index: i
			kind:  .data
			data:  d.bytes()
		}
	}
	grp_log_record(mut rec, grp_rec_hard('g', GrpHard{ term: 3, vote: 2 }))
	for i in 1 .. 5 {
		grp_log_record(mut rec, grp_rec_entry('g', e(3, u64(i), 'x${i}')))
	}
	grp_log_record(mut rec, grp_rec_cut('g', 3))
	grp_log_record(mut rec, grp_rec_entry('g', e(4, 3, 'y3')))
	grp_log_record(mut rec, grp_rec_hard('g', GrpHard{ term: 4, vote: 0 }))
	grp_log_record(mut rec, grp_rec_entry('h', e(1, 1, 'z1')))
	mut whole := grp_log_magic.bytes()
	whole << rec
	// a torn tail: half of one more record
	mut torn := []u8{}
	grp_log_record(mut torn, grp_rec_entry('g', e(4, 4, 'y4')))
	whole << torn[..torn.len / 2]
	os.write_file_array(path, whole) or { panic(err) }
	got := grp_log_read(path) or { panic(err) }
	g := got['g'] or { panic('no g') }
	assert g.hard.term == 4 && g.hard.vote == 0
	assert g.log.len == 3
	assert g.log[2].term == 4 && g.log[2].data == 'y3'.bytes()
	h := got['h'] or { panic('no h') }
	assert h.log.len == 1
	// the wire round-trips a batch
	batch := [
		GrpEnvelope{
			group: 'g'
			msg:   GrpMsg{
				kind:       .append
				from:       1
				to:         2
				term:       9
				prev_index: 4
				prev_term:  8
				commit:     3
				round:      7
				entries:    [e(9, 5, 'q')]
			}
		},
	]
	back := grp_decode_batch(grp_encode_batch(batch)) or { panic(err) }
	assert back.len == 1 && back[0].group == 'g' && back[0].msg.term == 9
		&& back[0].msg.entries[0].data == 'q'.bytes() && back[0].msg.round == 7
}

// window 6 (distributed_store.md §5.2 Leaseholder transfer): a batch with a
// timeout-now or a transfer's vote request is written v4 and keeps both; a
// batch without them stays v3, which a daemon not yet upgraded reads
fn test_the_group_batch_carries_a_transfer_and_stays_v3_without_one() {
	vote := GrpEnvelope{
		group: 'g'
		msg:   GrpMsg{
			kind:       .vote
			from:       2
			to:         3
			term:       8
			last_index: 5
			last_term:  7
			transfer:   true
		}
	}
	resp := GrpEnvelope{
		group: 'g'
		msg:   GrpMsg{
			kind:    .vote_resp
			from:    3
			to:      2
			term:    8
			granted: true
		}
	}
	tn := GrpEnvelope{
		group: 'h'
		msg:   GrpMsg{
			kind: .timeout_now
			from: 1
			to:   2
			term: 7
		}
	}
	b4 := grp_encode_batch([vote, resp, tn])
	assert b4[4] == 4
	back := grp_decode_batch(b4) or { panic(err) }
	assert back.len == 3
	assert back[0].msg.kind == .vote && back[0].msg.transfer && !back[0].msg.granted
		&& back[0].msg.last_index == 5 && back[0].msg.last_term == 7
	assert back[1].msg.kind == .vote_resp && back[1].msg.granted && !back[1].msg.transfer
	assert back[2].group == 'h' && back[2].msg.kind == .timeout_now && back[2].msg.from == 1
		&& back[2].msg.to == 2 && back[2].msg.term == 7
	// without a transfer the batch is v3, its granted byte 0 or 1
	b3 := grp_encode_batch([resp])
	assert b3[4] == 3
	back3 := grp_decode_batch(b3) or { panic(err) }
	assert back3[0].msg.granted && !back3[0].msg.transfer
	// a v3 batch whose granted byte has the transfer bit is not a transfer
	mut forged := b3.clone()
	// the flags byte of the only message: after the head, the count, the
	// group, the kind, from, to, term, last_index and last_term
	at := 5 + 4 + 8 + 8 + 4 + 8 + 8 + 8 + 4 + (4 + 1) + 1 + 4 + 4 + 8 + 8 + 8
	assert forged[at] == 1
	forged[at] = 3
	back3f := grp_decode_batch(forged) or { panic(err) }
	assert !back3f[0].msg.transfer && !back3f[0].msg.granted
	// a version past 4 is refused
	mut v5 := b4.clone()
	v5[4] = 5
	if _ := grp_decode_batch(v5) {
		assert false, 'a v5 batch is refused'
	}
}

// window 7 (distributed_store.md §5.2 Mixed versions): the versions a
// group's log records are read back at open — the newest any entry names
// (what a daemon checks against its build before it starts) and the newest
// one applied (the group's version) — and an entry that is not a version
// entry names none
fn test_the_group_log_gives_back_the_versions_it_records() {
	root := host_root('ver', 1)
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(os.dir(root)) or {}
	}
	conf := GrpConf{
		voters: [u32(1), 2, 3]
	}
	mut rec := []u8{}
	grp_log_record(mut rec, grp_rec_hard('g', GrpHard{ term: 2, vote: 1 }))
	grp_log_record(mut rec, grp_rec_entry('g', GrpEntry{ term: 2, index: 1, kind: .noop, conf: conf }))
	grp_log_record(mut rec, grp_rec_entry('g', GrpEntry{
		term:  2
		index: 2
		kind:  .config
		data:  '[group-version v=6]'.bytes()
		conf:  conf
	}))
	grp_log_record(mut rec, grp_rec_entry('g', GrpEntry{
		term:  2
		index: 3
		kind:  .config
		data:  '[group-version v="7"]'.bytes()
		conf:  conf
	}))
	mut whole := grp_log_magic.bytes()
	whole << rec
	os.write_file_array(os.join_path(root, 'group.log'), whole) or { panic(err) }
	mut net := &HostNet{}
	mut h := group_host_open(1, root, GrpCfg{}, HostLink{
		from: 1
		net:  net
	}, fn (g string, e GrpEntry) string {
		return ''
	}) or { panic(err) }
	// applied through 2: version 6 is the group's, 7 is in the log past it
	h.add_group('g', [u32(1), 2, 3], 2)
	assert h.newest_log_version('g') == 7
	assert h.group_version('g') == 6
	if _ := grp_version_of('[voters [voter id=1]]'.bytes()) {
		assert false, 'a voters entry names no version'
	}
	if _ := grp_version_of('[group-version v=0]'.bytes()) {
		assert false, 'version 0 is none'
	}
	assert grp_proto_version < h.newest_log_version('g'), 'a build of version 6 does not start on this log'
}

struct HtNull {}

fn (mut n HtNull) send(to u32, payload []u8) {}

@[heap]
struct HtDisk {
mut:
	data []u8
}

fn (mut d HtDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d HtDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d HtDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d HtDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d HtDisk) close() {}

// window 3 (distributed_store.md §5.2, a snapshot): an image the state
// machine installed durably while the power went before the log recorded it
// is the group's start at the next open — and the log records it then, so
// the entries the node appends after the image survive the open after that
// (they were dropped as a gap past the log's older snapshot: host-chaos
// seeds 1102, 3739 and 6158 at 10,000 seeds)
fn test_an_image_the_log_did_not_record_is_recorded_at_open() {
	conf := GrpConf{
		voters: [u32(1), 2, 3]
	}
	mut disk := &HtDisk{
		data: grp_log_magic.bytes()
	}
	// the log: compacted at 10; the state machine: an image at 20
	grp_log_record(mut disk.data, grp_rec_snap('g', GrpSnapshot{ index: 10, term: 1, conf: conf }))
	mut h := group_host_open_on(1, disk, GrpCfg{}, HtNull{}, fn (g string, e GrpEntry) string {
		return ''
	}, 7) or { panic(err) }
	h.add_group_from('g', [u32(1), 2, 3], 20, GrpSnapshot{
		index: 20
		term:  2
		conf:  conf
	}, 0)
	assert h.open_err == ''
	// an entry the node appends after the image, then the next open
	grp_log_record(mut disk.data, grp_rec_entry('g', GrpEntry{
		term:  2
		index: 21
		kind:  .data
		data:  'after'.bytes()
		conf:  conf
	}))
	m, _ := grp_log_parse(disk.data, 'mem') or { panic(err) }
	g := m['g'] or { panic('no g') }
	assert g.snap.index == 20 && g.snap.term == 2, 'the log starts from the image: ${g.snap.index}'
	assert g.log.len == 1 && g.log[0].index == 21, 'the entry after the image survives: ${g.log.map(it.index)}'
}
