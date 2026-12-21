module store

import os
import testenv

// cx-platform-store#18 window 2: the whole group host under the deterministic
// simulation. Each node is a real GroupHost (store_group_host.v): its drain
// (one log append and one `full` flush for every group, then the messages,
// then the applies), its group log's framing and replay, its waiters and its
// read barrier. Only its clock, its disk and its network are simulated:
//   - real time in 1 ms steps, each node's clock at its own rate within rho;
//   - a network that delays, drops, duplicates and reorders whole batches,
//     and cuts a node off;
//   - a disk that can lose the power part way through an append (a torn
//     tail; the node dies there), kill -9 with restart from what is on media;
//   - a state machine that makes its applies durable only now and then, as
//     the journal apply does (durability none), so a restart applies again.
// Checked at every step and on every run: one leader per term; one
// leaseholder at any real instant; every node applies the same entry at each
// index; a new leader holds every committed entry; every acknowledged
// proposal (a waiter answered without error) stays committed at its index,
// and its waiter got its own entry's result; and (host-reads) linearizable
// reads by tooling/lincheck.cx. Seeds replay exactly.
//
// Each node's wall clock (distributed_store.md §5.3, the transactions' clock)
// is real time plus its own offset, which host-txn-offset-past-bound moves
// past the declared maximum: the node must stop serving within the monitor
// interval, hold no lease while past it, and serve again once back; no node
// within the bound is ever fenced.
//
// The fault harness (tooling/group_faults.cx) runs test_the_host_simulation
// with CX_GROUP_FAULTS set; plain `make test-v` runs a few seeds of each.

struct HsRng {
mut:
	x u64
}

fn (mut r HsRng) next() u64 {
	mut x := r.x
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.x = x
	return x
}

fn (mut r HsRng) intn(n int) int {
	if n <= 0 {
		return 0
	}
	return int(r.next() % u64(n))
}

fn (mut r HsRng) chance(ppm int) bool {
	return r.intn(1_000_000) < ppm
}

struct HsMsg {
	at      i64
	from    u32
	to      u32
	payload []u8
}

// the simulated media under one node's group log
@[heap]
struct HsDisk {
mut:
	data     []u8
	torn_ppm int
	rng      &HsRng = unsafe { nil }
	cut      bool // the power went part way through the last append
	torn     int  // appends torn so far
}

fn (mut d HsDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d HsDisk) append_flush(rec []u8) ! {
	if d.torn_ppm > 0 && d.rng.chance(d.torn_ppm) {
		d.data << rec[..d.rng.intn(rec.len)]
		d.cut = true
		d.torn++
		return error('the power went part way through an append')
	}
	d.data << rec
}

fn (mut d HsDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d HsDisk) replace(data []u8) ! {
	if d.torn_ppm > 0 && d.rng.chance(d.torn_ppm) {
		// the power went before the rename: the old log stays
		d.cut = true
		d.torn++
		return error('the power went before the rewrite was renamed into place')
	}
	d.data = data.clone()
}

fn (mut d HsDisk) close() {}

// the node's state machine: the data entries it applied, and how many of
// them are durable (a kill keeps only those)
@[heap]
struct HsStore {
mut:
	applied []GrpEntry
	durable int
	base    u64 // the index of the last image installed (window 3), its term and configuration
	base_term u64
	base_conf GrpConf
	images  int
	// cx-platform-store#178 slice 2: applied[..enc_n] framed once, as image() frames
	// them — the leader asked for its image at every snapshot send and framed every
	// entry again each time (box-2 sample: two thirds of the simulation's thread)
	enc   []u8
	enc_n int
}

// enc_reset — the applied list was replaced or cut: frame it again from its start
fn (mut st HsStore) enc_reset() {
	st.enc = []u8{}
	st.enc_n = 0
}

fn (st &HsStore) last_index() u64 {
	l := if st.applied.len == 0 { u64(0) } else { st.applied.last().index }
	return if l > st.base { l } else { st.base }
}

fn (st &HsStore) durable_index() u64 {
	d := if st.durable == 0 { u64(0) } else { st.applied[st.durable - 1].index }
	return if d > st.base { d } else { st.base }
}

// the image of the state machine: its data entries, framed as the log frames them
// (the entries applied since the last image are framed onto the ones framed before)
fn (mut st HsStore) image() GrpSnapshot {
	if st.enc_n > st.applied.len {
		st.enc_reset()
	}
	for st.enc_n < st.applied.len {
		grp_put_entry(mut st.enc, st.applied[st.enc_n])
		st.enc_n++
	}
	mut b := []u8{cap: 4 + st.enc.len}
	grp_put_u32(mut b, u32(st.applied.len))
	b << st.enc
	return GrpSnapshot{
		index: st.last_index()
		data:  b
	}
}

fn hs_image_entries(d []u8) []GrpEntry {
	mut r := GrpReader{
		d:  d
		v2: true
	}
	n := int(r.u32_())
	mut out := []GrpEntry{}
	for _ in 0 .. n {
		out << r.entry_()
	}
	return out
}

@[heap]
struct HsNode {
	id u32
mut:
	host     &GroupHost = unsafe { nil }
	up       bool
	disk     &HsDisk  = unsafe { nil }
	store    &HsStore = unsafe { nil }
	rate_ppm i64
	base     i64
	boots    u64
}

fn (sn &HsNode) local(t i64) i64 {
	return sn.base + t + t * sn.rate_ppm / 1_000_000
}

// HsClock — a node's wall clock in the simulation: real time from a fixed
// epoch, plus the node's offset (walls track real time, as NTP keeps them;
// the node's monotonic clock runs at its own rate).
struct HsClock {
	id u32
	s  &HostSim
}

const hs_epoch = i64(1_790_000_000) * 1_000_000_000

fn (c HsClock) wall() i64 {
	return hs_epoch + c.s.t + (c.s.wall_off[c.id] or { 0 })
}

struct HsLink {
	from u32
mut:
	s &HostSim
}

fn (mut l HsLink) send(to u32, payload []u8) {
	l.s.send(l.from, to, payload)
}

struct HsPending {
	node  u32
	boots u64
	data  string
	inv   i64
mut:
	w &GroupWaiter
}

struct HsAck {
	index u64
	term  u64
	data  string
}

struct HsRead {
	node  u32
	boots u64
	index u64
	inv   i64
	agg   string
}

