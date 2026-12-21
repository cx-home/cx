module store

import os
import testenv

// cx-private#784 S2: the replication group's consensus core
// (store_group_core.v), driven by a deterministic simulation — real time in
// 1 ms steps, each node's clock running at its own rate within the bound,
// a network that delays, drops, duplicates and reorders, partitions, kill -9
// with restart from what the node persisted — and checked at every step:
//   - election safety: at most one leader per term;
//   - lease safety: at most one node holds the lease at any real instant;
//   - state machine safety: every node applies the same entry at each index;
//   - leader completeness: a new leader's log holds every committed entry;
//   - no acknowledged proposal is lost: each one stays committed at its index.
// Property 1 of distributed_store §5.2 is checked on the history a client
// sees — appends and leaseholder reads with their invocation and answer times
// — by tooling/lincheck.cx, the history checker written in cx.
// The seeds replay exactly.

struct SimRng {
mut:
	x u64
}

fn (mut r SimRng) next() u64 {
	mut x := r.x
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.x = x
	return x
}

fn (mut r SimRng) intn(n int) int {
	if n <= 0 {
		return 0
	}
	return int(r.next() % u64(n))
}

fn (mut r SimRng) chance(ppm int) bool {
	return r.intn(1_000_000) < ppm
}

struct SimMsg {
	at i64
	m  GrpMsg
}

struct SimDisk {
mut:
	hard    GrpHard
	log     []GrpEntry
	applied []GrpEntry
}

@[heap]
struct SimNode {
	id u32
mut:
	node     &GrpNode = unsafe { nil }
	up       bool
	disk     SimDisk
	rate_ppm i64
	base     i64
	boots    u64
}

// the node's own monotonic clock at real time t
fn (sn &SimNode) local(t i64) i64 {
	return sn.base + t + t * sn.rate_ppm / 1_000_000
}

// a linearizable read waiting at a leaseholder for its barrier
struct SimRead {
	node  u32
	boots u64
	index u64
	inv   i64
	agg   string
}

struct SimPending {
	index u64
	term  u64
	data  string
}

@[heap]
struct Sim {
mut:
	rng      SimRng
	t        i64
	cfg      GrpCfg
	boot     GrpConf
	nodes    map[u32]&SimNode
	net      []SimMsg
	cut      map[u32]bool // a node cut off from every other
	drop_ppm int
	dup_ppm  int
	lat_lo   i64 = 200_000
	lat_hi   i64 = 3_000_000
	// what the checks hold
	leaders   map[u64]u32
	committed []GrpEntry
	pending   []SimPending
	acked     []SimPending
	nprop     int
	fail      string
	// failover: real time the leaseholder was killed, the worst gap seen
	killed_at    i64 = -1
	worst_gap    i64
	gaps         []i64 // every failover: kill to the next acknowledgement
	lease_holder u32
	// property 1: the client's history (record), a read every read_every ms,
	// and the mutation that serves reads at any voter without the barrier
	record      bool
	read_every  int
	stale_reads bool
	hist        []string
	invs        map[string]i64
	reads       []SimRead
	nreads      int
}

// the aggregate a proposal `p<n>` writes: two of them, alternating
fn sim_agg(data string) string {
	return if data[1..].int() % 2 == 0 { 'a' } else { 'b' }
}

// the values of `agg` a node has applied, in order
fn sim_vals(applied []GrpEntry, agg string) []string {
	mut out := []string{}
	for e in applied {
		if e.kind == .data && e.data.len > 1 && sim_agg(e.data.bytestr()) == agg {
			out << e.data.bytestr()
		}
	}
	return out
}

// the history as tooling/lincheck.cx reads it (times in microseconds); an
// append that never answered is open (ret=-1)
fn (s &Sim) history() string {
	mut b := '[history\n'
	for h in s.hist {
		b += '  ${h}\n'
	}
	for v, inv in s.invs {
		b += '  [append agg=${sim_agg(v)} val=${v} inv=${inv / 1000} ret=-1 seq=0]\n'
	}
	return b + ']\n'
}

fn (mut s Sim) issue_read() {
	ids := s.nodes.keys()
	id := ids[s.rng.intn(ids.len)]
	agg := if s.rng.intn(2) == 0 { 'a' } else { 'b' }
	sn := s.nodes[id] or { return }
	if !sn.up {
		return
	}
	if s.stale_reads {
		s.nreads++
		s.hist << '[read agg=${agg} inv=${s.t / 1000} ret=${s.t / 1000} vals="${sim_vals(sn.disk.applied,
			agg).join(' ')}"]'
		return
	}
	idx := sn.node.read_index() or { return }
	s.reads << SimRead{
		node:  id
		boots: sn.boots
		index: idx
		inv:   s.t
		agg:   agg
	}
}

