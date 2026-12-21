module store

import code { render_canonical }

// store_group_clock_test.v — the transactions' clock (cx-platform-store#18
// window 9; distributed_store.md §5.3): the hybrid logical clock, NTP's
// offset sample, the offset monitor's fence, and the group-step batch head
// that carries them. The fence under faults is the host simulation's
// host-txn-offset-past-bound scenario (store_group_host_sim_test.v).

// §5.3 The clock: every timestamp a daemon assigns is above every one it has
// assigned or received; a wall clock past them restarts the counter.
fn test_the_hlc_stays_above_what_it_assigned_and_received() {
	mut c := GrpHlc{}
	a := c.tick(100)
	assert a == hl(100, 0)
	b := c.tick(100)
	assert a.less(b) && b == hl(100, 1), 'a stalled wall clock raises the counter'
	d := c.tick(90)
	assert b.less(d), 'a wall clock that went back never lowers the clock'
	r := hl(500, 7)
	e := c.update(r, 120)
	assert r.less(e) && e == hl(500, 8), 'a received timestamp ahead of the wall clock is passed'
	f := c.update(hl(500, 3), 130)
	assert e.less(f) && f == hl(500, 9), 'a tie on the wall time takes the larger counter'
	g := c.update(hl(200, 0), 900)
	assert g == hl(900, 0), 'the wall clock past both restarts the counter'
	h := c.update(hl(900, 4), 900)
	assert g.less(h) && h == hl(900, 5)
}

// §5.3 The offset monitor: NTP's four timestamps bound a peer's offset within
// ± half the round trip, the time the peer held the batch aside.
fn test_an_offset_sample_is_ntps() {
	// the peer's clock is 300 ms ahead; 4 ms each way; the peer held the
	// batch 50 ms before it echoed it
	ms := i64(1_000_000)
	t1 := 1_000 * ms
	t2 := t1 + 4 * ms + 300 * ms
	t3 := t2 + 50 * ms
	t4 := t3 - 300 * ms + 4 * ms
	s := grp_clock_sample(t1, t2, t3, t4, 7) or { panic('no sample') }
	assert s.offset == 300 * ms && s.err == 4 * ms && s.at == 7
	// an echo from an earlier run (its receipt before its send) bounds nothing
	if _ := grp_clock_sample(t1, t2, t2 - ms, t4, 7) {
		assert false, 'an inconsistent echo is no sample'
	}
	if _ := grp_clock_sample(0, t2, t3, t4, 7) {
		assert false, 'a batch with no echo is no sample'
	}
}

// §5.3 The fence: out of bound is the whole interval beyond 0.8 x max-offset;
// fenced once more than half of the peers are out, serving again once more
// than half have a fresh sample within; a sample older than a second counts
// for neither.
fn test_the_monitor_fences_on_a_majority_of_its_peers() {
	ms := i64(1_000_000)
	mut m := GrpClockMon{}
	assert m.max_offset == 500 * ms
	assert !m.out(GrpClockSample{ offset: 450 * ms, err: 60 * ms }), 'the interval reaches inside the bound'
	assert !m.within(GrpClockSample{ offset: 450 * ms, err: 60 * ms }), 'and beyond it: it decides nothing'
	assert m.within(GrpClockSample{ offset: 350 * ms, err: 40 * ms })
	assert m.out(GrpClockSample{ offset: -450 * ms, err: 40 * ms }), 'the whole interval is beyond 400 ms'
	peers := [u32(2), 3]
	now := 10_000 * ms
	m.sample(2, GrpClockSample{ offset: 700 * ms, err: 2 * ms, at: now })
	assert !m.evaluate(peers, now) && !m.fenced, 'one peer of two out is not a majority'
	m.sample(3, GrpClockSample{ offset: 690 * ms, err: 2 * ms, at: now - 2_000 * ms })
	assert !m.evaluate(peers, now) && !m.fenced, 'a stale sample counts for neither side'
	m.sample(3, GrpClockSample{ offset: 690 * ms, err: 2 * ms, at: now })
	assert m.evaluate(peers, now) && m.fenced, 'both peers out: fenced'
	m.sample(2, GrpClockSample{ offset: 10 * ms, err: 2 * ms, at: now + ms })
	assert !m.evaluate(peers, now + ms) && m.fenced, 'one peer back of two is not a majority'
	m.sample(3, GrpClockSample{ offset: -20 * ms, err: 2 * ms, at: now + ms })
	assert m.evaluate(peers, now + ms) && !m.fenced, 'both back: serving again'
	assert m.offsets_ms(now + ms) == '2:10 3:-20'
	// a sample taken across a clock jump (a round trip as long as the jump)
	// straddles the bound: dropped, the last deciding sample stands
	m.sample(2, GrpClockSample{ offset: 350 * ms, err: 350 * ms, at: now + 2 * ms })
	assert (m.samples[2] or { panic('') }).offset == 10 * ms, 'a straddling sample decides nothing'
}