@[heap]
struct HostSim {
mut:
	me       &HostSim = unsafe { nil } // itself, for the hosts' links and applies
	rng      HsRng
	t        i64
	cfg      GrpCfg
	voters   []u32 // the group's boot voters
	ids      []u32 // every node (voters, then extra ones: learners to be)
	compact_every int = 40 // a node compacts once its durable state is this far past the log's first entry
	nodes    map[u32]&HsNode
	net      []HsMsg
	cut      map[u32]bool
	drop_ppm int
	dup_ppm  int
	torn_ppm int
	lat_lo   i64 = 200_000
	lat_hi   i64 = 3_000_000
	// what the checks hold
	leaders   map[u64]u32
	committed map[u64]GrpEntry // every data entry any node applied, by index
	pending   []HsPending
	acked     []HsAck
	nprop     int
	fail      string
	kills     int
	powercuts int
	images    int
	rewrites  int
	// failover: the real time the leaseholder was killed, the worst gap seen
	killed_at i64 = -1
	worst_gap i64
	gaps      []i64 // every failover: fault to the next acknowledgement
	// linearizability: the client's history, a read every read_every ms
	record     bool
	read_every int
	hist       []string
	invs       map[string]i64
	reads      []HsRead
	nreads     int
	// wall-clock offsets (ns, per node) and the clock checks: the nodes past
	// the bound and when each moved past it, when each was fenced, when each
	// came back, and the fence's latencies
	wall_off    map[u32]i64
	past        map[u32]i64
	fenced_at   map[u32]i64
	back_at     map[u32]i64
	fence_lat   []i64
	unfence_lat []i64
	fenced_ms   i64 // node-milliseconds spent fenced
	// zones and regions (distributed_store.md §5.2): each node's region and
	// zone, the learners of the first configuration, the one-way latencies
	// across zones and across regions, and the learners' lag behind the
	// acknowledged entries (the cross-region RPO of survive=zone)
	learners []u32
	// each node's group protocol version as its group-step answer gives it
	// (window 7; grp_proto_version unless set)
	ver      map[u32]u32
	place    map[u32][]string
	xz_lo    i64 = 1_000_000
	xz_hi    i64 = 3_000_000
	xr_lo    i64 = 20_000_000
	xr_hi    i64 = 60_000_000
	acked_t  []i64
	lag_worst i64
	lags     []i64
}

fn hs_agg(data string) string {
	return if data[1..].int() % 2 == 0 { 'a' } else { 'b' }
}

fn hs_vals(applied []GrpEntry, agg string, upto u64) []string {
	mut out := []string{}
	for e in applied {
		if e.index > upto {
			break
		}
		d := e.data.bytestr()
		if d.len > 1 && hs_agg(d) == agg {
			out << d
		}
	}
	return out
}

fn hs_new(seed u64, voters []u32) &HostSim {
	return hs_new_with(seed, voters, [])
}

fn hs_new_with(seed u64, voters []u32, extra []u32) &HostSim {
	mut s := &HostSim{
		rng:    HsRng{
			x: seed * 0x9E3779B97F4A7C15 + 1
		}
		voters: voters.clone()
	}
	s.ids = voters.clone()
	s.ids << extra
	s.me = s
	s.add_nodes()
	return s
}

// hs_new_placed — a group whose nodes carry a region and a zone (`place`:
// id -> [region, zone]) and whose first configuration names `learners`
fn hs_new_placed(seed u64, voters []u32, learners []u32, place map[u32][]string) &HostSim {
	mut s := &HostSim{
		rng:      HsRng{
			x: seed * 0x9E3779B97F4A7C15 + 1
		}
		voters:   voters.clone()
		learners: learners.clone()
		place:    place.clone()
	}
	s.ids = voters.clone()
	s.ids << learners
	s.me = s
	s.add_nodes()
	return s
}

fn (mut s HostSim) add_nodes() {
	for id in s.ids {
		mut sn := &HsNode{
			id:       id
			rate_ppm: i64(s.rng.intn(18_000)) - 9_000 // within rho = 10,000 ppm
			base:     i64(s.rng.intn(1_000_000_000))
			disk:     &HsDisk{
				data: grp_log_magic.bytes()
			}
			store:    &HsStore{}
		}
		sn.disk.rng = &s.rng
		s.nodes[id] = sn
		s.start(id)
	}
}

fn (mut s HostSim) failf(msg string) {
	if s.fail == '' {
		s.fail = 't=${s.t / 1_000_000}ms: ${msg}'
	}
}

fn (mut s HostSim) start(id u32) {
	mut sn := s.nodes[id] or { panic('no node ${id}') }
	if sn.up {
		return
	}
	sn.boots++
	sn.disk.cut = false
	sn.disk.torn_ppm = s.torn_ppm
	mut st := sn.store
	mut sim := s.me
	nid := id
	apply := fn [mut sim, mut st, nid] (group string, e GrpEntry) string {
		return sim.on_apply(nid, mut st, e)
	}
	mut h := group_host_open_on(id, sn.disk, s.cfg, HsLink{
		from: id
		s:    s.me
	}, apply, s.rng.next()) or {
		s.failf('node ${id} cannot reopen its group log: ${err.msg()}')
		return
	}
	h.quiet = true
	h.rewrite_at = 8 << 10
	h.set_clock(HsClock{
		id: id
		s:  s.me
	})
	h.set_snapshots(fn [mut st] (group string) GrpSnapshot {
		return st.image()
	}, fn [mut sim, mut st, nid] (group string, img GrpSnapshot) bool {
		sim.on_install(nid, mut st, img)
		return true
	})
	h.add_group_conf_from('g', GrpConf{
		voters:   s.voters
		learners: s.learners
	}, st.durable_index(), GrpSnapshot{
		index: st.base
		term:  st.base_term
		conf:  st.base_conf
	}, sn.local(s.t))
	if h.open_err != '' {
		// the power went while the node recorded its image: down again
		sn.disk.cut = false
		s.powercuts++
		return
	}
	sn.host = h
	sn.up = true
}

fn (mut s HostSim) kill(id u32) {
	mut sn := s.nodes[id] or { panic('no node ${id}') }
	if !sn.up {
		return
	}
	s.kills++
	sn.up = false
	sn.host = unsafe { nil }
	// the state machine keeps what it made durable
	mut st := sn.store
	st.applied = st.applied[..st.durable].clone()
	st.enc_reset()
	// what was in flight to it is lost; what it sent still arrives
	mut keep := []HsMsg{}
	for m in s.net {
		if m.to != id {
			keep << m
		}
	}
	s.net = keep
}

// on_install: node `id` installs a leader's image; it is durable at once
fn (mut s HostSim) on_install(id u32, mut st HsStore, img GrpSnapshot) {
	ents := hs_image_entries(img.data)
	for e in ents {
		if c := s.committed[e.index] {
			if c.term != e.term || c.data != e.data {
				s.failf('node ${id} installs term ${e.term} at ${e.index}; committed is term ${c.term}')
			}
		} else {
			s.failf('node ${id} installs ${e.index}, which no node applied')
		}
	}
	if img.index < st.last_index() {
		s.failf('node ${id} installs an image at ${img.index} below its state ${st.last_index()}')
	}
	st.applied = ents
	st.enc_reset()
	st.durable = ents.len
	st.base = img.index
	st.base_term = img.term
	st.base_conf = img.conf
	st.images++
	s.images++
}

// on_apply: the host applies a committed data entry on node `id`
fn (mut s HostSim) on_apply(id u32, mut st HsStore, e GrpEntry) string {
	if e.index <= st.last_index() {
		s.failf('node ${id} applies ${e.index} after ${st.last_index()}')
	}
	st.applied << e
	// the journal apply's durability is none: it reaches media now and then
	if s.rng.intn(3) == 0 {
		st.durable = st.applied.len
	}
	if c := s.committed[e.index] {
		if c.term != e.term || c.data != e.data {
			s.failf('node ${id} applies term ${e.term} at ${e.index}; committed is term ${c.term}')
		}
	} else {
		s.committed[e.index] = e
	}
	return e.data.bytestr()
}

