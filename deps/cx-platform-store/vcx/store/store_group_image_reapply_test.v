module store

import sync
import time

// cx-private#2073 (bar point 3): under keep-bytes=0 and 64 writers, a voter
// that lagged was sent an image; while it took the image's entries (off its
// drainer, GroupServe.take_image), its own log caught up and the leaseholder's
// heartbeats moved its commit past the image's index. Stepped then, the image
// was an acknowledgement only (GrpNode.on_snapshot: it holds every entry
// through the index), and the committed entries the node had queued below the
// index were not void: they reached the applier after the take had dropped
// the backlog and were applied a second time over the entries the take had
// written. On box-1 (store 6a17948, proc-ownership-move, 40,000 pre-copied)
// the voters' journals forked at the image's head (one entry twice on one
// voter, a block of 64 twice on another), every later image was refused
// (prev-hash, CXER5061) and, with one voter stopped, the group lost its
// majority: 107 appends refused. Every entry an image's take wrote is applied
// once.

@[heap]
struct IrDisk {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	data    []u8
	hold    bool // the next flush waits until let go
	holding bool // a flush is waiting
}

fn (mut d IrDisk) read_all() ![]u8 {
	d.mu.@lock()
	defer {
		d.mu.unlock()
	}
	return d.data.clone()
}

fn (mut d IrDisk) append_flush(rec []u8) ! {
	for {
		d.mu.@lock()
		if !d.hold {
			d.holding = false
			d.data << rec
			d.mu.unlock()
			return
		}
		d.holding = true
		d.mu.unlock()
		time.sleep(2 * time.millisecond)
	}
}

fn (mut d IrDisk) truncate(n int) ! {
	d.mu.@lock()
	d.data = d.data[..n].clone()
	d.mu.unlock()
}

fn (mut d IrDisk) replace(data []u8) ! {
	d.mu.@lock()
	d.data = data.clone()
	d.mu.unlock()
}

fn (mut d IrDisk) close() {}

fn (mut d IrDisk) set_hold(h bool) {
	d.mu.@lock()
	d.hold = h
	d.mu.unlock()
}

fn (mut d IrDisk) is_holding() bool {
	d.mu.@lock()
	defer {
		d.mu.unlock()
	}
	return d.holding
}

@[heap]
struct IrNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	cut   map[string]bool // 'from>to': dropped
}

fn (mut n IrNet) set_cut(from u32, to u32, c bool) {
	n.mu.@lock()
	n.cut['${from}>${to}'] = c
	n.mu.unlock()
}

struct IrLink {
	from u32
mut:
	net &IrNet
}

