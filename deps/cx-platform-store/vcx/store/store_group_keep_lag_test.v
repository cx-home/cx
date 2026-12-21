module store

import cx
import sync
import time

// cx-private#2060 at 10 M (box-p-p2m2f, store 03a04084, 64 writers): voter
// n1 fell a few thousand entries behind once (its log last compacted through
// 2,691,072), and the leader had already compacted its log past n1's match:
// it keeps only a 4,096-entry tail. n1 was sent an image. Installing it
// takes each missing entry from the leader over the wire, two round trips an
// entry on n1's drainer: 238 k entries for the image at 2,929,033, and the
// leader appended faster than that, so the next image was needed before the
// install ended. For the 2.5 h after it, n1 sat in that loop (every sample:
// its drainer in install_image -> RemoteObjectBackend.get_object), silent to
// the group, while its reads queued on the leader's lock (the leader's XSP
// readers waited for srv.mu in 65 % of samples). g1 ran on two voters: from
// t = 4 h to 5.2 h the lead lines went from 6 to 34.
// A voter that is behind by less than what the leader's log still holds is
// sent those entries, never an image: the leader compacts its log no further
// than such a voter's match while the log past it is within keep_bytes. A
// voter farther behind than that is still sent an image.

// KlDisk — a group log in memory; it outlives a stop, as the file does
@[heap]
struct KlDisk {
mut:
	data []u8
}

fn (mut d KlDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d KlDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d KlDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d KlDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d KlDisk) close() {}

@[heap]
struct KlNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	// a stall: until this instant (unix ns) no message reaches any host, as
	// when the voters' answers run late on a loaded box (cx-platform-store#83)
	mute_until i64
}

struct KlLink {
	from u32
mut:
	net &KlNet
}

