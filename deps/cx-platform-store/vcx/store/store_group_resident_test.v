module store

import os
import sync
import time

// distributed_store.md §5.2 The resident log (cx-private#784 M2): a voter's
// group log on media keeps the whole history, but the node keeps only its
// tail in memory — the newest resident_entries entries, at most
// resident_bytes of their data — so a daemon's memory does not grow with the
// entries it holds (it grew ~9 KB an entry: 45 MB at 1,000 pre-copied, 263 MB
// at 20,000, ~930 MB at 100,000). Three hosts in one process over an
// in-process network, each with its own group log on disk and no image
// function (a daemon's journal groups): the released prefix still answers
// every read (a backup's log_entries), a voter cut off past the tail catches
// up from the leaseholder's log, and a restarted voter replays its whole log
// and keeps only the tail.

@[heap]
struct RsNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	cut   map[u32]bool
}

struct RsLink {
	from u32
mut:
	net &RsNet
}

fn (mut t RsLink) send(to u32, payload []u8) {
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

// what a host's state machine applied: each entry's index and data length
// (small, so the heap the test reads is the group log's, not the store's)
@[heap]
struct RsApplied {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []string
	n    int
	bare bool // count only (the heap test)
}

fn (mut a RsApplied) add(e GrpEntry) string {
	a.mu.@lock()
	if !a.bare {
		a.data << '${e.data.len}:${e.data[..12].bytestr()}'
	}
	a.n++
	n := a.n
	a.mu.unlock()
	return 'applied ${n}'
}

fn (a &RsApplied) count() int {
	a.mu.@lock()
	defer {
		a.mu.unlock()
	}
	return a.n
}

fn (a &RsApplied) all() []string {
	a.mu.@lock()
	defer {
		a.mu.unlock()
	}
	return a.data.clone()
}

fn rs_dir(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_grp_res_${tag}_${os.getpid()}')
}

fn rs_start(mut net RsNet, tag string, id u32, mut a RsApplied, keep int, applied u64) &GroupHost {
	mut h := group_host_open_flushed(id, os.join_path(rs_dir(tag), 'n${id}'), GrpCfg{}, .nosync, RsLink{
		from: id
		net:  net
	}, fn [mut a] (group string, e GrpEntry) string {
		return a.add(e)
	}) or { panic(err) }
	h.quiet = true
	h.resident_entries = keep
	h.add_group('g', [u32(1), 2, 3], applied)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn rs_leaseholder(mut net RsNet, wait_ms int) u32 {
	for _ in 0 .. wait_ms / 10 {
		net.mu.@lock()
		ids := net.hosts.keys()
		net.mu.unlock()
		for id in ids {
			if net.cut[id] {
				continue
			}
			net.mu.@lock()
			mut h := net.hosts[id] or {
				net.mu.unlock()
				continue
			}
			net.mu.unlock()
			st := h.status('g') or { continue }
			if st.leaseholder {
				return id
			}
		}
		time.sleep(10 * time.millisecond)
	}
	return 0
}

// an entry's data: its writer and number, then 400 bytes (a journal append's size)
fn rs_data(w int, i int) []u8 {
	mut b := 'w${w:02}-${i:06}-'.bytes()
	b << []u8{len: 400, init: u8(`a` + index % 26)}
	return b
}

// `writers` threads propose `per` entries each at the leaseholder
fn rs_load(mut net RsNet, lh u32, writers int, per int, base int) int {
	mut leader := net.hosts[lh] or { panic('no leaseholder ${lh}') }
	mut ths := []thread int{}
	for w in 0 .. writers {
		ths << spawn fn [mut leader, w, per, base] () int {
			mut ok := 0
			for i in 0 .. per {
				leader.propose('g', rs_data(w, base + i), 10 * time.second) or { continue }
				ok++
			}
			return ok
		}()
	}
	mut total := 0
	for o in ths.wait() {
		total += o
	}
	return total
}

fn rs_wait(apps []&RsApplied, n int, secs int) {
	for _ in 0 .. secs * 100 {
		if apps.all(it.count() >= n) {
			return
		}
		time.sleep(10 * time.millisecond)
	}
}

// the node's resident entries and the index its log starts after
fn rs_resident(mut h GroupHost) (int, u64, u64) {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups['g'] or { return 0, 0, 0 }
	return n.log.len, n.snap_index, n.last_index()
}

fn rs_live() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size) - i64(u.free_bytes)
}

fn rs_stop_all(mut net RsNet) {
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		h.stop()
	}
}

fn test_a_voter_keeps_only_its_logs_tail_in_memory_and_the_log_keeps_the_history() {
	tag := 'tail'
	defer {
		os.rmdir_all(rs_dir(tag)) or {}
	}
	mut net := &RsNet{}
	mut apps := []&RsApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &RsApplied{}
		apps << a
		rs_start(mut net, tag, id, mut a, 64, 0)
	}
	lh := rs_leaseholder(mut net, 3000)
	assert lh != 0, 'a leaseholder within 3 s'
	total := rs_load(mut net, lh, 8, 250, 0)
	assert total == 2000, 'acknowledged ${total} of 2,000'
	rs_wait(apps, 2000, 30)
	want := apps[0].all()
	assert want.len == 2000
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { panic('') }
		res, from, last := rs_resident(mut h)
		// the tail: at most twice resident_entries between two releases
		assert res <= 128, 'node ${id} keeps ${res} of its ${last} entries in memory (resident 64)'
		assert from > 0, 'node ${id} released none of its log'
		// the log keeps every entry: read back, the released prefix and the tail
		// are the history the state machine applied, in order
		ents := h.log_entries('g', 1, last) or { panic('node ${id}: ${err.msg()}') }
		assert ents.len == int(last), 'node ${id}: ${ents.len} entries of ${last}'
		for k, e in ents {
			assert e.index == u64(k + 1), 'node ${id}: entry ${k + 1} read back as ${e.index}'
		}
		got := ents.filter(it.kind == .data).map('${it.data.len}:${it.data[..12].bytestr()}')
		assert got == apps[id - 1].all(), 'node ${id}: the read-back history is the applied one'
	}
	for a in apps {
		assert a.all() == want, 'every voter applied the same 2,000 in the same order'
	}
	rs_stop_all(mut net)
}