// a read answers once its node has applied through the barrier; a node that
// died meanwhile never answers it
fn (mut s Sim) settle_reads() {
	mut keep := []SimRead{}
	for r in s.reads {
		sn := s.nodes[r.node] or { continue }
		if !sn.up || sn.boots != r.boots {
			continue
		}
		if u64(sn.disk.applied.len) < r.index {
			keep << r
			continue
		}
		s.nreads++
		s.hist << '[read agg=${r.agg} inv=${r.inv / 1000} ret=${s.t / 1000} vals="${sim_vals(sn.disk.applied,
			r.agg).join(' ')}"]'
	}
	s.reads = keep
}

// one fault, chosen by the seed: a voter killed or restarted, a voter cut off
// or reconnected, the leaseholder killed (kill -9), the network healed, or
// every voter restarted
fn (mut s Sim) chaos() {
	ids := s.nodes.keys()
	id := ids[s.rng.intn(ids.len)]
	mut sn := s.nodes[id] or { panic('') }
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
			for k in ids {
				x := s.nodes[k] or { continue }
				if !x.up {
					s.start(k)
				}
			}
		}
	}
}

// grp_lincheck runs tooling/lincheck.cx over a history; its verdict line
fn grp_lincheck(history string, tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_lincheck_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, '${tag}.cx')
	os.write_file(path, history) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'lincheck.cx'))
	r := os.execute('${testenv.cx_bin()} --data=${path} ${checker}')
	return r.output
}

fn sim_new(seed u64, voters []u32, extra []u32) &Sim {
	mut s := &Sim{
		rng:  SimRng{
			x: seed * 0x9E3779B97F4A7C15 + 1
		}
		boot: GrpConf{
			voters: voters.clone()
		}
	}
	mut all := voters.clone()
	all << extra
	for id in all {
		mut sn := &SimNode{
			id:       id
			rate_ppm: i64(s.rng.intn(18_000)) - 9_000 // within rho = 10,000 ppm
			base:     i64(s.rng.intn(1_000_000_000))
		}
		s.nodes[id] = sn
		s.start(id)
	}
	return s
}

fn (mut s Sim) start(id u32) {
	mut sn := s.nodes[id] or { panic('no node ${id}') }
	sn.boots++
	sn.node = grp_node_open(id, s.boot, s.cfg, s.rng.next(), sn.local(s.t), sn.disk.hard,
		sn.disk.log, u64(sn.disk.applied.len))
	sn.up = true
}

fn (mut s Sim) kill(id u32) {
	mut sn := s.nodes[id] or { panic('no node ${id}') }
	sn.up = false
	sn.node = unsafe { nil }
	// what it had in flight to others still arrives; what was sent to it is lost
	mut keep := []SimMsg{}
	for m in s.net {
		if m.m.to != id {
			keep << m
		}
	}
	s.net = keep
}

fn (mut s Sim) failf(msg string) {
	if s.fail == '' {
		s.fail = 't=${s.t / 1_000_000}ms: ${msg}'
	}
}

// drain carries out a node's GrpReady: persist, then send, then apply.
fn (mut s Sim) drain(id u32) {
	mut sn := s.nodes[id] or { return }
	for sn.up {
		r := sn.node.take_ready()
		if r.empty() {
			break
		}
		if r.hard_changed {
			sn.disk.hard = r.hard
		}
		if r.truncate_from > 0 && int(r.truncate_from) - 1 < sn.disk.log.len {
			if r.truncate_from <= u64(sn.disk.applied.len) {
				s.failf('node ${id} cuts applied entry ${r.truncate_from}')
			}
			sn.disk.log = sn.disk.log[..int(r.truncate_from) - 1].clone()
		}
		for e in r.entries {
			if e.index != u64(sn.disk.log.len) + 1 {
				s.failf('node ${id} persists entry ${e.index} after ${sn.disk.log.len}')
				return
			}
			sn.disk.log << e
		}
		if sn.node.role() == .leader {
			sn.node.persisted(u64(sn.disk.log.len))
		}
		for m in r.msgs {
			s.send(m)
		}
		for e in r.committed {
			s.apply(mut sn, e)
		}
	}
	if sn.up && sn.node.role() == .leader {
		term := sn.node.term()
		if l := s.leaders[term] {
			if l != id {
				s.failf('two leaders in term ${term}: ${l} and ${id}')
			}
		} else {
			s.leaders[term] = id
			// leader completeness
			for c in s.committed {
				got := sn.node.entry(c.index) or {
					s.failf('leader ${id} of term ${term} lacks committed entry ${c.index}')
					break
				}
				if got.term != c.term {
					s.failf('leader ${id} of term ${term} holds term ${got.term} at committed index ${c.index}, not ${c.term}')
				}
			}
		}
	}
}

