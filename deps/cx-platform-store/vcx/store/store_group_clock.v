module store

import time

// store_group_clock.v — the clock a daemon's transactions read
// (cx-platform-store#18 window 9; distributed_store.md §5.3, T-1 = (a)): a
// hybrid logical clock, and the offset monitor that fences a daemon whose
// wall clock is past the cluster's declared maximum offset.
//
// - GrpHlc: a wall time (ns since the Unix epoch) and a logical counter,
//   ordered by wall time, then counter. Every timestamp a daemon assigns is
//   above every one it assigned or received (Kulkarni et al.'s HLC).
// - GrpClockMon: every group-step batch carries its send time on its
//   sender's wall clock and echoes the send and receive times of the newest
//   batch it took from the daemon it goes to — NTP's four timestamps. A
//   sample bounds a peer's offset within ± half the round trip. A peer is out
//   of bound when that whole interval lies beyond 0.8 x max-offset, within
//   when it lies inside; a sample that straddles the bound decides nothing
//   and is dropped, and samples older than one second are dropped. A daemon is fenced once a majority of
//   its peers are out of bound, and serves again once a majority have a
//   fresh sample within it.
//
// A lease never reads any of this: it assumes only clock rates within
// 1 ± rho (§5.2). The monitor is the transactions' assumption alone.

// grp_max_offset_default — the declared maximum offset unless a daemon's
// [xsp …] section states another (max-offset=), CockroachDB's 500 ms.
const grp_max_offset_default = i64(500) * 1_000_000

// a sample is fresh for one second of the daemon's own (monotonic) clock
const grp_clock_fresh = i64(1_000) * 1_000_000

// the fence trips at 80 % of the declared maximum offset
const grp_clock_fence_pct = 80

// GrpHlc is a hybrid logical clock reading.
pub struct GrpHlc {
pub mut:
	wall    i64
	logical u32
}

pub fn (a GrpHlc) less(b GrpHlc) bool {
	return a.wall < b.wall || (a.wall == b.wall && a.logical < b.logical)
}

pub fn (a GrpHlc) str() string {
	return '${a.wall}.${a.logical}'
}

// tick answers the next timestamp at wall-clock reading `pt`: above the last
// one, and at `pt` once the wall clock is past it.
pub fn (mut c GrpHlc) tick(pt i64) GrpHlc {
	if pt > c.wall {
		c.wall = pt
		c.logical = 0
	} else {
		c.logical++
	}
	return GrpHlc{
		wall:    c.wall
		logical: c.logical
	}
}

// update moves the clock past a received timestamp `r` at wall-clock reading
// `pt` and answers the receipt's timestamp: above the last one, above `r`.
pub fn (mut c GrpHlc) update(r GrpHlc, pt i64) GrpHlc {
	if pt > c.wall && pt > r.wall {
		c.wall = pt
		c.logical = 0
	} else if r.wall > c.wall {
		c.wall = r.wall
		c.logical = r.logical + 1
	} else if r.wall == c.wall {
		c.logical = if r.logical > c.logical { r.logical } else { c.logical } + 1
	} else {
		c.logical++
	}
	return GrpHlc{
		wall:    c.wall
		logical: c.logical
	}
}

// GroupClock — a daemon's wall clock (ns since the Unix epoch): the system's,
// or a simulation's, whose nodes' wall clocks it offsets on purpose.
pub interface GroupClock {
	wall() i64
}

pub struct GroupSysClock {}

pub fn (c GroupSysClock) wall() i64 {
	return time.now().unix_nano()
}

// GrpClockSample — one peer's offset (its wall clock minus ours) and the
// bound on its error (half the round trip), taken at `at` on our monotonic
// clock.
pub struct GrpClockSample {
pub:
	offset i64
	err    i64
	at     i64
}

// grp_clock_sample computes NTP's offset and error from the four timestamps:
// t1 our send of a batch (our wall), t2 its receipt (the peer's wall), t3 the
// peer's send of the batch that echoed it (the peer's wall), t4 its receipt
// (our wall). none when they are inconsistent (an echo of a batch from an
// earlier run).
pub fn grp_clock_sample(t1 i64, t2 i64, t3 i64, t4 i64, at i64) ?GrpClockSample {
	delay := (t4 - t1) - (t3 - t2)
	if t1 <= 0 || t2 <= 0 || t3 < t2 || t4 < t1 || delay < 0 {
		return none
	}
	return GrpClockSample{
		offset: ((t2 - t1) + (t3 - t4)) / 2
		err:    delay / 2
		at:     at
	}
}