// the bound itself: a voter's heap grows by less than 128 bytes an entry
// held (today the log keeps each entry's ~420 bytes of data and its record)
fn test_a_voters_memory_does_not_grow_with_the_entries_it_holds() {
	tag := 'heap'
	defer {
		os.rmdir_all(rs_dir(tag)) or {}
	}
	mut net := &RsNet{}
	mut apps := []&RsApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &RsApplied{
			bare: true
		}
		apps << a
		rs_start(mut net, tag, id, mut a, 64, 0)
	}
	lh := rs_leaseholder(mut net, 3000)
	assert lh != 0
	assert rs_load(mut net, lh, 8, 50, 0) == 400
	rs_wait(apps, 400, 30)
	before := rs_live()
	n := 6000
	assert rs_load(mut net, lh, 8, n / 8, 1000) == n
	rs_wait(apps, 400 + n, 60)
	after := rs_live()
	// three voters in this process (their state machines only count)
	per := (after - before) / i64(3 * n)
	assert per < 128, 'a voter\'s heap grew ${per} bytes an entry held (${(after - before) / 1024} KB for ${n} entries on three voters)'
	rs_stop_all(mut net)
}

fn test_a_voter_cut_off_past_the_tail_catches_up_from_the_leaseholders_log() {
	tag := 'behind'
	defer {
		os.rmdir_all(rs_dir(tag)) or {}
	}
	mut net := &RsNet{}
	mut apps := map[u32]&RsApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &RsApplied{}
		apps[id] = a
		rs_start(mut net, tag, id, mut a, 64, 0)
	}
	lh := rs_leaseholder(mut net, 3000)
	assert lh != 0
	assert rs_load(mut net, lh, 4, 25, 0) == 100
	// a follower is cut off while the group commits 1,500 more: its next
	// entries are far past the leaseholder's resident tail
	off := if lh == 3 { u32(2) } else { u32(3) }
	net.mu.@lock()
	net.cut[off] = true
	net.mu.unlock()
	assert rs_load(mut net, lh, 6, 250, 100) == 1500
	mut leader := net.hosts[lh] or { panic('') }
	_, lfrom, _ := rs_resident(mut leader)
	behind := apps[off] or { panic('') }
	assert u64(behind.count()) < lfrom, 'the cut-off voter is behind the leaseholder\'s released prefix (${behind.count()} applied, released through ${lfrom})'
	net.mu.@lock()
	net.cut.delete(off)
	net.mu.unlock()
	rs_wait([behind], 1600, 60)
	other := apps[lh] or { panic('') }
	assert behind.count() == 1600, 'the voter caught up to ${behind.count()} of 1,600'
	assert behind.all() == other.all(), "it applied the leaseholder's history, in order"
	mut h := net.hosts[off] or { panic('') }
	res, _, _ := rs_resident(mut h)
	assert res <= 128, 'and keeps its tail only (${res})'
	rs_stop_all(mut net)
}

fn test_a_restarted_voter_replays_its_whole_log_and_keeps_the_tail() {
	tag := 'reopen'
	defer {
		os.rmdir_all(rs_dir(tag)) or {}
	}
	mut net := &RsNet{}
	mut apps := map[u32]&RsApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &RsApplied{}
		apps[id] = a
		rs_start(mut net, tag, id, mut a, 64, 0)
	}
	lh := rs_leaseholder(mut net, 3000)
	assert lh != 0
	assert rs_load(mut net, lh, 4, 250, 0) == 1000
	rs_wait(apps.values(), 1000, 30)
	// a follower stops and comes back on its log, its state machine at 1,000
	off := if lh == 3 { u32(2) } else { u32(3) }
	mut f := net.hosts[off] or { panic('') }
	st := f.status('g') or { panic('') }
	f.stop()
	net.mu.@lock()
	net.hosts.delete(off)
	net.mu.unlock()
	mut back := apps[off] or { panic('') }
	mut h := rs_start(mut net, tag, off, mut back, 64, st.applied)
	res, from, last := rs_resident(mut h)
	assert last >= st.applied, 'the replay holds the log through ${last}'
	assert from > 0 && res <= 128, 'the replayed log keeps its tail in memory (${res} from ${from})'
	ents := h.log_entries('g', 1, st.applied) or { panic(err.msg()) }
	assert ents.filter(it.kind == .data).len == 1000, 'the whole history is still on the log'
	assert rs_load(mut net, lh, 2, 50, 1000) == 100
	rs_wait([back], 1100, 30)
	assert back.count() == 1100
	other := apps[lh] or { panic('') }
	assert back.all() == other.all()
	rs_stop_all(mut net)
}