fn (mut s Sim) apply(mut sn SimNode, e GrpEntry) {
	if e.index != u64(sn.disk.applied.len) + 1 {
		s.failf('node ${sn.id} applies ${e.index} after ${sn.disk.applied.len}')
		return
	}
	sn.disk.applied << e
	i := int(e.index) - 1
	if i < s.committed.len {
		c := s.committed[i]
		if c.term != e.term || c.data != e.data || c.kind != e.kind {
			s.failf('node ${sn.id} applies term ${e.term} at ${e.index}; committed is term ${c.term}')
		}
	} else if i == s.committed.len {
		s.committed << e
	} else {
		s.failf('committed sequence skips to ${e.index}')
	}
	if sn.node.role() == .leader {
		// the leaseholder acknowledges its own proposals as they apply
		mut keep := []SimPending{}
		for p in s.pending {
			if p.index == e.index && p.term == e.term {
				s.acked << p
				if s.record {
					agg := sim_agg(p.data)
					seq := sim_vals(sn.disk.applied, agg).len
					inv := s.invs[p.data] or { 0 }
					s.invs.delete(p.data)
					s.hist << '[append agg=${agg} val=${p.data} inv=${inv / 1000} ret=${s.t / 1000} seq=${seq}]'
				}
				if s.killed_at >= 0 {
					gap := s.t - s.killed_at
					if gap > s.worst_gap {
						s.worst_gap = gap
					}
					s.gaps << gap
					s.killed_at = -1
				}
			} else if p.index > e.index {
				keep << p
			}
		}
		s.pending = keep
	}
}

fn (mut s Sim) send(m GrpMsg) {
	if s.rng.chance(s.drop_ppm) {
		return
	}
	n := if s.rng.chance(s.dup_ppm) { 2 } else { 1 }
	for _ in 0 .. n {
		lat := s.lat_lo + i64(s.rng.intn(int(s.lat_hi - s.lat_lo)))
		s.net << SimMsg{
			at: s.t + lat
			m:  m
		}
	}
}

// step advances real time by 1 ms: deliver what is due, tick every node,
// maybe propose, check.
fn (mut s Sim) step(propose_every int) {
	s.t += 1_000_000
	mut due := []SimMsg{}
	mut later := []SimMsg{}
	for m in s.net {
		if m.at <= s.t {
			due << m
		} else {
			later << m
		}
	}
	s.net = later
	for m in due {
		mut sn := s.nodes[m.m.to] or { continue }
		if !sn.up || s.cut[m.m.to] || s.cut[m.m.from] {
			continue
		}
		sn.node.step(sn.local(s.t), m.m)
		s.drain(m.m.to)
	}
	for id, mut sn in s.nodes {
		if sn.up {
			sn.node.tick(sn.local(s.t))
			s.drain(id)
		}
	}
	if propose_every > 0 && int(s.t / 1_000_000) % propose_every == 0 {
		for id, mut sn in s.nodes {
			if sn.up && sn.node.holds_lease() {
				s.nprop++
				data := 'p${s.nprop}'
				idx := sn.node.propose(data.bytes()) or { break }
				if s.record {
					s.invs[data] = s.t
				}
				s.pending << SimPending{
					index: idx
					term:  sn.node.term()
					data:  data
				}
				sn.node.broadcast()
				s.drain(id)
				break
			}
		}
	}
	if s.read_every > 0 && int(s.t / 1_000_000) % s.read_every == 0 {
		s.issue_read()
	}
	if s.reads.len > 0 {
		s.settle_reads()
	}
	// lease safety at this real instant
	mut holders := []u32{}
	for id, sn in s.nodes {
		if sn.up && sn.node.holds_lease() {
			holders << id
		}
	}
	if holders.len > 1 {
		s.failf('two leaseholders at once: ${holders}')
	}
	if holders.len == 1 {
		s.lease_holder = holders[0]
	}
}

fn (mut s Sim) run(ms int, propose_every int) {
	for _ in 0 .. ms {
		s.step(propose_every)
		if s.fail != '' {
			return
		}
	}
}

fn (s &Sim) holder() u32 {
	for id, sn in s.nodes {
		if sn.up && sn.node.holds_lease() {
			return id
		}
	}
	return 0
}

// every acknowledged proposal is committed at its index, with its term
fn (s &Sim) check_acked() string {
	for a in s.acked {
		i := int(a.index) - 1
		if i >= s.committed.len {
			return 'acknowledged ${a.data} at ${a.index} is past the committed end ${s.committed.len}'
		}
		c := s.committed[i]
		if c.term != a.term || c.data.bytestr() != a.data {
			return 'acknowledged ${a.data} at ${a.index} was replaced'
		}
	}
	return ''
}

fn (mut s Sim) heal_and_settle() {
	s.cut = map[u32]bool{}
	s.drop_ppm = 0
	s.dup_ppm = 0
	for id in s.nodes.keys() {
		sn := s.nodes[id] or { continue }
		if !sn.up {
			s.start(id)
		}
	}
	s.run(3000, 5)
	s.run(1500, 0)
}

fn test_a_group_elects_one_leaseholder_and_replicates() {
	mut s := sim_new(1, [u32(1), 2, 3], [])
	s.run(4000, 5)
	assert s.fail == '', s.fail
	assert s.holder() != 0, 'a leaseholder after 4 s'
	assert s.acked.len > 300, 'acknowledged ${s.acked.len} of ${s.nprop}'
	assert s.check_acked() == ''
	s.run(1000, 0)
	for _, sn in s.nodes {
		assert sn.disk.applied.len == s.committed.len, 'node ${sn.id} applied ${sn.disk.applied.len} of ${s.committed.len}'
	}
}