// §5.3: a group-step batch carries its sender, its declared max-offset, its
// HLC, its send time and the echo; a v2 batch (no head) still decodes.
fn test_a_batch_head_round_trips() {
	head := GrpBatchHead{
		from:          3
		max_offset:    500_000_000
		hlc:           hl(1_790_000_000_123_456_789, 4)
		sent:          1_790_000_000_123_456_000
		echo_sent:     1_790_000_000_100_000_000
		echo_received: 1_790_000_000_101_000_000
	}
	msgs := [
		GrpEnvelope{
			group: 'g'
			msg:   GrpMsg{
				kind:   .append
				from:   3
				to:     1
				term:   7
				commit: 9
			}
		},
	]
	h2, got := grp_decode_batch_head(grp_encode_batch_head(head, msgs)) or { panic(err) }
	assert h2 == head
	assert got.len == 1 && got[0].group == 'g' && got[0].msg.term == 7 && got[0].msg.commit == 9
	plain := grp_decode_batch(grp_encode_batch(msgs)) or { panic(err) }
	assert plain.len == 1 && plain[0].msg.kind == .append
}

// §5.3: a group-step batch from a daemon that declares another max-offset is
// refused, naming both; one with the same value is taken.
fn test_a_host_refuses_a_batch_of_another_max_offset() {
	mut h := group_host_open_on(1, &ClkDisk{}, GrpCfg{}, ClkNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	h.add_group_at('g', [u32(1), 2, 3], 0, 0)
	other := GrpBatchHead{
		from:       2
		max_offset: 250_000_000
	}
	h.receive_at(1, grp_encode_batch_head(other, []GrpEnvelope{})) or {
		assert err.msg().contains('250 ms') && err.msg().contains('500 ms'), err.msg()
		same := GrpBatchHead{
			from:       2
			max_offset: 500_000_000
			hlc:        hl(9_000, 1)
			sent:       9_000
		}
		h.receive_at(2, grp_encode_batch_head(same, []GrpEnvelope{})) or { panic('the same bound is taken: ${err}') }
		assert hl(9_000, 1).less(h.hlc), 'the HLC moved past the batch'
		return
	}
	assert false, 'a batch of another max-offset is refused'
}

fn hl(w i64, l u32) GrpHlc {
	return GrpHlc{
		wall:    w
		logical: l
	}
}

struct ClkNull {}

fn (mut n ClkNull) send(to u32, payload []u8) {}

@[heap]
struct ClkDisk {
mut:
	data []u8
}

fn (mut d ClkDisk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d ClkDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d ClkDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d ClkDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d ClkDisk) close() {}

// §5.3 The fence at the wire: a fenced daemon refuses appends and reads
// naming a group with CXER5063, its offsets and the bound; unfenced, it
// refuses nothing on this account.
fn test_a_fenced_daemon_refuses_with_its_offsets() {
	mut h := group_host_open_on(1, &ClkDisk{}, GrpCfg{}, ClkNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	h.add_group_at('g', [u32(1), 2, 3], 0, 0)
	mut gs := &GroupServe{
		host: h
	}
	g := XspGroup{
		name: 'g'
	}
	if _ := grp_clock_refusal(mut gs, g) {
		assert false, 'an unfenced daemon serves'
	}
	ms := i64(1_000_000)
	h.mono = 5_000 * ms
	h.mon.sample(2, GrpClockSample{ offset: -700 * ms, err: ms, at: h.mono })
	h.mon.sample(3, GrpClockSample{ offset: -650 * ms, err: ms, at: h.mono })
	assert h.tick_at(h.mono), 'the tick decides the fence'
	n := h.groups['g'] or { panic('no g') }
	assert n.fenced && !n.holds_lease(), 'the group is fenced'
	r := grp_clock_refusal(mut gs, g) or { panic('a fenced daemon must refuse') }
	text := render_canonical(r)
	assert text.contains('CXER5063') && text.contains('E_XSP_STORE_CLOCK_OFFSET'), text
	assert text.contains('2:-700 3:-650') && text.contains('max-offset=500ms'), text
}

// §5.3 stamps: the leaseholder's stamp rides ahead of the append in the log
// entry; an entry without one has none.
fn test_a_stamped_entry_splits_into_its_stamp_and_its_append() {
	data := '[journal-append group=g]'.bytes()
	st, body := grp_entry_stamp(grp_stamp_data(hl(1_790_000_000_000_000_123, 7), data))
	assert st == hl(1_790_000_000_000_000_123, 7) && body == data
	st2, body2 := grp_entry_stamp(data)
	assert st2.wall == 0 && body2 == data, 'an unstamped entry'
	if _ := grp_hlc_parse('12x.3') {
		assert false, 'a malformed stamp'
	}
}

// §5.3 the timestamp index: a read at T sees the whole stream when its
// newest stamp is at or below T, else the last entry stamped at or below T,
// an entry older than the window counting as below; a T below the window's
// oldest stamp refuses too-old.
fn test_a_read_at_t_finds_its_last_entry_in_the_timestamp_index() {
	h := store_open_impl('mem://', '', '', false, true, map[string]string{})
	id := store_handle_of(h) or { panic('no handle') }
	mut ms := store_lookup(id) or { panic('no store') }
	sh := 's'.bytes().hex()
	// entries 1-4 are older than the window; 5-10 are stamped 50, 60, … 100
	for seq in 5 .. 11 {
		store_alias_set_local(mut ms, '${grp_hlcs_alias}g/${sh}/${seq}', hl(i64(seq) * 10, 0).str())
	}
	store_alias_set_local(mut ms, '${grp_hlc_alias}g/${sh}', hl(100, 0).str())
	assert (grp_seq_at(ms, 'g', sh, 10, hl(100, 0), none) or { panic(err) }) == 10, 'all of it'
	assert (grp_seq_at(ms, 'g', sh, 10, hl(200, 0), none) or { panic(err) }) == 10
	assert (grp_seq_at(ms, 'g', sh, 10, hl(75, 0), none) or { panic(err) }) == 7
	assert (grp_seq_at(ms, 'g', sh, 10, hl(70, 0), none) or { panic(err) }) == 7, 'at T is seen'
	assert (grp_seq_at(ms, 'g', sh, 10, hl(55, 1), none) or { panic(err) }) == 5
	assert (grp_seq_at(ms, 'g', sh, 10, hl(45, 0), none) or { panic(err) }) == 4, 'the entries older than the window'
	assert (grp_seq_at(ms, 'g', sh, 10, hl(45, 0), hl(40, 0)) or { panic(err) }) == 4
	if _ := grp_seq_at(ms, 'g', sh, 10, hl(30, 0), hl(40, 0)) {
		assert false, 'a T below the window refuses'
	}
	other := 'unstamped'.bytes().hex()
	assert (grp_seq_at(ms, 'g', other, 3, hl(1, 0), none) or { panic(err) }) == 3, 'a stream with no stamps'
}