fn (mut t KlLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	if t.from !in t.net.hosts || time.now().unix_nano() < t.net.mute_until {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

// KlState — a voter's state machine (it outlives a stop, as a store does):
// the index it applied, and the images it installed
@[heap]
struct KlState {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	applied  u64
	installs int
}

fn (mut s KlState) read() (u64, int) {
	s.mu.@lock()
	defer {
		s.mu.unlock()
	}
	return s.applied, s.installs
}

fn kl_start(mut net KlNet, id u32, disk &KlDisk, mut st KlState) &GroupHost {
	mut h := group_host_open_on(id, disk, GrpCfg{}, KlLink{
		from: id
		net:  net
	}, fn [mut st] (group string, e GrpEntry) string {
		st.mu.@lock()
		if e.index > st.applied {
			st.applied = e.index
		}
		st.mu.unlock()
		return 'ok ${e.index}'
	}, u64(time.now().unix_nano()) ^ (u64(id) << 32)) or { panic(err) }
	h.quiet = true
	h.set_snapshots(fn [mut st] (group string) GrpSnapshot {
		a, _ := st.read()
		return GrpSnapshot{
			index: a
			data:  'image ${a}'.bytes()
		}
	}, fn [mut st] (group string, s GrpSnapshot) bool {
		st.mu.@lock()
		st.installs++
		if s.index > st.applied {
			st.applied = s.index
		}
		st.mu.unlock()
		return true
	})
	applied, _ := st.read()
	h.add_group('g', [u32(1), 2, 3], applied)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn kl_leaseholder(mut net KlNet) u32 {
	for _ in 0 .. 300 {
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

// kl_submit submits `data` at the group's leaseholder, as a client does
// (cx-platform-store#83): a leader whose lease lapsed — its one live
// follower's answers late for longer than the lease on a loaded box — refuses
// with not-leaseholder, and the submit goes to the leaseholder once there is
// one again (the same node renewed, or another elected). Answers the waiter
// and the node that took it.
fn kl_submit(mut net KlNet, lh u32, data []u8) (&GroupWaiter, u32) {
	mut at := lh
	for _ in 0 .. 10 {
		net.mu.@lock()
		mut h := net.hosts[at] or {
			net.mu.unlock()
			at = kl_leaseholder(mut net)
			continue
		}
		net.mu.unlock()
		w := h.submit('g', data) or {
			assert err.msg().starts_with('not-leaseholder'), 'submit at ${at}: ${err.msg()}'
			at = kl_leaseholder(mut net)
			continue
		}
		return w, at
	}
	panic('no leaseholder took a submit in 10 tries of 3 s')
}

// kl_behind: three voters; one (not the leaseholder) stops while the
// leaseholder appends `count` entries and compacts its log the way a daemon
// does (GroupServe.maybe_compact: compact_cut, then compact), with
// `keep_bytes`; the stopped voter comes back from its own log. Answers the
// images it installed, and whether it caught up. `tail_conf` ends the leader's
// log with configuration entries (a change to the same voters), not data.
// `stall` holds every message for 700 ms halfway through the submits — longer
// than the lease (500 ms), shorter than the leader's step-down (950 ms) — as a
// loaded box did (cx-platform-store#83: 'submit 1483: not-leaseholder 1' at
// load 36 on box-2; red on box-1 amd64 under the Linux sweep).
fn kl_behind(count int, keep_bytes i64, tail_conf bool, stall bool) (int, bool, string) {
	mut net := &KlNet{}
	mut disks := map[u32]&KlDisk{}
	mut states := map[u32]&KlState{}
	for id in [u32(1), 2, 3] {
		disks[id] = &KlDisk{
			data: grp_log_magic.bytes()
		}
		mut st := &KlState{}
		states[id] = st
		kl_start(mut net, id, disks[id] or { panic('') }, mut st)
	}
	defer {
		for _, mut h in net.hosts {
			h.stop()
		}
	}
	mut lh := kl_leaseholder(mut net)
	assert lh != 0, 'a leaseholder within 3 s'
	mut leader := net.hosts[lh] or { panic('') }
	// every voter keeps the same log: the lease can move to another live one
	for _, mut h in net.hosts {
		h.keep_bytes = keep_bytes
	}
	for i in 0 .. 20 {
		leader.propose('g', 'a${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	// a voter stops (a stall on its own log flush, say): its log and store stay
	behind := if lh == 1 { u32(2) } else { u32(1) }
	mut bh := net.hosts[behind] or { panic('') }
	net.mu.@lock()
	net.hosts.delete(behind)
	net.mu.unlock()
	bh.stop()
	mut ws := []&GroupWaiter{}
	for i in 0 .. count {
		if stall && i == count / 2 {
			net.mu.@lock()
			net.mute_until = time.now().add(700 * time.millisecond).unix_nano()
			net.mu.unlock()
			time.sleep(750 * time.millisecond)
		}
		w, at := kl_submit(mut net, lh, 'b${i}'.bytes())
		ws << w
		if at != lh {
			lh = at
			leader = net.hosts[lh] or { panic('') }
		}
		if i % 64 == 0 {
			leader.kick_drain()
		}
	}
	leader.kick_drain()
	deadline := time.now().add(20 * time.second)
	for i in 0 .. ws.len {
		for time.now() < deadline {
			mut w := ws[i]
			done, _, e := w.answer()
			if done && e != '' {
				// a new leaseholder dropped it from the old one's log: submitted again
				nw, at := kl_submit(mut net, lh, 'b${i}'.bytes())
				ws[i] = nw
				lh = at
				leader = net.hosts[lh] or { panic('') }
				leader.kick_drain()
				continue
			}
			if done {
				break
			}
			time.sleep(2 * time.millisecond)
		}
	}
	// the lease may have moved while the submits ran
	lh = kl_leaseholder(mut net)
	assert lh != 0, 'a leaseholder after the submits'
	leader = net.hosts[lh] or { panic('') }
	if tail_conf {
		leader.change_voters('g', [u32(1), 2, 3], []u8{}, 5 * time.second) or {
			panic('change_voters: ${err.msg()}')
		}
		leader.wait_applied('g', leader.last_index('g'), time.now().add(5 * time.second)) or {
			panic('wait_applied: ${err.msg()}')
		}
	}
	// the leaseholder's state machine holds them: its log is compacted to a
	// short tail, as maybe_compact does past twice the tail
	applied := leader.applied_index('g')
	assert applied >= u64(count + 20), 'the leaseholder applied ${applied} of ${count + 20}'
	cut := leader.compact_cut('g', applied - 8)
	leader.compact('g', cut) or { panic('compact ${cut}: ${err.msg()}') }
	leader.kick_drain()
	time.sleep(50 * time.millisecond)
	// the voter comes back from its own log. It has caught up once its state
	// machine holds the leader's last data entry and its node applied the
	// leader's last index: the state machine sees data entries alone, the
	// applied index counts every entry, a no-op or a configuration entry too
	// (cx-platform-store#80)
	mut lst := states[lh] or { panic('') }
	want, _ := lst.read()
	mut bst := states[behind] or { panic('') }
	mut vh := kl_start(mut net, behind, disks[behind] or { panic('') }, mut bst)
	mut caught := false
	for _ in 0 .. 1000 {
		a, _ := bst.read()
		if a >= want && vh.applied_index('g') >= applied {
			caught = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	a, installs := bst.read()
	return installs, caught, 'voter ${behind} applied data entry ${a} of ${want} and index ${vh.applied_index('g')} of ${applied}; the leader cut its log through ${cut}'
}

fn test_a_voter_behind_by_less_than_the_leaders_log_holds_catches_up_without_an_image() {
	installs, caught, why := kl_behind(1500, grp_keep_bytes, false, false)
	assert caught, why
	assert installs == 0, 'the voter behind was sent an image (${installs} installed) though the leader could have kept the entries since its match: ${why}'
}

fn test_a_voter_behind_by_more_than_keep_bytes_is_still_sent_an_image() {
	installs, caught, why := kl_behind(1500, 64, false, false)
	assert caught, why
	assert installs >= 1, 'the voter ${why} with no image, though the log past its match was over keep_bytes'
}

// cx-platform-store#80: on Linux x86-64 (emulated) the voter behind read
// 'applied 1521 of 1522' in both cases above. The leader's applied index
// counts every entry of its log; a voter's state machine sees only the data
// entries (GroupHost.apply_one calls `apply` for .data alone), so when the
// log ends with an entry that is not data (a no-op of a new term after an
// election on a slow box, or a configuration entry) the voter can never read
// the leader's last index. Here the log ends with the configuration entries
// of a change to the same three voters, on every box.
fn test_a_voter_behind_catches_up_when_the_leaders_log_ends_with_configuration_entries() {
	installs, caught, why := kl_behind(200, grp_keep_bytes, true, false)
	assert caught, why
	assert installs == 0, 'the voter behind was sent an image (${installs} installed): ${why}'
}

// cx-platform-store#83: a lease that lapses in the middle of the submits (the
// one live follower's answers late for longer than the lease, a loaded box)
// refuses the next submit with not-leaseholder, as it must: the voter-behind
// cases above still hold once the submits follow the lease, as a client does.
fn test_a_voter_behind_catches_up_when_the_leaders_lease_lapses_mid_submit() {
	installs, caught, why := kl_behind(1500, grp_keep_bytes, false, true)
	assert caught, why
	assert installs == 0, 'the voter behind was sent an image (${installs} installed): ${why}'
}

fn kl_parse(attr string) string {
	src := '[group name=g node=1 mount=m tenant=t dir="/tmp/g"${attr} [voter id=1 did="did:key:z1"]]'
	doc := cx.parse(src) or { return 'unparsed: ${err.msg()}' }
	g := svc_parse_xsp_group(doc.elements[0].element()) or { return err.msg() }
	return 'ok ${g.keep_bytes}'
}

// `[xsp [group keep-bytes=<n>]]` names what a leaseholder keeps (§5.2
// Compaction); unset is the host's default, anything but a count is refused
fn test_keep_bytes_is_named_on_the_group_or_left_to_the_default() {
	assert kl_parse('') == 'ok -1'
	assert kl_parse(' keep-bytes=0') == 'ok 0'
	assert kl_parse(' keep-bytes=1048576') == 'ok 1048576'
	e := kl_parse(' keep-bytes=lots')
	assert e.contains('keep-bytes is a count of bytes'), e
	e2 := kl_parse(' keep-bytes=-5')
	assert e2.contains('keep-bytes is a count of bytes'), e2
}