fn test_a_group_keeps_safety_under_kills_partitions_loss_and_clock_skew() {
	for seed in 1 .. 13 {
		voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
		mut s := sim_new(u64(seed), voters, [])
		s.drop_ppm = 20_000
		s.dup_ppm = 10_000
		for _ in 0 .. 60 {
			s.run(150 + s.rng.intn(400), 3)
			if s.fail != '' {
				break
			}
			s.chaos()
		}
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		s.heal_and_settle()
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.check_acked() == '', 'seed ${seed}: ${s.check_acked()}'
		assert s.holder() != 0, 'seed ${seed}: a leaseholder after healing'
		for _, sn in s.nodes {
			assert sn.disk.applied.len == s.committed.len, 'seed ${seed}: node ${sn.id} applied ${sn.disk.applied.len} of ${s.committed.len}'
		}
		assert s.acked.len > 100, 'seed ${seed}: acknowledged ${s.acked.len}'
	}
}

fn test_a_killed_leaseholder_is_replaced_within_a_second() {
	for seed in 1 .. 6 {
		mut s := sim_new(u64(100 + seed), [u32(1), 2, 3], [])
		s.run(2000, 2)
		for _ in 0 .. 15 {
			h := s.holder()
			assert h != 0, 'seed ${seed}: a leaseholder before the kill'
			s.kill(h)
			s.killed_at = s.t
			s.run(1500, 2)
			s.start(h)
			s.run(1500, 2)
			assert s.fail == '', 'seed ${seed}: ${s.fail}'
		}
		assert s.check_acked() == ''
		assert s.worst_gap > 0
		assert s.worst_gap < 1_000_000_000, 'seed ${seed}: a new leaseholder took ${s.worst_gap / 1_000_000} ms'
	}
}

fn test_a_voter_is_replaced_through_the_joint_configuration() {
	for seed in 1 .. 6 {
		mut s := sim_new(u64(200 + seed), [u32(1), 2, 3], [u32(4)])
		s.drop_ppm = 10_000
		s.run(2000, 3)
		h := s.holder()
		assert h != 0
		mut sn := s.nodes[h] or { panic('') }
		// voter 3 leaves and 4 joins (when 3 holds the lease, it hands over)
		want := [u32(1), 2, 4]
		sn.node.change_voters(want) or { panic(err) }
		sn.node.broadcast()
		s.drain(h)
		s.run(4000, 3)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		s.heal_and_settle()
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		for id, x in s.nodes {
			if x.up && id in want {
				c := x.node.conf()
				assert !c.is_joint(), 'seed ${seed}: node ${id} still joint'
				mut got := c.voters.clone()
				got.sort()
				mut w := want.clone()
				w.sort()
				assert got == w, 'seed ${seed}: node ${id} voters ${got}, want ${w}'
			}
		}
		assert s.check_acked() == ''
		lh := s.holder()
		assert lh in want, 'seed ${seed}: leaseholder ${lh} is a voter of the new configuration'
	}
}