fn (mut s HostSim) send(from u32, to u32, payload []u8) {
	if s.rng.chance(s.drop_ppm) {
		return
	}
	n := if s.rng.chance(s.dup_ppm) { 2 } else { 1 }
	mut lo, mut hi := s.lat_lo, s.lat_hi
	if a := s.place[from] {
		if b := s.place[to] {
			if a[0] != b[0] {
				lo, hi = s.xr_lo, s.xr_hi
			} else if a[1] != b[1] {
				lo, hi = s.xz_lo, s.xz_hi
			}
		}
	}
	for _ in 0 .. n {
		lat := lo + i64(s.rng.intn(int(hi - lo)))
		s.net << HsMsg{
			at:      s.t + lat
			from:    from
			to:      to
			payload: payload
		}
	}
}

// drain runs the node's real drain; a torn append kills the node there
fn (mut s HostSim) drain(id u32) {
	mut sn := s.nodes[id] or { return }
	if !sn.up {
		return
	}
	mut h := sn.host
	h.drain() or {
		if sn.disk.cut {
			s.powercuts++
			s.kill(id)
			return
		}
		s.failf('node ${id} drain: ${err.msg()}')
		return
	}
	s.rewrites += h.rewrites
	h.rewrites = 0
	n := h.groups['g'] or { return }
	// compaction: the state machine holds its durable entries, so the log
	// lets them go once it is compact_every past its first entry
	d := sn.store.durable_index()
	if d >= n.snap_index + u64(s.compact_every) && d <= n.applied {
		h.compact('g', d) or { s.failf('node ${id} compact ${d}: ${err.msg()}') }
		h.drain() or {
			if sn.disk.cut {
				s.powercuts++
				s.kill(id)
				return
			}
			s.failf('node ${id} drain: ${err.msg()}')
			return
		}
		s.rewrites += h.rewrites
		h.rewrites = 0
	}
	if n.role() == .leader {
		term := n.term()
		if l := s.leaders[term] {
			if l != id {
				s.failf('two leaders in term ${term}: ${l} and ${id}')
			}
		} else {
			s.leaders[term] = id
			// leader completeness (the compacted prefix is the state machine's)
			for idx, c in s.committed {
				if idx <= n.snap_index {
					continue
				}
				got := n.entry(idx) or {
					s.failf('leader ${id} of term ${term} lacks committed entry ${idx}')
					break
				}
				if got.term != c.term {
					s.failf('leader ${id} of term ${term} holds term ${got.term} at committed index ${idx}, not ${c.term}')
				}
			}
		}
	}
}

fn (s &HostSim) holds_lease(id u32) bool {
	sn := s.nodes[id] or { return false }
	if !sn.up {
		return false
	}
	n := sn.host.groups['g'] or { return false }
	return n.holds_lease()
}

fn (s &HostSim) holder() u32 {
	for id in s.ids {
		if s.holds_lease(id) {
			return id
		}
	}
	return 0
}

fn (mut s HostSim) settle_waiters() {
	mut keep := []HsPending{}
	for p in s.pending {
		sn := s.nodes[p.node] or { continue }
		if !sn.up || sn.boots != p.boots {
			// the client's connection went with the node: never answered
			continue
		}
		mut w := p.w
		done, res, e := w.answer()
		if !done {
			keep << p
			continue
		}
		if e != '' {
			continue // refused (another term's entry took its index): not acknowledged
		}
		if res != p.data {
			s.failf('the waiter of ${p.data} at ${w.index} got the result ${res}')
		}
		s.acked << HsAck{
			index: w.index
			term:  w.term
			data:  p.data
		}
		s.acked_t << s.t
		if s.record {
			agg := hs_agg(p.data)
			seq := hs_vals(sn.store.applied, agg, w.index).len
			s.invs.delete(p.data)
			s.hist << '[append agg=${agg} val=${p.data} inv=${p.inv / 1000} ret=${s.t / 1000} seq=${seq}]'
		}
		if s.killed_at >= 0 {
			gap := s.t - s.killed_at
			if gap > s.worst_gap {
				s.worst_gap = gap
			}
			s.gaps << gap
			s.killed_at = -1
		}
	}
	s.pending = keep
}

fn (mut s HostSim) issue_read() {
	id := s.ids[s.rng.intn(s.ids.len)]
	agg := if s.rng.intn(2) == 0 { 'a' } else { 'b' }
	mut sn := s.nodes[id] or { return }
	if !sn.up {
		return
	}
	mut h := sn.host
	idx := h.read_index_now('g') or { return }
	s.reads << HsRead{
		node:  id
		boots: sn.boots
		index: idx
		inv:   s.t
		agg:   agg
	}
}

fn (mut s HostSim) settle_reads() {
	mut keep := []HsRead{}
	for r in s.reads {
		mut sn := s.nodes[r.node] or { continue }
		if !sn.up || sn.boots != r.boots {
			continue
		}
		mut h := sn.host
		if h.applied_index('g') < r.index {
			keep << r
			continue
		}
		s.nreads++
		s.hist << '[read agg=${r.agg} inv=${r.inv / 1000} ret=${s.t / 1000} vals="${hs_vals(sn.store.applied,
			r.agg, max_u64).join(' ')}"]'
	}
	s.reads = keep
}

// step: 1 ms of real time — deliver what is due, tick every node, maybe
// propose and read, settle, check the lease
fn (mut s HostSim) step(propose_every int) {
	s.t += 1_000_000
	mut due := []HsMsg{}
	mut later := []HsMsg{}
	for m in s.net {
		if m.at <= s.t {
			due << m
		} else {
			later << m
		}
	}
	s.net = later
	for m in due {
		mut sn := s.nodes[m.to] or { continue }
		if !sn.up || s.cut[m.to] || s.cut[m.from] {
			continue
		}
		mut h := sn.host
		h.receive_at(sn.local(s.t), m.payload) or {
			s.failf('node ${m.to} refused a batch from ${m.from}: ${err.msg()}')
			continue
		}
		// the sender reads the receiver's answer: its version (§5.2 Mixed versions)
		if fsn := s.nodes[m.from] {
			if fsn.up {
				mut fh := fsn.host
				mut pv := fh.peer_versions()
				pv.answered(m.to, s.ver[m.to] or { grp_proto_version })
			}
		}
		s.drain(m.to)
	}
	for id in s.ids {
		mut sn := s.nodes[id] or { continue }
		if sn.up {
			mut h := sn.host
			h.tick_at(sn.local(s.t))
			s.drain(id)
		}
	}
	if propose_every > 0 && int(s.t / 1_000_000) % propose_every == 0 {
		for id in s.ids {
			if !s.holds_lease(id) {
				continue
			}
			mut sn := s.nodes[id] or { continue }
			s.nprop++
			data := 'p${s.nprop}'
			mut h := sn.host
			w := h.submit('g', data.bytes()) or { break }
			if s.record {
				s.invs[data] = s.t
			}
			s.pending << HsPending{
				node:  id
				boots: sn.boots
				data:  data
				inv:   s.t
				w:     w
			}
			s.drain(id)
			break
		}
	}
	if s.read_every > 0 && int(s.t / 1_000_000) % s.read_every == 0 {
		s.issue_read()
	}
	s.settle_waiters()
	if s.reads.len > 0 {
		s.settle_reads()
	}
	mut holders := []u32{}
	for id in s.ids {
		if s.holds_lease(id) {
			holders << id
		}
	}
	if holders.len > 1 {
		s.failf('two leaseholders at once: ${holders}')
	}
	s.check_fences()
	if s.learners.len > 0 && int(s.t / 1_000_000) % 10 == 0 {
		s.sample_lag()
	}
}

