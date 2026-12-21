module store

import sync
import time

// distributed_store.md §5.2 Leaseholder transfer (cx-platform-store#18): an
// append that reaches the transfer's target while it campaigns is held there
// and proposed in the step the target wins, after its term's no-op and in
// the same flush, not refused for the client to retry after a sleep; it
// applies on every voter. Elsewhere a voter that is not the leaseholder still
// refuses at once. An append the leaseholder took before the transfer and
// has not answered is answered by its entry's apply, not refused; one whose
// entry does not commit within an election timeout is refused, naming the
// leader the old leaseholder knows.

@[heap]
struct ThNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	// replies of kind `hold_kind` to node `hold_to` wait while it is set: a
	// campaign (vote replies) or an append's commit (append replies) lasts as
	// long as the test holds it
	hold_to   u32
	hold_kind GrpMsgKind
	// each voter's log, to read what one flush carried
	disks map[u32]&ThDisk
}

fn (mut net ThNet) hold(to u32, kind GrpMsgKind) {
	net.mu.@lock()
	net.hold_to = to
	net.hold_kind = kind
	net.mu.unlock()
}

fn (mut net ThNet) holding(to u32, kind GrpMsgKind) bool {
	net.mu.@lock()
	defer {
		net.mu.unlock()
	}
	return net.hold_to == to && net.hold_kind == kind
}

fn th_carries(payload []u8, kind GrpMsgKind) bool {
	_, msgs := grp_decode_batch_head(payload) or { return false }
	return msgs.any(it.msg.kind == kind)
}

struct ThLink {
	from u32
mut:
	net &ThNet
}

fn (mut t ThLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	kind := t.net.hold_kind
	held := t.net.hold_to == to && th_carries(payload, kind)
	t.net.mu.unlock()
	if held {
		mut net := t.net
		spawn fn [mut net, mut h, to, kind, payload] () {
			for net.holding(to, kind) {
				time.sleep(time.millisecond)
			}
			h.receive(payload) or {}
		}()
		return
	}
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
	// the peer answered this build's group protocol version, as a daemon's
	// link records it (grp_link_pump)
	t.net.mu.@lock()
	mut me := t.net.hosts[t.from] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	mut pv := me.peer_versions()
	pv.answered(to, grp_proto_version)
}

// a group log in memory, and each flush's record batch
@[heap]
struct ThDisk {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []u8
	recs [][]u8
}

fn (mut d ThDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d ThDisk) append_flush(rec []u8) ! {
	d.mu.@lock()
	d.data << rec
	d.recs << rec.clone()
	d.mu.unlock()
}

// flushes: the record batches flushed so far
fn (mut d ThDisk) flushes() [][]u8 {
	d.mu.@lock()
	defer {
		d.mu.unlock()
	}
	return d.recs.clone()
}

// th_flush_entries: the `E` records of one flush's batch for `group`, as
// written (grp_log_parse keeps only a log that starts at the snapshot, so it
// drops a lone batch whose first entry is later)
fn th_flush_entries(rec []u8, group string) []GrpEntry {
	mut out := []GrpEntry{}
	mut at := 0
	for at + 8 <= rec.len {
		mut hr := GrpReader{
			d:  rec
			at: at
		}
		n := int(hr.u32_())
		hr.u32_()
		if n < 1 || hr.at + n > rec.len {
			break
		}
		body := rec[hr.at..hr.at + n]
		at = hr.at + n
		mut r := GrpReader{
			d:  body
			v2: true
		}
		kind := r.u8_()
		g := r.bytes_().bytestr()
		if kind == u8(`E`) && g == group {
			e := r.entry_()
			if !r.bad {
				out << e
			}
		}
	}
	return out
}

fn (mut d ThDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d ThDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d ThDisk) close() {}

@[heap]
struct ThApplied {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	data []string
}

fn (mut a ThApplied) add(s string) string {
	a.mu.@lock()
	a.data << s
	a.mu.unlock()
	return 'ok'
}

fn (a &ThApplied) has(s string) bool {
	return a.count(s) > 0
}

fn (a &ThApplied) count(s string) int {
	a.mu.@lock()
	defer {
		a.mu.unlock()
	}
	return a.data.filter(it == s).len
}