// distributed_store.md §5.2 Leaseholder transfer: the leaseholder gives up
// its lease at once and refuses appends naming the target; the target holds
// the lease within an election timeout. A transfer to a voter cut off from
// the others is abandoned: the old leaseholder steps down and the group
// elects as usual. Lease safety is checked at every step, as always.
fn test_a_leaseholder_transfer_moves_the_lease_and_an_abandoned_one_steps_down() {
	for seed in 1 .. 7 {
		voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
		mut s := sim_new(u64(300 + seed), voters, [])
		s.dup_ppm = 10_000
		s.run(2000, 3)
		for k in 0 .. 6 {
			h := s.holder()
			assert h != 0, 'seed ${seed}: a leaseholder before transfer ${k}'
			mut sn := s.nodes[h] or { panic('') }
			others := voters.filter(it != h)
			to := others[s.rng.intn(others.len)]
			// what a transfer refuses
			if k == 0 {
				if _ := sn.node.transfer(h) {
					assert false, 'seed ${seed}: a transfer to itself'
				}
				if _ := sn.node.transfer(9) {
					assert false, 'seed ${seed}: a transfer to a node that is not a voter'
				}
				mut f := s.nodes[to] or { panic('') }
				if _ := f.node.transfer(h) {
					assert false, 'seed ${seed}: a transfer at a follower'
				} else {
					assert err.msg().starts_with('not-leaseholder'), 'seed ${seed}: ${err.msg()}'
				}
			}
			cut := k % 3 == 2
			if cut {
				s.cut[to] = true
			}
			sn.node.transfer(to) or { panic('seed ${seed}: ${err.msg()}') }
			assert !sn.node.holds_lease(), 'seed ${seed}: the lease is given up at once'
			assert sn.node.leader() == to, 'seed ${seed}: clients are sent to the target'
			if _ := sn.node.propose('x'.bytes()) {
				assert false, 'seed ${seed}: an append taken during the transfer'
			}
			if _ := sn.node.transfer(to) {
				assert false, 'seed ${seed}: a second transfer while one is in progress'
			}
			t0 := sn.node.term()
			s.drain(h)
			start := s.t
			mut took := i64(-1)
			mut stepped := false
			for _ in 0 .. 1500 {
				s.step(3)
				assert s.fail == '', 'seed ${seed}: ${s.fail}'
				if took < 0 && s.holder() == to {
					took = s.t - start
				}
				// the old leaseholder never takes its lease back in its term
				assert !(sn.node.holds_lease() && sn.node.term() == t0), 'seed ${seed}: ${h} took its lease back in term ${t0}'
				if sn.node.role() != .leader {
					stepped = true
				}
			}
			assert stepped, 'seed ${seed}: ${h} stepped down'
			if cut {
				assert sn.node.transfer_abandoned(), 'seed ${seed}: the transfer to cut-off ${to} is abandoned'
				assert took < 0, 'seed ${seed}: cut-off ${to} took the lease'
				assert s.holder() != 0, 'seed ${seed}: a leaseholder after the abandoned transfer'
				s.cut = map[u32]bool{}
				s.run(1000, 3)
			} else {
				assert took >= 0 && took <= s.cfg.election_hi, 'seed ${seed}: ${to} took the lease in ${took / 1_000_000} ms'
				assert !sn.node.transfer_abandoned(), 'seed ${seed}: a completed transfer is not abandoned'
				assert sn.node.transferring() == 0
			}
		}
		s.heal_and_settle()
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.check_acked() == '', 'seed ${seed}: ${s.check_acked()}'
		for _, x in s.nodes {
			assert x.disk.applied.len == s.committed.len, 'seed ${seed}: node ${x.id} applied ${x.disk.applied.len} of ${s.committed.len}'
		}
	}
}

// distributed_store.md §5.2 Leaseholder transfer: the target names itself as
// the leader while it campaigns on the timeout-now, and it holds the lease
// from its vote requests' send time once a majority grants them: it takes an
// append in the step it wins, before any heartbeat round of its own is
// acknowledged (the old leaseholder gave its lease up; a voter that grants a
// transfer vote starts its lease wait over). Lease safety is checked at
// every step, as always.
fn test_a_transfer_target_holds_the_lease_from_its_vote_round() {
	mut wins := 0
	for seed in 1 .. 9 {
		voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
		mut s := sim_new(u64(500 + seed), voters, [])
		s.run(2000, 3)
		for _ in 0 .. 5 {
			h := s.holder()
			assert h != 0, 'seed ${seed}: a leaseholder before the transfer'
			mut sn := s.nodes[h] or { panic('') }
			others := voters.filter(it != h)
			to := others[s.rng.intn(others.len)]
			t0 := sn.node.term()
			sn.node.transfer(to) or { panic('seed ${seed}: ${err.msg()}') }
			s.drain(h)
			mut tn := s.nodes[to] or { panic('') }
			mut campaigned := false
			mut won := false
			for _ in 0 .. 600 {
				s.step(0)
				assert s.fail == '', 'seed ${seed}: ${s.fail}'
				if tn.node.term() > t0 && tn.node.role() == .candidate {
					campaigned = true
					assert tn.node.leader() == to, 'seed ${seed}: the transfer candidate ${to} names leader ${tn.node.leader()}'
				}
				if tn.node.term() > t0 && tn.node.role() == .leader {
					// the step it wins in: its heartbeat round is not answered yet
					assert tn.node.holds_lease(), 'seed ${seed}: ${to} won term ${tn.node.term()} without the lease'
					tn.node.propose('t${seed}'.bytes()) or {
						panic('seed ${seed}: ${to} refused an append in the step it won: ${err.msg()}')
					}
					tn.node.broadcast()
					s.drain(to)
					won = true
					break
				}
			}
			assert won, 'seed ${seed}: ${to} won the transfer'
			if campaigned {
				wins++
			}
			s.run(1000, 3)
		}
		s.heal_and_settle()
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.check_acked() == '', 'seed ${seed}: ${s.check_acked()}'
	}
	// most campaigns were seen between the timeout-now and the win
	assert wins >= 20, '${wins} transfer campaigns observed'
}

