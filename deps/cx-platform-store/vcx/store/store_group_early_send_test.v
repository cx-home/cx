module store

import sync
import time

// distributed_store.md §5.2 (Writing): an append is acknowledged once 2 of
// the 3 voters have made it durable and the leaseholder has applied it. The
// leaseholder sends an entry to the other voters while it writes its own copy
// (Raft's parallel leader write); its own copy counts toward the commit only
// once it is on media, and a follower answers only after its own flush.
// Three hosts over an in-process network, each on a disk whose flush the test
// can hold.

// the in-process network and state machine (as store_group_host_test.v's)
@[heap]
struct EsNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct EsLink {
	from u32
mut:
	net &EsNet
}

fn (mut t EsLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

@[heap]
struct EsApplied {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []string
}

fn (a &EsApplied) snapshot() []string {
	a.mu.@lock()
	defer {
		a.mu.unlock()
	}
	return a.data.clone()
}

fn (mut a EsApplied) add(s string) string {
	a.mu.@lock()
	a.data << s
	n := a.data.len
	a.mu.unlock()
	return 'applied ${n}'
}

fn es_leaseholder(mut net EsNet, wait_ms int) u32 {
	for _ in 0 .. wait_ms / 10 {
		for id in [u32(1), 2, 3] {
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

@[heap]
struct EsDisk {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []u8
	hold bool
}

fn (mut d EsDisk) read_all() ![]u8 {
	d.mu.@lock()
	defer {
		d.mu.unlock()
	}
	return d.data.clone()
}

// append_flush returns only once the test lets the flush through: until then
// the record is not on media (not in data)
fn (mut d EsDisk) append_flush(rec []u8) ! {
	for {
		d.mu.@lock()
		if !d.hold {
			d.data << rec
			d.mu.unlock()
			return
		}
		d.mu.unlock()
		time.sleep(500 * time.microsecond)
	}
}

fn (mut d EsDisk) truncate(n int) ! {
	d.mu.@lock()
	d.data = d.data[..n].clone()
	d.mu.unlock()
}

fn (mut d EsDisk) replace(data []u8) ! {
	d.mu.@lock()
	d.data = data.clone()
	d.mu.unlock()
}

fn (mut d EsDisk) close() {}

fn (mut d EsDisk) set_hold(on bool) {
	d.mu.@lock()
	d.hold = on
	d.mu.unlock()
}

fn (mut d EsDisk) holds(s string) bool {
	d.mu.@lock()
	defer {
		d.mu.unlock()
	}
	return d.data.bytestr().contains(s)
}

// elections after 3-4 s and a 5 s lease: a flush the test holds does not cost
// the leaseholder its lease or start an election
const es_cfg = GrpCfg{
	election_lo: 3000 * 1_000_000
	election_hi: 4000 * 1_000_000
	heartbeat:   100 * 1_000_000
	lease:       5000 * 1_000_000
}

struct EsGroup {
mut:
	net   &EsNet
	disks map[u32]&EsDisk
	apps  map[u32]&EsApplied
	lh    u32
}

fn es_start() EsGroup {
	mut g := EsGroup{
		net: &EsNet{}
	}
	for id in [u32(1), 2, 3] {
		mut d := &EsDisk{
			data: grp_log_magic.bytes()
		}
		mut a := &EsApplied{}
		g.disks[id] = d
		g.apps[id] = a
		mut h := group_host_open_on(id, d, es_cfg, EsLink{
			from: id
			net:  g.net
		}, fn [mut a] (group string, e GrpEntry) string {
			return a.add(e.data.bytestr())
		}, u64(id)) or { panic(err) }
		h.add_group('g', [u32(1), 2, 3], 0)
		g.net.mu.@lock()
		g.net.hosts[id] = h
		g.net.mu.unlock()
		h.start()
	}
	g.lh = es_leaseholder(mut g.net, 10000)
	assert g.lh != 0, 'a leaseholder within 10 s'
	return g
}

fn (mut g EsGroup) stop() {
	// a failed assert leaves a flush held: let every one through first
	for _, mut d in g.disks {
		d.set_hold(false)
	}
	for id in [u32(1), 2, 3] {
		mut h := g.net.hosts[id] or { continue }
		h.stop()
	}
}

fn (g &EsGroup) followers() []u32 {
	return [u32(1), 2, 3].filter(it != g.lh)
}

fn es_applied(a &EsApplied, s string) bool {
	return a.snapshot().contains(s)
}

fn test_a_leaseholder_sends_an_entry_while_it_writes_its_own_copy() {
	mut g := es_start()
	defer {
		g.stop()
	}
	mut leader := g.net.hosts[g.lh] or { panic('') }
	leader.propose('g', 'warm'.bytes(), 5 * time.second) or { panic(err) }
	// the leaseholder's flush is held: its own copy is not on media
	mut ld := g.disks[g.lh] or { panic('') }
	ld.set_hold(true)
	th := spawn fn [mut leader] () string {
		return leader.propose('g', 'early-1'.bytes(), 10 * time.second) or { 'refused ${err.msg()}' }
	}()
	fs := g.followers()
	mut both := false
	for _ in 0 .. 1000 {
		both = fs.all((g.disks[it] or { panic('') }).holds('early-1'))
		if both {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert both, 'the followers have the entry on media while the leaseholder writes its own copy'
	assert !ld.holds('early-1'), "the leaseholder's own copy is still held"
	// the leaseholder has not applied it, so the append is not acknowledged
	time.sleep(50 * time.millisecond)
	assert !es_applied(g.apps[g.lh] or { panic('') }, 'early-1'), 'the leaseholder applies only after its own flush'
	ld.set_hold(false)
	res := th.wait()
	assert res.starts_with('applied'), 'the append is acknowledged after the flush: ${res}'
	assert ld.holds('early-1')
	for _ in 0 .. 500 {
		if g.apps.values().all(es_applied(it, 'early-1')) {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	for id, a in g.apps {
		assert a.snapshot() == ['warm', 'early-1'], 'voter ${id} applied ${a.snapshot()}'
	}
}

fn test_the_leaseholders_own_copy_alone_does_not_commit() {
	mut g := es_start()
	defer {
		g.stop()
	}
	mut leader := g.net.hosts[g.lh] or { panic('') }
	leader.propose('g', 'warm'.bytes(), 5 * time.second) or { panic(err) }
	c0 := (leader.status('g') or { panic('') }).commit
	// both followers' flushes held: they have the entry in memory, none on media
	fs := g.followers()
	for f in fs {
		mut d := g.disks[f] or { panic('') }
		d.set_hold(true)
	}
	th := spawn fn [mut leader] () string {
		return leader.propose('g', 'quorum-1'.bytes(), 10 * time.second) or { 'refused ${err.msg()}' }
	}()
	mut ld := g.disks[g.lh] or { panic('') }
	for _ in 0 .. 1000 {
		if ld.holds('quorum-1') {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert ld.holds('quorum-1'), "the leaseholder's own copy is on media"
	// one durable copy of three: no voter applies it, no follower answered
	time.sleep(100 * time.millisecond)
	for id, a in g.apps {
		assert !es_applied(a, 'quorum-1'), 'voter ${id} applied an entry only one voter holds on media'
	}
	st := leader.status('g') or { panic('') }
	assert st.commit == c0, 'the commit stays at the entry before: ${st.commit}, was ${c0}'
	// one follower's flush lets through: 2 of 3 on media, the append commits
	mut d0 := g.disks[fs[0]] or { panic('') }
	d0.set_hold(false)
	res := th.wait()
	assert res.starts_with('applied'), 'acknowledged with 2 of 3 on media: ${res}'
	mut d1 := g.disks[fs[1]] or { panic('') }
	d1.set_hold(false)
	for _ in 0 .. 500 {
		if g.apps.values().all(es_applied(it, 'quorum-1')) {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	for id, a in g.apps {
		assert a.snapshot() == ['warm', 'quorum-1'], 'voter ${id} applied ${a.snapshot()}'
	}
}