// th_up: three voters of group `g` over the in-memory link, and the one
// that holds the lease
fn th_up() (&ThNet, map[u32]&ThApplied, u32) {
	mut net := &ThNet{}
	mut apps := map[u32]&ThApplied{}
	for id in [u32(1), 2, 3] {
		mut a := &ThApplied{}
		apps[id] = a
		mut disk := &ThDisk{
			data: grp_log_magic.bytes()
		}
		net.disks[id] = disk
		mut h := group_host_open_on(id, disk, GrpCfg{}, ThLink{
			from: id
			net:  net
		}, fn [mut a] (g string, e GrpEntry) string {
			return a.add(e.data.bytestr())
		}, u64(id)) or { panic(err) }
		h.quiet = true
		h.add_group('g', [u32(1), 2, 3], 0)
		net.mu.@lock()
		net.hosts[id] = h
		net.mu.unlock()
		h.start()
	}
	mut lh := u32(0)
	for _ in 0 .. 300 {
		for id, mut h in net.hosts {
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
	return net, apps, lh
}

fn th_down(mut net ThNet) {
	net.hold(0, .vote_resp)
	for _, mut h in net.hosts {
		h.stop()
	}
}

// th_applied_once waits until every voter has applied `s`, and checks each
// applied it once
fn th_applied_once(apps map[u32]&ThApplied, s string) {
	for _ in 0 .. 300 {
		if apps.values().all(it.has(s)) {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	for id, a in apps {
		assert a.count(s) == 1, 'voter ${id} applied `${s}` once (${a.count(s)} times)'
	}
}

fn test_an_append_at_the_transfer_target_is_held_until_it_holds_the_lease() {
	mut net, apps, lh := th_up()
	defer {
		th_down(mut net)
	}
	mut leader := net.hosts[lh] or { panic('') }
	leader.propose('g', 'before'.bytes(), 5 * time.second) or { panic(err) }
	target := if lh == 1 { u32(2) } else { u32(1) }
	other := u32(6) - lh - target
	mut t := net.hosts[target] or { panic('') }
	mut o := net.hosts[other] or { panic('') }
	// a voter that is neither leaseholder nor campaigning refuses at once
	o.propose('g', 'refused'.bytes(), 2 * time.second) or {
		assert err.msg().starts_with('not-leaseholder'), err.msg()
	}
	// the target's vote replies wait: its campaign lasts until they go
	net.hold(target, .vote_resp)
	th := spawn fn [mut leader, target] () string {
		leader.transfer('g', target, 5 * time.second) or { return err.msg() }
		return ''
	}()
	mut seen := false
	for _ in 0 .. 2000 {
		if t.transfer_campaigning('g') {
			seen = true
			break
		}
		time.sleep(100 * time.microsecond)
	}
	assert seen, 'the target campaigns on the transfer'
	answer := chan string{cap: 1}
	spawn fn [mut t, answer] () {
		r := t.propose('g', 'held'.bytes(), 5 * time.second) or { 'refused: ${err.msg()}' }
		answer <- r
	}()
	time.sleep(30 * time.millisecond)
	assert answer.len == 0, 'the append at the campaigning target is held, not answered'
	assert t.transfer_campaigning('g'), 'the target still campaigns'
	net.hold(0, .vote_resp)
	res := <-answer
	assert res == 'ok', 'the held append applies once the target holds the lease: ${res}'
	st := t.status('g') or { panic('') }
	assert st.leaseholder, 'the target holds the lease'
	assert th.wait() == '', 'the transfer completes'
	th_applied_once(apps, 'held')
}

// an append the leaseholder took and has not answered when the transfer
// starts is answered by its entry's apply — it commits under this leader's
// quorum or in the target's first term — and the client sends nothing again:
// no refusal, the append applied once
fn test_an_in_flight_append_is_answered_by_its_apply_across_the_transfer() {
	mut net, apps, lh := th_up()
	defer {
		th_down(mut net)
	}
	mut leader := net.hosts[lh] or { panic('') }
	leader.propose('g', 'before'.bytes(), 5 * time.second) or { panic(err) }
	target := if lh == 1 { u32(2) } else { u32(1) }
	// the voters' acknowledgements wait: the next append stays uncommitted
	net.hold(lh, .append_resp)
	answer := chan string{cap: 1}
	spawn fn [mut leader, answer] () {
		r := leader.propose('g', 'in-flight'.bytes(), 5 * time.second) or { 'refused: ${err.msg()}' }
		answer <- r
	}()
	time.sleep(20 * time.millisecond)
	assert answer.len == 0, 'the append is in flight before the transfer'
	leader.transfer_start('g', target) or { panic(err) }
	time.sleep(30 * time.millisecond)
	assert answer.len == 0, 'the in-flight append is not refused at the transfer start'
	net.hold(0, .append_resp)
	res := <-answer
	assert res == 'ok', 'the in-flight append is answered by its apply: ${res}'
	mut t := net.hosts[target] or { panic('') }
	mut won := false
	for _ in 0 .. 300 {
		st := t.status('g') or { panic('') }
		if st.leaseholder {
			won = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert won, 'the target holds the lease'
	th_applied_once(apps, 'in-flight')
}

// an in-flight append whose entry has not committed an election timeout after
// the transfer's start is refused `not-leaseholder`, as a lapsed lease's
// waiter is; its entry may still commit, once
fn test_an_in_flight_append_not_committed_within_an_election_timeout_is_refused() {
	mut net, apps, lh := th_up()
	defer {
		th_down(mut net)
	}
	mut leader := net.hosts[lh] or { panic('') }
	leader.propose('g', 'before'.bytes(), 5 * time.second) or { panic(err) }
	target := if lh == 1 { u32(2) } else { u32(1) }
	// no acknowledgement reaches the leaseholder: its entry never commits in
	// its term, and the target is never known to hold the log
	net.hold(lh, .append_resp)
	answer := chan string{cap: 1}
	spawn fn [mut leader, answer] () {
		r := leader.propose('g', 'stuck'.bytes(), 5 * time.second) or { 'refused: ${err.msg()}' }
		answer <- r
	}()
	time.sleep(20 * time.millisecond)
	t0 := time.now()
	leader.transfer_start('g', target) or { panic(err) }
	res := <-answer
	waited := time.since(t0)
	assert res.starts_with('refused: not-leaseholder'), 'refused naming a leader: ${res}'
	assert waited >= time.Duration(GrpCfg{}.election_hi) - 10 * time.millisecond, 'kept for an election timeout first (${waited})'
	assert waited < 3 * time.second, 'refused within the bound (${waited})'
	net.hold(0, .append_resp)
	for _ in 0 .. 300 {
		if apps.values().all(it.has('stuck')) {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	for id, a in apps {
		assert a.count('stuck') <= 1, 'voter ${id} applied `stuck` at most once'
	}
}

// the append held at the campaigning target goes into its log in the step it
// wins, right after its term's no-op: both reach media in one flush
fn test_the_held_append_is_flushed_with_the_targets_no_op() {
	mut net, _, lh := th_up()
	defer {
		th_down(mut net)
	}
	mut leader := net.hosts[lh] or { panic('') }
	leader.propose('g', 'before'.bytes(), 5 * time.second) or { panic(err) }
	tid := if lh == 1 { u32(2) } else { u32(1) }
	mut t := net.hosts[tid] or { panic('') }
	net.hold(tid, .vote_resp)
	th := spawn fn [mut leader, tid] () string {
		leader.transfer('g', tid, 5 * time.second) or { return err.msg() }
		return ''
	}()
	for _ in 0 .. 300 {
		if t.transfer_campaigning('g') {
			break
		}
		time.sleep(time.millisecond)
	}
	assert t.transfer_campaigning('g'), 'the target campaigns'
	answer := chan string{cap: 1}
	spawn fn [mut t, answer] () {
		r := t.propose('g', 'with-noop'.bytes(), 5 * time.second) or { 'refused: ${err.msg()}' }
		answer <- r
	}()
	time.sleep(30 * time.millisecond)
	assert answer.len == 0, 'the append at the campaigning target is held'
	net.hold(0, .vote_resp)
	res := <-answer
	assert res == 'ok', 'the held append applies: ${res}'
	assert th.wait() == '', 'the transfer completes'
	mut disk := net.disks[tid] or { panic('') }
	mut with := []GrpEntry{}
	for rec in disk.flushes() {
		got := th_flush_entries(rec, 'g')
		if got.any(it.kind == .data && it.data.bytestr().ends_with('with-noop')) {
			with = got.clone()
		}
	}
	assert with.len > 0, 'a flush carried the held append'
	held := with.filter(it.kind == .data && it.data.bytestr().ends_with('with-noop'))[0]
	assert with.any(it.kind == .noop && it.term == held.term && it.index == held.index - 1), 'the same flush carried the no-op of its term just before it: ${with.map('${it.index}/${it.term}/${it.kind}')}'
}