// transfers started at random moments under kills, partitions, loss,
// duplication and clock-rate skew keep every safety property
fn test_leaseholder_transfers_under_faults_keep_safety() {
	mut started := 0
	for seed in 1 .. 13 {
		voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
		mut s := sim_new(u64(400 + seed), voters, [])
		s.drop_ppm = 20_000
		s.dup_ppm = 10_000
		for _ in 0 .. 60 {
			s.run(100 + s.rng.intn(400), 3)
			if s.fail != '' {
				break
			}
			if s.rng.intn(2) == 0 {
				h := s.holder()
				if h != 0 {
					mut sn := s.nodes[h] or { panic('') }
					others := voters.filter(it != h)
					to := others[s.rng.intn(others.len)]
					if _ := sn.node.transfer(to) {
						started++
						s.drain(h)
					}
				}
			} else {
				s.chaos()
			}
		}
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		s.heal_and_settle()
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.check_acked() == '', 'seed ${seed}: ${s.check_acked()}'
		assert s.holder() != 0, 'seed ${seed}: a leaseholder after healing'
		for _, x in s.nodes {
			assert x.disk.applied.len == s.committed.len, 'seed ${seed}: node ${x.id} applied ${x.disk.applied.len} of ${s.committed.len}'
		}
	}
	// the faults met many transfers, not a handful
	assert started >= 60, '${started} transfers started over 12 seeds'
}

fn test_a_whole_group_restarts_with_every_committed_entry() {
	mut s := sim_new(300, [u32(1), 2, 3], [])
	s.run(3000, 3)
	n := s.committed.len
	assert n > 100
	for id in [u32(1), 2, 3] {
		s.kill(id)
	}
	s.run(100, 0)
	for id in [u32(1), 2, 3] {
		s.start(id)
	}
	s.run(3000, 3)
	assert s.fail == '', s.fail
	assert s.committed.len > n
	assert s.check_acked() == ''
}

// Raft's commit rule (the "figure 8" case): an entry of an older term is
// never committed by counting its copies; it commits with the first entry
// of the leader's own term that a majority holds.
fn test_an_older_term_entry_commits_only_with_one_of_the_leaders_term() {
	cfg := GrpCfg{}
	old := [
		GrpEntry{
			term:  2
			index: 1
			kind:  .data
			data:  'a'.bytes()
		},
		GrpEntry{
			term:  2
			index: 2
			kind:  .data
			data:  'b'.bytes()
		},
	]
	mut n := grp_node_open(1, GrpConf{ voters: [u32(1), 2, 3] }, cfg, 7, 0, GrpHard{
		term: 5
		vote: 1
	}, old, 0)
	mut t := i64(0)
	// past the vote window and the election timeout: the pre-vote goes out
	for n.role() == .follower && t < 2_000_000_000 {
		t += 10_000_000
		n.tick(t)
		r := n.take_ready()
		if r.msgs.any(it.kind == .prevote) {
			break
		}
	}
	n.step(t, GrpMsg{
		kind:    .prevote_resp
		from:    2
		to:      1
		term:    6
		granted: true
	})
	assert n.role() == .candidate && n.term() == 6
	n.step(t, GrpMsg{
		kind:    .vote_resp
		from:    2
		to:      1
		term:    6
		granted: true
	})
	assert n.role() == .leader
	r := n.take_ready()
	assert r.entries.len == 1 && r.entries[0].kind == .noop && r.entries[0].index == 3
	n.persisted(3)
	// voter 2 holds the two term-2 entries: a majority holds them, but they
	// are not the leader's term
	n.step(t, GrpMsg{
		kind:  .append_resp
		from:  2
		to:    1
		term:  6
		ok:    true
		index: 2
		round: 1
	})
	assert n.commit_index() == 0, 'an older-term entry committed by counting'
	n.step(t, GrpMsg{
		kind:  .append_resp
		from:  2
		to:    1
		term:  6
		ok:    true
		index: 3
		round: 1
	})
	assert n.commit_index() == 3
	got := n.take_ready().committed
	assert got.len == 3 && got[0].data == 'a'.bytes() && got[2].kind == .noop
}

// Property 1 (§5.2): per aggregate, the acknowledged appends and the
// leaseholder's reads are linearizable — the history checker over histories
// taken under leaseholder kills, partitions, loss, duplication and clock-rate
// skew within the bound (every node's clock runs at its own rate, |rate| <
// rho). Reads go to a random voter; only the leaseholder answers, after its
// read barrier.
fn test_reads_at_the_leaseholder_are_linearizable_under_faults() {
	for seed in 1 .. 5 {
		mut s := sim_new(u64(400 + seed), [u32(1), 2, 3], [])
		s.record = true
		s.read_every = 3
		s.drop_ppm = 20_000
		s.dup_ppm = 10_000
		for _ in 0 .. 25 {
			s.run(150 + s.rng.intn(400), 7)
			if s.fail != '' {
				break
			}
			s.chaos()
		}
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		s.cut = map[u32]bool{}
		s.drop_ppm = 0
		for id in s.nodes.keys() {
			sn := s.nodes[id] or { continue }
			if !sn.up {
				s.start(id)
			}
		}
		s.run(1500, 7)
		s.run(500, 0)
		assert s.fail == '', 'seed ${seed}: ${s.fail}'
		assert s.acked.len > 200, 'seed ${seed}: acknowledged ${s.acked.len}'
		assert s.nreads > 200, 'seed ${seed}: answered ${s.nreads} reads'
		v := grp_lincheck(s.history(), 'seed${seed}')
		assert v.starts_with('[lincheck ok=true'), 'seed ${seed}: ${v}'
	}
}