// GrpClockMon — a daemon's offset monitor (distributed_store.md §5.3).
pub struct GrpClockMon {
pub mut:
	max_offset i64 = grp_max_offset_default
	samples    map[u32]GrpClockSample
	fenced     bool
}

// sample takes a peer's sample when it decides something: its whole interval
// beyond the bound (out) or inside it (in). One that straddles the bound —
// as one taken across a clock jump does, its round trip spanning the jump —
// bounds nothing and is dropped; the peer's last deciding sample stands.
pub fn (mut m GrpClockMon) sample(peer u32, s GrpClockSample) {
	if m.out(s) || m.within(s) {
		m.samples[peer] = s
	}
}

fn (m &GrpClockMon) bound() i64 {
	return m.max_offset * grp_clock_fence_pct / 100
}

// out answers whether `s` puts its peer out of bound: the whole interval
// offset ± err lies beyond the bound.
pub fn (m &GrpClockMon) out(s GrpClockSample) bool {
	off := if s.offset < 0 { -s.offset } else { s.offset }
	return off - s.err > m.bound()
}

// within answers whether `s` puts its peer inside the bound: the whole
// interval offset ± err.
pub fn (m &GrpClockMon) within(s GrpClockSample) bool {
	off := if s.offset < 0 { -s.offset } else { s.offset }
	return off + s.err <= m.bound()
}

// evaluate decides the fence at monotonic time `now` over `peers` (the
// daemons this one shares a group with) and answers whether it changed.
pub fn (mut m GrpClockMon) evaluate(peers []u32, now i64) bool {
	if peers.len == 0 {
		if m.fenced {
			m.fenced = false
			return true
		}
		return false
	}
	mut out := 0
	mut inb := 0
	for p in peers {
		s := m.samples[p] or { continue }
		if now - s.at > grp_clock_fresh {
			continue
		}
		if m.out(s) {
			out++
		} else if m.within(s) {
			inb++
		}
	}
	was := m.fenced
	if !m.fenced && out * 2 > peers.len {
		m.fenced = true
	} else if m.fenced && inb * 2 > peers.len {
		m.fenced = false
	}
	return m.fenced != was
}

// offsets_ms renders the fresh samples for a refusal: `<peer>:<offset ms>`.
pub fn (m &GrpClockMon) offsets_ms(now i64) string {
	mut ids := m.samples.keys()
	ids.sort()
	mut parts := []string{}
	for p in ids {
		s := m.samples[p] or { continue }
		if now - s.at <= grp_clock_fresh {
			parts << '${p}:${s.offset / 1_000_000}'
		}
	}
	return parts.join(' ')
}

// ── stamps (cx-platform-store#18 window 9 slice 2; distributed_store.md §5.3) ──
//
// The leaseholder stamps an append it proposes with its HLC: the log entry's
// data is `@<wall>.<logical>\n` followed by the append. An entry without the
// prefix (an append proposed before stamps, a group's own entry) has none.

pub fn grp_hlc_parse(s string) ?GrpHlc {
	dot := s.index('.') or { return none }
	w := s[..dot]
	l := s[dot + 1..]
	if w.len == 0 || l.len == 0 || !w.bytes().all(it.is_digit()) || !l.bytes().all(it.is_digit()) {
		return none
	}
	return GrpHlc{
		wall:    w.i64()
		logical: l.u32()
	}
}

// grp_stamp_data prefixes an append with its stamp.
pub fn grp_stamp_data(st GrpHlc, data []u8) []u8 {
	mut out := '@${st.str()}\n'.bytes()
	out << data
	return out
}

// grp_entry_stamp splits a log entry's data into its stamp (zero when it has
// none) and the append.
pub fn grp_entry_stamp(data []u8) (GrpHlc, []u8) {
	if data.len < 4 || data[0] != `@` {
		return GrpHlc{}, data
	}
	mut nl := -1
	for i in 1 .. data.len {
		if data[i] == `\n` {
			nl = i
			break
		}
	}
	if nl < 0 {
		return GrpHlc{}, data
	}
	st := grp_hlc_parse(data[1..nl].bytestr()) or { return GrpHlc{}, data }
	return st, data[nl + 1..]
}
