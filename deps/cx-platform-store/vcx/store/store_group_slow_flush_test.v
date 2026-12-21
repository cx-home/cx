module store

import sync
import time

// cx-private#2060 at 10 M (box-p-p2m2e, store e0b01ed: 19 elections of g1, 40
// appends refused 'no leaseholder took the journal-append'). With the applies
// off the drainer, the stacks sampled at each election still had the
// leaseholder's drainer in its group log's flush: F_FULLFSYNC
// (GroupFileDisk.append_flush -> HeldAppend.append -> fcntl) in 85-95 of
// ~90 samples over 3 s, every election, under six daemons' disk load. The
// drainer is the only thread that sends what the ticker queues, so one flush
// longer than an election timeout silences the leaseholder: no heartbeat
// leaves until the flush returns, and its voters campaign against it. The
// leaseholder must keep its term through one slow flush of its own log, and
// every append be answered as proposed.

@[heap]
struct SfSlow {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	armed bool
	slept int
}

// SfDisk — the group log in memory; an armed flush stalls once (fcntl under
// disk load)
@[heap]
struct SfDisk {
mut:
	data []u8
	slow &SfSlow
}

fn (mut d SfDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d SfDisk) append_flush(rec []u8) ! {
	d.data << rec
	d.slow.mu.@lock()
	stall := d.slow.armed
	d.slow.armed = false
	d.slow.mu.unlock()
	if stall {
		time.sleep(sf_slow_ms * time.millisecond)
		d.slow.mu.@lock()
		d.slow.slept++
		d.slow.mu.unlock()
	}
}

fn (mut d SfDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d SfDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d SfDisk) close() {}

@[heap]
struct SfNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct SfLink {
	from u32
mut:
	net &SfNet
}

fn (mut t SfLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

const sf_slow_ms = 1200
const sf_count = 20

fn test_a_leaseholder_keeps_its_term_through_one_flush_of_its_log_longer_than_an_election_timeout() {
	mut net := &SfNet{}
	mut slow := map[u32]&SfSlow{}
	for id in [u32(1), 2, 3] {
		s := &SfSlow{}
		slow[id] = s
		mut h := group_host_open_on(id, &SfDisk{
			data: grp_log_magic.bytes()
			slow: s
		}, GrpCfg{}, SfLink{
			from: id
			net:  net
		}, fn (group string, e GrpEntry) string {
			return 'ok ${e.index}'
		}, u64(time.now().unix_nano()) ^ (u64(id) << 32)) or { panic(err) }
		h.quiet = true
		h.add_group('g', [u32(1), 2, 3], 0)
		net.mu.@lock()
		net.hosts[id] = h
		net.mu.unlock()
		h.start()
	}
	defer {
		for _, mut h in net.hosts {
			h.stop()
		}
	}
	mut lh := u32(0)
	for _ in 0 .. 300 {
		for id in [u32(1), 2, 3] {
			mut h := net.hosts[id] or { continue }
			st := h.status('g') or { continue }
			if st.leaseholder {
				lh = id
			}
		}
		if lh != 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert lh != 0, 'a leaseholder within 3 s'
	mut leader := net.hosts[lh] or { panic('') }
	time.sleep(200 * time.millisecond)
	t0 := (leader.status('g') or { panic('no group') }).term
	// the leaseholder's next flush of its log stalls, with appends behind it
	mut s := slow[lh] or { panic('') }
	s.mu.@lock()
	s.armed = true
	s.mu.unlock()
	mut ws := []&GroupWaiter{}
	for i in 0 .. sf_count {
		ws << leader.submit('g', 'a${i}'.bytes()) or { panic('submit ${i}: ${err.msg()}') }
		if i == 0 {
			leader.kick_drain()
		}
	}
	leader.kick_drain()
	deadline := time.now().add(10 * time.second)
	for {
		mut open := 0
		for mut w in ws {
			done, _, _ := w.answer()
			if !done {
				open++
			}
		}
		if open == 0 || time.now() > deadline {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	mut refused := []string{}
	for i, mut w in ws {
		done, res, err := w.answer()
		if !done || err != '' || !res.starts_with('ok ') {
			refused << 'a${i}: done=${done} res=${res} err=${err}'
		}
	}
	s.mu.@lock()
	slept := s.slept
	s.mu.unlock()
	mut terms := []string{}
	mut churned := false
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		st := h.status('g') or { continue }
		terms << 'n${id} term ${st.term} leader ${st.leader} applied ${st.applied}/${st.commit}'
		if st.term != t0 || st.leader != lh {
			churned = true
		}
	}
	assert slept == 1, 'the leaseholder flushed its log with the stall (slept ${slept})'
	assert refused.len == 0, '${refused.len} of ${sf_count} appends not answered as proposed: ${refused#[..3]}'
	assert !churned, 'the group held an election through one slow flush of the leaseholder log (n${lh} term ${t0}): ${terms}'
}