// The checker is not vacuous: the same histories with reads served at any
// voter, without the barrier (the replica profile passed off as
// linearizable), are refused.
fn test_the_history_checker_refuses_reads_without_the_barrier() {
	mut refused := 0
	for seed in 1 .. 5 {
		mut s := sim_new(u64(400 + seed), [u32(1), 2, 3], [])
		s.record = true
		s.read_every = 3
		s.stale_reads = true
		s.drop_ppm = 20_000
		s.dup_ppm = 10_000
		for _ in 0 .. 25 {
			s.run(150 + s.rng.intn(400), 7)
			s.chaos()
		}
		v := grp_lincheck(s.history(), 'stale${seed}')
		assert v.starts_with('[lincheck ok='), 'seed ${seed}: ${v}'
		if v.starts_with('[lincheck ok=false') {
			refused++
		}
	}
	assert refused >= 3, 'the checker refused ${refused} of 4 histories without the barrier'
}

// tooling/lincheck.cx refuses each kind of violation, and passes concurrent
// histories that have a linearization
fn test_the_history_checker_refuses_each_kind_of_violation() {
	bad := {
		'stale-read':      '[append agg=a val=p1 inv=1 ret=100 seq=1] [read agg=a inv=150 ret=200 vals=""]'
		'future-read':     '[read agg=a inv=10 ret=20 vals="p1"] [append agg=a val=p1 inv=30 ret=40 seq=1]'
		'wrong-position':  '[append agg=a val=p1 inv=1 ret=10 seq=1] [append agg=a val=p2 inv=1 ret=10 seq=2] [read agg=a inv=20 ret=30 vals="p2 p1"]'
		'not-a-prefix':    '[append agg=a val=p1 inv=1 ret=-1 seq=0] [append agg=a val=p2 inv=1 ret=-1 seq=0] [read agg=a inv=20 ret=30 vals="p1 p2"] [read agg=a inv=40 ret=50 vals="p2"]'
		'never-appended':  '[read agg=a inv=20 ret=30 vals="zz"]'
		'non-monotonic':   '[append agg=a val=p1 inv=1 ret=-1 seq=0] [append agg=a val=p2 inv=1 ret=-1 seq=0] [read agg=a inv=20 ret=50 vals="p1 p2"] [read agg=a inv=60 ret=70 vals="p1"]'
		'appends-reorder': '[append agg=a val=p1 inv=1 ret=10 seq=2] [append agg=a val=p2 inv=20 ret=30 seq=1]'
		'duplicate-seq':   '[append agg=a val=p1 inv=1 ret=10 seq=1] [append agg=a val=p2 inv=1 ret=30 seq=1]'
		'read-twice':      '[append agg=a val=p1 inv=1 ret=-1 seq=0] [read agg=a inv=20 ret=30 vals="p1 p1"]'
	}
	for name, h in bad {
		v := grp_lincheck('[history ${h}]', 'bad-${name}')
		assert v.starts_with('[lincheck ok=false'), '${name}: ${v}'
	}
	good := {
		'concurrent': '[append agg=a val=p1 inv=1 ret=50 seq=2] [append agg=a val=p2 inv=2 ret=40 seq=1] [read agg=a inv=3 ret=45 vals="p2"] [read agg=a inv=46 ret=60 vals="p2 p1"] [append agg=a val=p3 inv=55 ret=-1 seq=0]'
		'two-aggs':   '[append agg=a val=p1 inv=100 ret=250 seq=1] [append agg=a val=p2 inv=120 ret=-1 seq=0] [read agg=a inv=130 ret=300 vals="p1 p2"] [append agg=b val=q1 inv=10 ret=20 seq=1]'
	}
	for name, h in good {
		v := grp_lincheck('[history ${h}]', 'good-${name}')
		assert v.starts_with('[lincheck ok=true'), '${name}: ${v}'
	}
}

// The fault harness's simulation part (cx-platform-store#18 §4;
// tooling/group_faults.cx runs it). Off unless CX_GROUP_FAULTS is set. Each
// scenario runs once per seed — CX_GROUP_FAULTS_SEEDS seeds from 1 (100
// unless set), or the one seed CX_GROUP_FAULTS_SEED, which replays a printed
// row exactly — and prints one `[run …]` row: what ran, what was
// acknowledged, the worst failover, and pass or the first violation. The
// test fails if any row did.
fn gf_env_int(name string, d int) int {
	v := os.getenv(name)
	return if v == '' { d } else { v.int() }
}