// sample_lag — each live learner's lag: how long ago the oldest entry
// acknowledged to a client that it has not applied was acknowledged
fn (mut s HostSim) sample_lag() {
	for l in s.learners {
		sn := s.nodes[l] or { continue }
		if !sn.up || s.cut[l] {
			continue
		}
		li := sn.store.last_index()
		mut lag := i64(0)
		for i, a in s.acked {
			if a.index > li {
				lag = s.t - s.acked_t[i]
				break
			}
		}
		s.lags << lag
		if lag > s.lag_worst {
			s.lag_worst = lag
		}
	}
}

// the monitor interval the fence must meet (distributed_store.md §5.3): two
// heartbeat intervals and two round trips, and a tick
fn (s &HostSim) monitor_interval() i64 {
	return 2 * s.cfg.heartbeat + 2 * 2 * s.lat_hi + 2_000_000
}

// check_fences — no node within the bound is ever fenced; a node past it is
// fenced within the monitor interval, stays fenced and holds no lease while
// past it; once back, it is unfenced within the monitor interval
fn (mut s HostSim) check_fences() {
	for id in s.ids {
		sn := s.nodes[id] or { continue }
		if !sn.up {
			continue
		}
		f := sn.host.mon.fenced
		if f {
			s.fenced_ms++
		}
		if since := s.past[id] {
			if f {
				if id !in s.fenced_at {
					s.fenced_at[id] = s.t
					s.fence_lat << s.t - since
				}
				if s.holds_lease(id) {
					s.failf('node ${id} holds a lease while fenced')
				}
			} else if id in s.fenced_at {
				s.failf('node ${id} serves again while its clock is past the bound')
			} else if s.t - since > s.monitor_interval() {
				s.failf('node ${id} is past the clock bound for ${(s.t - since) / 1_000_000} ms and still serves')
			}
		} else if back := s.back_at[id] {
			if !f {
				s.unfence_lat << s.t - back
				s.back_at.delete(id)
			} else if s.t - back > s.monitor_interval() {
				s.failf('node ${id} is back within the clock bound for ${(s.t - back) / 1_000_000} ms and still fenced')
			}
		} else if f {
			s.failf('node ${id} is fenced, its clock within the bound (offsets ${sn.host.mon.offsets_ms(sn.local(s.t))})')
		}
	}
}

// jump moves node `id`'s wall clock to `off` (ns): past the bound, or back
fn (mut s HostSim) jump(id u32, off i64, past bool) {
	s.wall_off[id] = off
	if past {
		s.past[id] = s.t
		s.fenced_at.delete(id)
		return
	}
	s.past.delete(id)
	if id in s.fenced_at {
		s.fenced_at.delete(id)
		s.back_at[id] = s.t
	}
}

fn (mut s HostSim) run(ms int, propose_every int) {
	for _ in 0 .. ms {
		s.step(propose_every)
		if s.fail != '' {
			return
		}
	}
}

// one fault chosen by the seed: a voter killed or restarted, a voter cut off
// or reconnected, the leaseholder killed, the network healed, every voter up
fn (mut s HostSim) chaos() {
	id := s.ids[s.rng.intn(s.ids.len)]
	sn := s.nodes[id] or { panic('') }
	match s.rng.intn(5) {
		0 {
			if sn.up {
				s.kill(id)
			} else {
				s.start(id)
			}
		}
		1 {
			s.cut[id] = !s.cut[id]
		}
		2 {
			h := s.holder()
			if h != 0 {
				s.kill(h)
				if s.killed_at < 0 {
					s.killed_at = s.t
				}
			}
		}
		3 {
			s.cut = map[u32]bool{}
		}
		else {
			for k in s.ids {
				x := s.nodes[k] or { continue }
				if !x.up {
					s.start(k)
				}
			}
		}
	}
}

fn (mut s HostSim) heal() {
	s.cut = map[u32]bool{}
	s.drop_ppm = 0
	s.dup_ppm = 0
	s.torn_ppm = 0
	for id in s.ids {
		mut sn := s.nodes[id] or { continue }
		sn.disk.torn_ppm = 0
		if !sn.up {
			s.start(id)
		}
	}
	s.run(1500, 0)
}

// what every run ends on: the checks that need the whole history
fn (s &HostSim) verdict() string {
	if s.fail != '' {
		return s.fail
	}
	for a in s.acked {
		c := s.committed[a.index] or {
			return 'acknowledged ${a.data} at ${a.index} is not committed'
		}
		if c.term != a.term || c.data.bytestr() != a.data {
			return 'acknowledged ${a.data} at ${a.index} was replaced'
		}
	}
	if s.holder() == 0 {
		return 'no leaseholder after healing'
	}
	mut want := s.committed.keys()
	want.sort()
	for id in s.ids {
		sn := s.nodes[id] or { continue }
		if !sn.up {
			continue
		}
		got := sn.store.applied.map(it.index)
		if got != want {
			return 'node ${id} applied ${got.len} data entries; ${want.len} are committed'
		}
	}
	return ''
}

fn hs_row(scenario string, seed u64, s &HostSim, ms int, extra string) string {
	why := s.verdict()
	res := if why == '' { 'pass' } else { 'fail' }
	q := why.replace("'", '"')
	return "[run part=sim scenario=${scenario} seed=${seed} voters=${s.voters.len} sim-ms=${ms} proposals=${s.nprop} acked=${s.acked.len} committed=${s.committed.len} kills=${s.kills} power-cuts=${s.powercuts} images=${s.images} rewrites=${s.rewrites} worst-failover-ms=${s.worst_gap / 1_000_000} failovers='${s.gaps.map(it / 1_000_000).map(it.str()).join(' ')}'${extra} result=${res} why='${q}']"
}