fn (mut t IrLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	if t.net.cut['${t.from}>${to}'] or { false } {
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

// IrState — a voter's state machine: the entries it applied, the index
// through which an image's take wrote its entries, and every entry applied
// at or below that index after the take (written twice)
@[heap]
struct IrState {
mut:
	mu        &sync.Mutex = sync.new_mutex()
	applied   u64
	fetched   u64
	twice     []u64
	go_on     bool // the take may finish
	taking    bool
	installs  int
}

fn (mut s IrState) take(index u64) bool {
	s.mu.@lock()
	if s.fetched >= index {
		s.mu.unlock()
		return true
	}
	s.taking = true
	s.mu.unlock()
	for {
		s.mu.@lock()
		g := s.go_on
		s.mu.unlock()
		if g {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	s.mu.@lock()
	if index > s.fetched {
		s.fetched = index
	}
	if index > s.applied {
		s.applied = index
	}
	s.taking = false
	s.mu.unlock()
	return true
}

fn ir_start(mut net IrNet, id u32, disk &IrDisk, mut st IrState) &GroupHost {
	mut h := group_host_open_on(id, disk, GrpCfg{}, IrLink{
		from: id
		net:  net
	}, fn [mut st] (group string, e GrpEntry) string {
		st.mu.@lock()
		if e.index <= st.fetched {
			st.twice << e.index
		}
		if e.index > st.applied {
			st.applied = e.index
		}
		st.mu.unlock()
		return 'ok ${e.index}'
	}, u64(time.now().unix_nano()) ^ (u64(id) << 32)) or { panic(err) }
	h.quiet = true
	h.set_snapshots(fn [mut st] (group string) GrpSnapshot {
		st.mu.@lock()
		a := st.applied
		st.mu.unlock()
		return GrpSnapshot{
			index: a
			data:  'image ${a}'.bytes()
		}
	}, fn [mut st] (group string, s GrpSnapshot) bool {
		if !st.take(s.index) {
			return false
		}
		st.mu.@lock()
		st.installs++
		st.mu.unlock()
		return true
	})
	h.set_prefetch(fn [mut st] (group string, s GrpSnapshot) u64 {
		return if st.take(s.index) { s.index } else { u64(0) }
	})
	h.add_group('g', [u32(1), 2, 3], 0)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn ir_stop(mut net IrNet, id u32) {
	net.mu.@lock()
	mut h := net.hosts[id] or {
		net.mu.unlock()
		return
	}
	net.hosts.delete(id)
	net.mu.unlock()
	h.stop()
}

fn ir_node(mut h GroupHost) (u64, u64, u64) {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups['g'] or { return 0, 0, 0 }
	return n.commit_index(), n.last_index(), n.term()
}

fn ir_wait(cond fn () bool, ms int) bool {
	for _ in 0 .. ms / 2 {
		if cond() {
			return true
		}
		time.sleep(2 * time.millisecond)
	}
	return cond()
}

fn test_an_entry_an_image_took_is_not_applied_again_when_the_voter_commits_past_the_image_during_the_take() {
	mut net := &IrNet{}
	mut disks := map[u32]&IrDisk{}
	mut states := map[u32]&IrState{}
	for id in [u32(1), 2, 3] {
		disks[id] = &IrDisk{
			data: grp_log_magic.bytes()
		}
		mut st := &IrState{}
		states[id] = st
		ir_start(mut net, id, disks[id] or { panic('') }, mut st)
	}
	defer {
		for id in [u32(1), 2, 3] {
			ir_stop(mut net, id)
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
	for i in 0 .. 10 {
		leader.propose('g', 'a${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	others := [u32(1), 2, 3].filter(it != lh)
	f := others[0]
	o := others[1]
	mut fh := net.hosts[f] or { panic('') }
	mut fd := disks[f] or { panic('') }
	mut fs := states[f] or { panic('') }
	// f's drainer stops in its next flush: what its node commits from here
	// waits in the node, not in the host's backlog
	fd.set_hold(true)
	// the leaseholder appends 10 entries it cannot commit yet (o's answers are
	// cut); f receives them and holds them in its log, uncommitted
	net.set_cut(o, lh, true)
	leader.mu.@lock()
	mut ln := leader.groups['g'] or { panic('') }
	for i in 0 .. 10 {
		ln.propose('b${i}'.bytes()) or { panic(err) }
	}
	leader.mu.unlock()
	leader.kick_drain()
	_, llast, _ := ir_node(mut leader)
	assert ir_wait(fn [mut fh, llast] () bool {
		_, last, _ := ir_node(mut fh)
		return last >= llast
	}, 2000), 'voter ${f} did not receive the leaseholder\'s entries'
	assert ir_wait(fn [mut fd] () bool {
		return fd.is_holding()
	}, 2000), 'voter ${f}\'s drainer did not reach its flush'
	// f hears nothing more for now; o's answers commit the entries at the
	// leaseholder
	net.set_cut(lh, f, true)
	net.set_cut(o, lh, false)
	assert ir_wait(fn [mut leader, llast] () bool {
		c, _, _ := ir_node(mut leader)
		return c >= llast
	}, 2000), 'the leaseholder did not commit through ${llast}'
	fc, flast, fterm := ir_node(mut fh)
	assert fc < flast, 'voter ${f} already knows its entries committed (${fc} of ${flast})'
	// the leaseholder's image at f's last index reaches f, which has not
	// committed it: f takes its entries off the drainer
	leader.mu.@lock()
	ln = leader.groups['g'] or { panic('') }
	iterm := ln.term_at(flast)
	conf := ln.conf()
	leader.mu.unlock()
	img := GrpMsg{
		kind:       .snapshot
		from:       lh
		to:         f
		term:       fterm
		prev_index: flast
		prev_term:  iterm
		snap_conf:  conf
		snap_data:  'image ${flast}'.bytes()
	}
	fh.mu.@lock()
	mut fnode := fh.groups['g'] or { panic('') }
	held := fh.take_first('g', mut fnode, img)
	fh.mu.unlock()
	assert !held, 'voter ${f} refused the image'
	assert ir_wait(fn [mut fs] () bool {
		fs.mu.@lock()
		defer {
			fs.mu.unlock()
		}
		return fs.taking
	}, 2000), 'voter ${f} did not start taking the image'
	// meanwhile the leaseholder's heartbeats reach f again: its commit passes
	// the image's index while the take runs
	net.set_cut(lh, f, false)
	assert ir_wait(fn [mut fh, flast] () bool {
		c, _, _ := ir_node(mut fh)
		return c >= flast
	}, 2000), 'voter ${f} did not learn its entries committed'
	// the take ends; the image is stepped; f's drainer goes on
	fs.mu.@lock()
	fs.go_on = true
	fs.mu.unlock()
	assert ir_wait(fn [mut fs] () bool {
		fs.mu.@lock()
		defer {
			fs.mu.unlock()
		}
		return !fs.taking && fs.fetched >= 1
	}, 2000), 'voter ${f} did not finish the take'
	time.sleep(50 * time.millisecond)
	fd.set_hold(false)
	// the rest of the leaseholder's log applies on f
	for i in 0 .. 5 {
		leader.propose('g', 'c${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	_, lend, _ := ir_node(mut leader)
	assert ir_wait(fn [mut fs, lend] () bool {
		fs.mu.@lock()
		defer {
			fs.mu.unlock()
		}
		return fs.applied >= lend
	}, 3000), 'voter ${f} did not apply through ${lend}'
	fs.mu.@lock()
	twice := fs.twice.clone()
	fetched := fs.fetched
	fs.mu.unlock()
	assert twice.len == 0, 'voter ${f} applied ${twice.len} entries the image\'s take had written (through ${fetched}) a second time: ${twice}'
	assert fh.applied_index('g') >= lend
}