fn gf_row(scenario string, seed u64, s &Sim, ms int, extra string) string {
	mut why := s.fail
	if why == '' {
		why = s.check_acked()
	}
	if why == '' && s.holder() == 0 {
		why = 'no leaseholder after healing'
	}
	if why == '' {
		for _, sn in s.nodes {
			if sn.up && sn.disk.applied.len != s.committed.len {
				why = 'node ${sn.id} applied ${sn.disk.applied.len} of ${s.committed.len}'
				break
			}
		}
	}
	res := if why == '' { 'pass' } else { 'fail' }
	q := why.replace("'", '"')
	return "[run part=sim scenario=${scenario} seed=${seed} voters=${s.boot.voters.len} sim-ms=${ms} proposals=${s.nprop} acked=${s.acked.len} committed=${s.committed.len} worst-failover-ms=${s.worst_gap / 1_000_000} failovers='${s.gaps.map(it / 1_000_000).map(it.str()).join(' ')}'${extra} result=${res} why='${q}']"
}

fn gf_heal(mut s Sim) {
	s.cut = map[u32]bool{}
	s.drop_ppm = 0
	s.dup_ppm = 0
	for id in s.nodes.keys() {
		sn := s.nodes[id] or { continue }
		if !sn.up {
			s.start(id)
		}
	}
	s.run(1500, 0)
}

// chaos: kills, restarts, a node cut off, the leaseholder killed, healing —
// with 2 % loss, 1 % duplication, every clock at its own rate within rho
fn gf_chaos(seed u64) string {
	voters := if seed % 3 == 0 { [u32(1), 2, 3, 4, 5] } else { [u32(1), 2, 3] }
	mut s := sim_new(0x1800_0000 + seed, voters, [])
	s.drop_ppm = 20_000
	s.dup_ppm = 10_000
	mut ms := 0
	for _ in 0 .. 60 {
		d := 150 + s.rng.intn(400)
		s.run(d, 3)
		ms += d
		if s.fail != '' {
			break
		}
		s.chaos()
	}
	if s.fail == '' {
		gf_heal(mut s)
		ms += 1500
	}
	return gf_row('chaos', seed, s, ms, '')
}

// leaseholder-kill: kill -9 the leaseholder fifteen times under load, each
// restarted 1.5 s later
fn gf_kill(seed u64) string {
	mut s := sim_new(0x1801_0000 + seed, [u32(1), 2, 3], [])
	s.run(2000, 2)
	mut ms := 2000
	for _ in 0 .. 15 {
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
		// settle: the last proposals' entries reach every voter
		s.run(1000, 0)
		ms += 1000
	}
	// liveness here; the bar (p99 < 1 s) is the table's, over every run's failovers
	if s.fail == '' && s.worst_gap >= 3_000_000_000 {
		s.failf('a new leaseholder took ${s.worst_gap / 1_000_000} ms (liveness: < 3000)')
	}
	return gf_row('leaseholder-kill', seed, s, ms, '')
}

// reads-under-faults: chaos with a read every 3 ms at a random voter, the
// history judged by tooling/lincheck.cx (linearizable per aggregate)
fn gf_reads(seed u64) string {
	mut s := sim_new(0x1802_0000 + seed, [u32(1), 2, 3], [])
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
		gf_heal(mut s)
		s.run(500, 0)
		ms += 2000
		v := grp_lincheck(s.history(), 'gf${seed}')
		lin = if v.starts_with('[lincheck ok=true') { 'ok' } else { 'refused' }
		if lin != 'ok' {
			s.failf('lincheck: ${v.trim_space()}')
		}
	}
	return gf_row('reads-under-faults', seed, s, ms, ' reads=${s.nreads} lincheck=${lin}')
}

fn test_the_fault_harness_simulation() {
	if os.getenv('CX_GROUP_FAULTS') == '' {
		return
	}
	one := gf_env_int('CX_GROUP_FAULTS_SEED', 0)
	n := gf_env_int('CX_GROUP_FAULTS_SEEDS', 100)
	// CX_GROUP_FAULTS_SEED_FROM: seeds from..from+n-1 (a long run in chunks)
	from := gf_env_int('CX_GROUP_FAULTS_SEED_FROM', 1)
	seeds := if one > 0 { [u64(one)] } else { []u64{len: n, init: u64(index + from)} }
	only := os.getenv('CX_GROUP_FAULTS_SCENARIO')
	// the rows go to CX_GROUP_FAULTS_OUT (the V test runner shows a passing
	// test's stdout only when it fails), and to stdout as well
	out_path := os.getenv('CX_GROUP_FAULTS_OUT')
	mut out := []string{}
	mut failed := 0
	for seed in seeds {
		mut rows := []string{}
		if only in ['', 'chaos'] {
			rows << gf_chaos(seed)
		}
		if only in ['', 'leaseholder-kill'] {
			rows << gf_kill(seed)
		}
		if only in ['', 'reads-under-faults'] && (one > 0 || only != '' || seed % 10 == 1) {
			rows << gf_reads(seed)
		}
		for r in rows {
			println(r)
			out << r
			if r.contains(' result=fail ') {
				failed++
			}
		}
	}
	if out_path != '' {
		os.write_file(out_path, out.join('\n') + '\n') or { panic('${out_path}: ${err.msg()}') }
	}
	assert failed == 0, '${failed} run(s) failed; each row names its seed'
}