// host-chaos: kills, restarts, a node cut off, the leaseholder killed,
// healing — with 2 % loss, 1 % duplication, 0.5 % of appends torn by a power
// cut, every clock at its own rate within rho
fn hs_chaos(seed u64) string {
	voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
	mut s := hs_new(0x1810_0000 + seed, voters)
	s.drop_ppm = 20_000
	s.dup_ppm = 10_000
	s.torn_ppm = 5_000
	for id in voters {
		mut sn := s.nodes[id] or { continue }
		sn.disk.torn_ppm = s.torn_ppm
	}
	mut ms := 0
	for _ in 0 .. 40 {
		d := 150 + s.rng.intn(400)
		s.run(d, 3)
		ms += d
		if s.fail != '' {
			break
		}
		s.chaos()
	}
	if s.fail == '' {
		s.heal()
		ms += 1500
	}
	return hs_row('host-chaos', seed, s, ms, '')
}

// host-leaseholder-kill: kill -9 the leaseholder ten times under load, each
// restarted 1.5 s later; a new leaseholder acknowledges within 1 s
fn hs_kill(seed u64) string {
	mut s := hs_new(0x1811_0000 + seed, [u32(1), 2, 3])
	s.run(2000, 2)
	mut ms := 2000
	for _ in 0 .. 10 {
		h := s.holder()
		if h == 0 {
			s.failf('no leaseholder before a kill')
			break
		}
		s.kill(h)
		s.killed_at = s.t
		s.run(1500, 2)
		s.start(h)
		s.run(1500, 2)
		ms += 3000
		if s.fail != '' {
			break
		}
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	// liveness here; the bar (p99 < 1 s) is the table's, over every run's failovers
	if s.fail == '' && s.worst_gap >= 3_000_000_000 {
		s.failf('a new leaseholder took ${s.worst_gap / 1_000_000} ms (liveness: < 3000)')
	}
	return hs_row('host-leaseholder-kill', seed, s, ms, '')
}

// host-partition: the leaseholder cut off from the others under load, ten
// times; the majority side elects a leaseholder within 1 s and the cut one
// stops holding the lease (one leaseholder at every instant)
fn hs_partition(seed u64) string {
	mut s := hs_new(0x1812_0000 + seed, [u32(1), 2, 3])
	s.run(2000, 2)
	mut ms := 2000
	for _ in 0 .. 10 {
		h := s.holder()
		if h == 0 {
			s.failf('no leaseholder before a partition')
			break
		}
		s.cut[h] = true
		s.killed_at = s.t
		s.run(1500, 2)
		s.cut = map[u32]bool{}
		s.run(1500, 2)
		ms += 3000
		if s.fail != '' {
			break
		}
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	if s.fail == '' && s.worst_gap >= 3_000_000_000 {
		s.failf('the majority side took ${s.worst_gap / 1_000_000} ms for a leaseholder (liveness: < 3000)')
	}
	return hs_row('host-partition', seed, s, ms, '')
}

// host-skew: every clock at the edge of the bound (rho = 10,000 ppm: rates of
// +9,990 and -9,990 ppm, the fast and slow ones alternating) with the
// leaseholder killed and partitioned in turn: the lease stays sound
fn hs_skew(seed u64) string {
	mut s := hs_new(0x1813_0000 + seed, [u32(1), 2, 3])
	for i, id in s.voters {
		mut sn := s.nodes[id] or { continue }
		sn.rate_ppm = if (i + int(seed)) % 2 == 0 { i64(9_990) } else { i64(-9_990) }
	}
	s.run(2000, 2)
	mut ms := 2000
	for k in 0 .. 10 {
		h := s.holder()
		if h == 0 {
			s.failf('no leaseholder before a fault')
			break
		}
		if k % 2 == 0 {
			s.kill(h)
		} else {
			s.cut[h] = true
		}
		s.killed_at = s.t
		s.run(1500, 2)
		s.cut = map[u32]bool{}
		s.start(h)
		s.run(1500, 2)
		ms += 3000
		if s.fail != '' {
			break
		}
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	return hs_row('host-skew', seed, s, ms, '')
}

// host-txn-offset-past-bound (distributed_store.md §5.3): every node's wall
// clock within ±150 ms of real time (pairwise inside 0.8 x max-offset, so no
// fence), then four times one node's clock jumps to ±(max-offset + 100..400
// ms) — the leaseholder or a follower, by the seed — for 2 s under load,
// with reads, and comes back: it stops serving within the monitor interval,
// holds no lease while fenced, the others keep a leaseholder, and it serves
// again within the monitor interval of its clock's return
fn hs_offset(seed u64) string {
	mut s := hs_new(0x1814_0000 + seed, [u32(1), 2, 3])
	s.read_every = 7
	max := grp_max_offset_default
	for id in s.voters {
		s.wall_off[id] = i64(s.rng.intn(300_000_000)) - 150_000_000
	}
	s.run(2000, 2)
	mut ms := 2000
	for k in 0 .. 4 {
		h := s.holder()
		if h == 0 {
			s.failf('no leaseholder before a clock jump')
			break
		}
		x := if (k + int(seed)) % 2 == 0 {
			h
		} else {
			s.voters.filter(it != h)[s.rng.intn(2)]
		}
		sign := if s.rng.intn(2) == 0 { i64(1) } else { i64(-1) }
		back := s.wall_off[x] or { 0 }
		s.jump(x, sign * (max + 100_000_000 + i64(s.rng.intn(300_000_000))), true)
		if x == h {
			s.killed_at = s.t
		}
		s.run(2000, 2)
		s.jump(x, back, false)
		s.run(1500, 2)
		ms += 3500
		if s.fail != '' {
			break
		}
	}
	if s.fail == '' && s.fence_lat.len < 4 {
		s.failf('${4 - s.fence_lat.len} clock jump(s) never fenced their node')
	}
	if s.fail == '' && s.unfence_lat.len < 4 {
		s.failf('${4 - s.unfence_lat.len} fenced node(s) never served again')
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	return hs_row('host-txn-offset-past-bound', seed, s, ms, ' max-offset-ms=${max / 1_000_000} monitor-interval-ms=${s.monitor_interval() / 1_000_000} worst-fence-ms=${hs_worst(s.fence_lat) / 1_000_000} worst-unfence-ms=${hs_worst(s.unfence_lat) / 1_000_000} fenced-node-ms=${s.fenced_ms} reads=${s.nreads}')
}

// host-leaseholder-transfer (distributed_store.md §5.2 Leaseholder
// transfer): under load, with reads and 1 % duplication, ten transfers of
// the lease to another voter. An append sent meanwhile is refused
// not-leaseholder naming the target; the target holds the lease within an
// election timeout. Every third transfer goes to a voter cut off from the
// others: it is abandoned within an election timeout and a tick, the old
// leaseholder steps down, and the group elects a leaseholder as usual. One
// leaseholder at every instant, as every run checks.
fn hs_transfer(seed u64) string {
	voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
	mut s := hs_new(0x1816_0000 + seed, voters)
	s.dup_ppm = 10_000
	s.read_every = 7
	s.run(2000, 2)
	mut ms := 2000
	mut moved := 0
	mut abandoned := 0
	mut worst := i64(0)
	for k in 0 .. 10 {
		h := s.holder()
		if h == 0 {
			s.failf('no leaseholder before a transfer')
			break
		}
		others := voters.filter(it != h)
		to := others[s.rng.intn(others.len)]
		cut := k % 3 == 2
		if cut {
			s.cut[to] = true
		}
		mut sn := s.nodes[h] or { panic('') }
		mut host := sn.host
		host.transfer_start('g', to) or {
			s.failf('transfer ${h} -> ${to} refused: ${err.msg()}')
			break
		}
		if _ := host.submit('g', 'x'.bytes()) {
			s.failf('leaseholder ${h} took an append during its transfer to ${to}')
			break
		} else {
			if err.msg() != 'not-leaseholder ${to}' {
				s.failf('an append during the transfer to ${to} answered `${err.msg()}`')
				break
			}
		}
		s.drain(h)
		start := s.t
		mut took := i64(-1)
		for _ in 0 .. 1500 {
			s.step(2)
			if s.fail != '' {
				break
			}
			if took < 0 && s.holder() == to {
				took = s.t - start
			}
		}
		ms += 1500
		if s.fail != '' {
			break
		}
		n := sn.host.groups['g'] or { panic('') }
		if cut {
			if !n.transfer_abandoned() {
				s.failf('the transfer to cut-off voter ${to} was not abandoned')
				break
			}
			if took >= 0 {
				s.failf('cut-off voter ${to} took the lease')
				break
			}
			if s.holder() == 0 {
				s.failf('no leaseholder after the abandoned transfer to ${to}')
				break
			}
			abandoned++
			s.cut = map[u32]bool{}
			s.run(1000, 2)
			ms += 1000
		} else {
			if took < 0 || took > s.cfg.election_hi {
				s.failf('voter ${to} did not take the lease within an election timeout (${took / 1_000_000} ms)')
				break
			}
			if n.transfer_abandoned() {
				s.failf('the transfer to ${to} completed but is marked abandoned')
				break
			}
			if took > worst {
				worst = took
			}
			moved++
		}
		if s.fail != '' {
			break
		}
	}
	if s.fail == '' {
		s.heal()
		ms += 1500
	}
	return hs_row('host-leaseholder-transfer', seed, s, ms, ' transfers=${moved} abandoned=${abandoned} worst-transfer-ms=${worst / 1_000_000}')
}

// hs_place_check runs the daemon's placement rule over the simulation's
// layout, so a scenario runs only a layout the policy accepts
fn (mut s HostSim) place_check(survive string) {
	mut known := []XspGroupVoter{}
	for id in s.ids {
		p := s.place[id] or { []string{len: 2} }
		known << XspGroupVoter{
			id:      id
			region:  p[0]
			zone:    p[1]
			learner: id in s.learners
		}
	}
	grp_placement_check(survive, known, s.voters) or { s.failf('the layout breaks survive=${survive}: ${err.msg()}') }
}

// the nodes of one region (and, given, one zone of it)
fn (s &HostSim) placed_in(region string, zone string) []u32 {
	return s.ids.filter(fn [s, region, zone] (id u32) bool {
		p := s.place[id] or { return false }
		return p[0] == region && (zone == '' || p[1] == zone)
	})
}

// a loss: kill every node of `ids` at once under load, restart them 1.5 s
// later; the others keep a leaseholder (one at every instant, as every
// run checks) and acknowledge again within 3 s
fn (mut s HostSim) lose(ids []u32, down int) {
	for id in ids {
		s.kill(id)
	}
	s.killed_at = s.t
	s.run(down, 2)
	for id in ids {
		s.start(id)
	}
	s.run(1500, 2)
}

fn hs_lag_row(s &HostSim) string {
	if s.learners.len == 0 {
		return ''
	}
	mut ls := s.lags.clone()
	ls.sort()
	p99 := if ls.len == 0 { i64(0) } else { ls[ls.len * 99 / 100] }
	return ' learner-lag-ms-p99=${p99 / 1_000_000} learner-lag-ms-worst=${s.lag_worst / 1_000_000}'
}

// host-zone-loss (distributed_store.md §5.2 Zones and regions, survive=zone):
// the voters in three zones of region us (3 as 1, 1, 1; or 5 as 2, 2, 1 on
// every odd seed), a learner in region eu, 1 % loss and duplication, one-way
// latencies of 0.2-3 ms in a zone, 1-3 ms across zones, 20-60 ms across
// regions. Ten times a whole zone is lost under load and comes back: the
// group keeps a leaseholder, no acknowledged write is lost, the learner ends
// with every committed entry; its lag (the cross-region RPO) is printed.
fn hs_zone_loss(seed u64) string {
	voters := if seed % 2 == 1 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
	mut place := map[u32][]string{}
	zones := if voters.len == 5 { ['a', 'a', 'b', 'b', 'c'] } else { ['a', 'b', 'c'] }
	for i, id in voters {
		place[id] = ['us', zones[i]]
	}
	learner := u32(voters.len + 1)
	place[learner] = ['eu', 'a']
	mut s := hs_new_placed(0x1817_0000 + seed, voters, [learner], place)
	// a log kept well past the cross-region lag, as a deployment keeps it: a
	// learner 20-60 ms away is not sent an image on every compaction (images
	// under faults are host-learner's and host-chaos's rows)
	s.compact_every = 2000
	s.place_check('zone')
	s.drop_ppm = 10_000
	s.dup_ppm = 10_000
	s.run(2000, 2)
	mut ms := 2000
	for _ in 0 .. 10 {
		if s.fail != '' {
			break
		}
		z := ['a', 'b', 'c'][s.rng.intn(3)]
		s.lose(s.placed_in('us', z), 1500)
		ms += 3000
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	if s.fail == '' && s.worst_gap >= 3_000_000_000 {
		s.failf('after a zone loss a leaseholder took ${s.worst_gap / 1_000_000} ms (liveness: < 3000)')
	}
	if s.fail == '' {
		s.heal()
		ms += 1500
	}
	return hs_row('host-zone-loss', seed, s, ms, hs_lag_row(s))
}

// host-region-loss (survive=region): the voters in three regions (3 as 1,
// 1, 1; or 5 as 2, 2, 1 on every odd seed, two zones in each region of
// two), 20-60 ms one way across regions, 1 % loss and duplication. Ten
// times a whole region is lost under load for 2 s and comes back: the
// group keeps a leaseholder, no acknowledged write is lost (RPO 0 across
// regions).
fn hs_region_loss(seed u64) string {
	voters := if seed % 2 == 1 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
	mut place := map[u32][]string{}
	layout := if voters.len == 5 {
		[['us', 'a'], ['us', 'b'], ['eu', 'a'], ['eu', 'b'], ['ap', 'a']]
	} else {
		[['us', 'a'], ['eu', 'a'], ['ap', 'a']]
	}
	for i, id in voters {
		place[id] = layout[i]
	}
	mut s := hs_new_placed(0x1818_0000 + seed, voters, [], place)
	// a log kept well past the cross-region lag, as a deployment keeps it: a
	// learner 20-60 ms away is not sent an image on every compaction (images
	// under faults are host-learner's and host-chaos's rows)
	s.compact_every = 2000
	s.place_check('region')
	s.drop_ppm = 10_000
	s.dup_ppm = 10_000
	s.run(2000, 2)
	mut ms := 2000
	for _ in 0 .. 10 {
		if s.fail != '' {
			break
		}
		r := ['us', 'eu', 'ap'][s.rng.intn(3)]
		s.lose(s.placed_in(r, ''), 2000)
		ms += 3500
	}
	if s.fail == '' {
		s.run(1000, 0)
		ms += 1000
	}
	if s.fail == '' && s.worst_gap >= 3_000_000_000 {
		s.failf('after a region loss a leaseholder took ${s.worst_gap / 1_000_000} ms (liveness: < 3000)')
	}
	if s.fail == '' {
		s.heal()
		ms += 1500
	}
	return hs_row('host-region-loss', seed, s, ms, '')
}

fn hs_worst(xs []i64) i64 {
	mut w := i64(0)
	for x in xs {
		if x > w {
			w = x
		}
	}
	return w
}

// change runs one membership step at the leaseholder: add a learner, or a
// change of voters; false when there is no leaseholder or it refuses (a change
// in progress, a learner not caught up)
fn (mut s HostSim) change(learner u32, voters []u32) bool {
	lh := s.holder()
	if lh == 0 {
		return false
	}
	mut sn := s.nodes[lh] or { return false }
	mut h := sn.host
	h.mu.@lock()
	mut n := h.groups['g'] or {
		h.mu.unlock()
		return false
	}
	mut ok := true
	if learner != 0 {
		n.add_learner(learner, []u8{}) or { ok = false }
	} else {
		n.change_voters_with(voters, []u8{}) or { ok = false }
	}
	if ok {
		n.broadcast()
	}
	h.mu.unlock()
	s.drain(lh)
	return ok
}

// settled: the leaseholder's configuration is `voters` (with `learners`), committed
fn (s &HostSim) settled(voters []u32, learners []u32) bool {
	lh := s.holder()
	if lh == 0 {
		return false
	}
	sn := s.nodes[lh] or { return false }
	n := sn.host.groups['g'] or { return false }
	mut v := n.conf().voters.clone()
	v.sort()
	mut l := n.conf().learners.clone()
	l.sort()
	return n.conf_settled() && v == voters && l == learners
}

// host-learner: under load, with 2 % loss and the logs compacting, add node 4
// as a learner (it catches up by an image), promote it, add node 5, promote
// it while node 1 leaves; the leaseholder is killed once mid-way. The group
// ends as voters 2-5 with every committed entry on each.
fn hs_learner(seed u64) string {
	mut s := hs_new_with(0x1815_0000 + seed, [u32(1), 2, 3], [u32(4), 5])
	s.drop_ppm = 20_000
	s.run(2000, 2)
	mut ms := 2000
	steps := [
		[u32(4)],
		[u32(0), 1, 2, 3, 4],
		[u32(5)],
		[u32(0), 2, 3, 4, 5],
	]
	wants := [
		[[u32(1), 2, 3], [u32(4)]],
		[[u32(1), 2, 3, 4], []u32{}],
		[[u32(1), 2, 3, 4], [u32(5)]],
		[[u32(2), 3, 4, 5], []u32{}],
	]
	for k, st in steps {
		mut done := false
		for _ in 0 .. 60 {
			if s.settled(wants[k][0], wants[k][1]) {
				done = true
				break
			}
			if st[0] != 0 {
				s.change(st[0], []u32{})
			} else {
				s.change(0, st[1..])
			}
			s.run(100, 2)
			ms += 100
			if k == 1 && s.kills == 0 {
				h := s.holder()
				if h != 0 {
					s.kill(h)
					s.killed_at = s.t
					s.run(1200, 2)
					s.start(h)
					ms += 1200
				}
			}
			if s.fail != '' {
				break
			}
		}
		if s.fail != '' {
			break
		}
		if !done {
			s.failf('step ${k + 1}: the configuration ${wants[k]} did not settle')
			break
		}
	}
	if s.fail == '' {
		// node 1 left the group: it is stopped, the rest settles
		s.kill(1)
		s.drop_ppm = 0
		s.run(1500, 2)
		s.run(1000, 0)
		ms += 2500
	}
	return hs_row('host-learner', seed, s, ms, '')
}

fn hs_lincheck(history string, tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_hs_lincheck_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, '${tag}.cx')
	os.write_file(path, history) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'lincheck.cx'))
	r := os.execute('${testenv.cx_bin()} --data=${path} ${checker}')
	return r.output
}

fn (s &HostSim) history() string {
	mut b := '[history\n'
	for h in s.hist {
		b += '  ${h}\n'
	}
	for v, inv in s.invs {
		b += '  [append agg=${hs_agg(v)} val=${v} inv=${inv / 1000} ret=-1 seq=0]\n'
	}
	return b + ']\n'
}

// host-reads: chaos with a read every 3 ms at a random voter through the
// host's read barrier, the history judged by tooling/lincheck.cx
fn hs_reads(seed u64) string {
	mut s := hs_new(0x1814_0000 + seed, [u32(1), 2, 3])
	s.record = true
	s.read_every = 3
	s.drop_ppm = 20_000
	s.dup_ppm = 10_000
	mut ms := 0
	for _ in 0 .. 25 {
		d := 150 + s.rng.intn(400)
		s.run(d, 7)
		ms += d
		if s.fail != '' {
			break
		}
		s.chaos()
	}
	mut lin := 'not-run'
	if s.fail == '' {
		s.heal()
		s.run(500, 0)
		ms += 2000
		v := hs_lincheck(s.history(), 'hs${seed}')
		lin = if v.starts_with('[lincheck ok=true') { 'ok' } else { 'refused' }
		if lin != 'ok' {
			s.failf('lincheck: ${v.trim_space()}')
		}
	}
	return hs_row('host-reads', seed, s, ms, ' reads=${s.nreads} lincheck=${lin}')
}

fn hs_env_int(name string, d int) int {
	v := os.getenv(name)
	return if v == '' { d } else { v.int() }
}

// a torn tail is cut at open, so what is appended after it replays
fn test_a_torn_group_log_tail_is_cut_before_the_next_append() {
	mut rng := HsRng{
		x: 7
	}
	mut d := &HsDisk{
		data: grp_log_magic.bytes()
		rng:  &rng
	}
	e := fn (term u64, index u64, data string) GrpEntry {
		return GrpEntry{
			term:  term
			index: index
			kind:  .data
			data:  data.bytes()
		}
	}
	mut rec := []u8{}
	grp_log_record(mut rec, grp_rec_entry('g', e(1, 1, 'x1')))
	d.append_flush(rec) or { panic(err) }
	mut torn := []u8{}
	grp_log_record(mut torn, grp_rec_entry('g', e(1, 2, 'x2')))
	d.data << torn[..torn.len / 2]
	mut h := group_host_open_on(1, d, GrpCfg{}, HsLink{
		from: 1
		s:    &HostSim{}
	}, unsafe { nil }, 1) or { panic(err) }
	r := h.restored['g'] or { panic('no g') }
	assert r.log.len == 1
	mut rec2 := []u8{}
	grp_log_record(mut rec2, grp_rec_entry('g', e(2, 2, 'y2')))
	h.disk.append_flush(rec2) or { panic(err) }
	got, valid := grp_log_parse(d.data, 'sim') or { panic(err) }
	assert valid == d.data.len, 'the record after the cut replays'
	g := got['g'] or { panic('no g') }
	assert g.log.len == 2 && g.log[1].data == 'y2'.bytes()
}

fn test_the_host_simulation() {
	on := os.getenv('CX_GROUP_FAULTS') != ''
	one := hs_env_int('CX_GROUP_FAULTS_SEED', 0)
	n := if on { hs_env_int('CX_GROUP_FAULTS_SEEDS', 100) } else { 3 }
	// CX_GROUP_FAULTS_SEED_FROM: seeds from..from+n-1 (a long run in chunks)
	from := hs_env_int('CX_GROUP_FAULTS_SEED_FROM', 1)
	seeds := if one > 0 { [u64(one)] } else { []u64{len: n, init: u64(index + from)} }
	only := os.getenv('CX_GROUP_FAULTS_SCENARIO')
	out_path := os.getenv('CX_GROUP_FAULTS_HOST_OUT')
	mut out := []string{}
	mut failed := 0
	for seed in seeds {
		mut rows := []string{}
		if only in ['', 'host-chaos'] {
			rows << hs_chaos(seed)
		}
		if only in ['', 'host-leaseholder-kill'] {
			rows << hs_kill(seed)
		}
		if only in ['', 'host-partition'] {
			rows << hs_partition(seed)
		}
		if only in ['', 'host-skew'] {
			rows << hs_skew(seed)
		}
		if only in ['', 'host-learner'] {
			rows << hs_learner(seed)
		}
		if only in ['', 'host-leaseholder-transfer'] {
			rows << hs_transfer(seed)
		}
		if only in ['', 'host-zone-loss'] {
			rows << hs_zone_loss(seed)
		}
		if only in ['', 'host-region-loss'] {
			rows << hs_region_loss(seed)
		}
		if only in ['', 'host-txn-offset-past-bound'] {
			rows << hs_offset(seed)
		}
		if on && only in ['', 'host-reads'] && (one > 0 || only != '' || seed % 10 == 1) {
			rows << hs_reads(seed)
		}
		for r in rows {
			println(r)
			out << r
			if r.contains(' result=fail ') {
				failed++
			}
		}
		// row by row, so a run that dies keeps the rows before it
		if out_path != '' {
			os.write_file(out_path, out.join('\n') + '\n') or { panic('${out_path}: ${err.msg()}') }
		}
	}
	assert failed == 0, '${failed} run(s) failed; each row names its seed'
}

// distributed_store.md §5.2 Mixed versions (cx-platform-store#18 window 7):
// with one voter answering an older version (3: a build that reads no
// transfer) the group records no version and a transfer to that voter is
// refused; once it answers 5 (restarted on the new
// build) the leaseholder records version 5, every node applies it, and it
// survives a restart of every node from its own log.
fn test_mixed_versions_record_the_group_version_once_every_member_answers() {
	for seed in 1 .. 4 {
		mut s := hs_new(u64(0x1819_0000 + seed), [u32(1), 2, 3])
		s.ver[3] = 3
		s.run(2000, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id in s.ids {
			mut sn := s.nodes[id] or { panic('') }
			mut h := sn.host
			assert h.group_version('g') == 4, 'seed ${seed}: node ${id} at ${h.group_version('g')} with a version-3 voter'
		}
		mut h0 := s.holder()
		assert h0 != 0
		if h0 != 3 {
			mut sn := s.nodes[h0] or { panic('') }
			mut host := sn.host
			if _ := host.transfer_start('g', 3) {
				assert false, 'seed ${seed}: a transfer to a voter that answered 3'
			} else {
				assert err.msg().contains('answered version 3'), err.msg()
			}
		}
		// voter 3 restarts on the new build
		s.kill(3)
		s.run(500, 2)
		s.ver[3] = grp_proto_version
		s.start(3)
		s.run(2000, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id in s.ids {
			mut sn := s.nodes[id] or { panic('') }
			mut h := sn.host
			assert h.group_version('g') == grp_proto_version, 'seed ${seed}: node ${id} at ${h.group_version('g')} after every voter answered ${grp_proto_version}'
		}
		// recorded once, and from each node's own log after a restart of all
		for id in s.ids {
			s.kill(id)
		}
		for id in s.ids {
			s.start(id)
		}
		s.run(1500, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id in s.ids {
			mut sn := s.nodes[id] or { panic('') }
			mut h := sn.host
			assert h.newest_log_version('g') == grp_proto_version, 'seed ${seed}: node ${id} log names ${h.newest_log_version('g')}'
			assert h.group_version('g') == grp_proto_version
		}
		// settled (no load), every node holds every committed entry
		s.heal()
		assert s.verdict() == '', 'seed ${seed}: ${s.verdict()}'
	}
}

// §5.2 Mixed versions (cx-platform-store#54): a voter that catches up from an
// image past the group's [group-version] entry records the version too — the
// leaseholder records it again after the image — and every member keeps it
// through a restart of all on logs compacted past the entry. Voter 3 stays
// down while the group records the version and compacts far past it (one
// compaction every 40 entries), so it can catch up only from an image.
fn test_a_voter_caught_up_from_an_image_past_the_version_entry_records_the_version() {
	for seed in 1 .. 4 {
		mut s := hs_new(u64(0x1854_0000 + seed), [u32(1), 2, 3])
		s.run(1500, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id in s.ids {
			mut sn := s.nodes[id] or { panic('') }
			mut h := sn.host
			assert h.group_version('g') == grp_proto_version, 'seed ${seed}: node ${id} at ${h.group_version('g')} before the kill'
		}
		s.kill(3)
		s.run(2500, 2)
		mut lead := s.holder()
		assert lead != 0 && lead != 3
		mut ln := s.nodes[lead] or { panic('') }
		mut lh := ln.host
		assert lh.newest_log_version('g') == grp_proto_version
		s.start(3)
		s.run(2500, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.images > 0, 'seed ${seed}: no image was installed'
		mut n3 := s.nodes[3] or { panic('') }
		mut h3 := n3.host
		assert h3.group_version('g') == grp_proto_version, 'seed ${seed}: node 3 at ${h3.group_version('g')} after catching up from an image'
		for id in s.ids {
			s.kill(id)
		}
		for id in s.ids {
			s.start(id)
		}
		s.run(1500, 2)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id in s.ids {
			mut sn := s.nodes[id] or { panic('') }
			mut h := sn.host
			assert h.group_version('g') == grp_proto_version, 'seed ${seed}: node ${id} at ${h.group_version('g')} after a restart of all'
			assert h.newest_log_version('g') == grp_proto_version, 'seed ${seed}: node ${id} log names ${h.newest_log_version('g')} after a restart of all'
		}
		s.heal()
		assert s.verdict() == '', 'seed ${seed}: ${s.verdict()}'
	}
}
