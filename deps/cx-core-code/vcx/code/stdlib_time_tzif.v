@[has_globals]
module code

import os
import sync

// ── IANA time zones from zoneinfo (cx-core-code#129) ────────────────────────
//
// time.md §3.8: a zone name is an IANA tz identifier, resolved from
// `CX_TZ_DIR`, then the system tz database (`/usr/share/zoneinfo`, or the
// directory `CX_TZ_SYSTEM_DIR` names; set and empty, none), then the bundled
// snapshot of the tz database compiled into the binary (cx_tz_snapshot.c,
// written by vcx/tools/regen_tz_snapshot; cx-core-code#243 — the fallback was
// a twelve-zone table with today's rule for every year). A zone read from zoneinfo is its
// TZif file (RFC 8536): every recorded transition with its offset, and past
// the last one the file's POSIX TZ footer rule — so 1990 New York is on EST
// at 06:59:59Z on 1 April (US daylight time then began on the first Sunday of
// April) and Asia/Kathmandu is +05:45, where the table applied today's rule
// to every year and knew twelve zones.

struct TzType {
	utoff i64 // seconds east of UTC
	isdst bool
}

struct TzPosixDate {
	kind u8 // `M` (Mm.w.d), `J` (Jn, 1..365, no Feb 29), `N` (n, 0..365)
	m    int
	w    int
	d    int
	n    int
	secs i64 // local time of day, seconds (may be negative or past 24 h)
}

struct TzPosixRule {
	std_off i64 // seconds east of UTC
	dst_off i64
	has_dst bool
	start   TzPosixDate
	end     TzPosixDate
}

@[heap]
struct TzInfo {
mut:
	trans      []i64
	idx        []u8
	types      []TzType
	footer     TzPosixRule
	has_footer bool
}

__global (
	g_tzif_cache map[string]&TzInfo
	g_tzif_miss  map[string]bool
	g_tzif_mu    &sync.Mutex
	g_tzsnap_idx map[string]TzSnapEntry
	g_tzsnap_ok  bool
)

// The bundled tz database (time.md §3.8 item 3, cx-core-code#243): C data written by
// vcx/tools/regen_tz_snapshot, not a `$embed_file` — V keeps one index of every embedded file in
// a binary, so one reached embedded file carried the primer and the modules' sources into every
// `cx build` executable (cx-private#2008 slice 3).
#include "cx_tz_snapshot.c"

fn C.cx_tz_snapshot_ptr() &u8
fn C.cx_tz_snapshot_size() u32

fn tz_snapshot_bytes() []u8 {
	return unsafe { C.cx_tz_snapshot_ptr().vbytes(int(C.cx_tz_snapshot_size())) }
}

struct TzSnapEntry {
	off int
	len int
}

// tzif_cache_init — called from the `code` module's init() beside
// module_parse_cache_init, before any thread exists.
fn tzif_cache_init() {
	g_tzif_mu = sync.new_mutex()
	// _vinit made the maps live: empty them in place, allocating nothing
	// (cx-private#2068); the snapshot test calls this again to reset them
	g_tzif_cache.clear()
	g_tzif_miss.clear()
	g_tzsnap_idx.clear()
	g_tzsnap_ok = false
}

// tzif_dirs — CX_TZ_DIR first, then the system database: /usr/share/zoneinfo,
// or the directory CX_TZ_SYSTEM_DIR names (set and empty: no system database).
fn tzif_dirs() []string {
	mut out := []string{}
	d := os.getenv('CX_TZ_DIR')
	if d != '' {
		out << d
	}
	sys := os.getenv_opt('CX_TZ_SYSTEM_DIR') or { '/usr/share/zoneinfo' }
	if sys != '' {
		out << sys
	}
	return out
}

// tzsnap_index reads the bundled snapshot's head once (the caller holds
// g_tzif_mu): `CXTZ 1 <version>`, then `<name> <offset> <length>` per zone,
// then a blank line, then the zones' data (offsets count from its start).
fn tzsnap_index() {
	if g_tzsnap_ok {
		return
	}
	g_tzsnap_ok = true
	b := tz_snapshot_bytes()
	mut i := 0
	mut lines := []string{}
	for i < b.len {
		mut j := i
		for j < b.len && b[j] != `\n` {
			j++
		}
		if j == i {
			i = j + 1
			break
		}
		lines << b[i..j].bytestr()
		i = j + 1
	}
	if lines.len == 0 || !lines[0].starts_with('CXTZ 1 ') {
		return
	}
	for ln in lines[1..] {
		f := ln.split(' ')
		if f.len != 3 {
			continue
		}
		off := i + f[1].int()
		n := f[2].int()
		if n > 0 && off + n <= b.len {
			g_tzsnap_idx[f[0]] = TzSnapEntry{
				off: off
				len: n
			}
		}
	}
}

// tzsnap_bytes answers a zone's TZif data from the bundled snapshot.
fn tzsnap_bytes(name string) ?[]u8 {
	g_tzif_mu.@lock()
	tzsnap_index()
	e := g_tzsnap_idx[name] or {
		g_tzif_mu.unlock()
		return none
	}
	g_tzif_mu.unlock()
	b := tz_snapshot_bytes()
	return b[e.off..e.off + e.len]
}

// tzsnap_list — the bundled snapshot's zones, sorted.
fn tzsnap_list() []string {
	g_tzif_mu.@lock()
	tzsnap_index()
	mut out := g_tzsnap_idx.keys()
	g_tzif_mu.unlock()
	out.sort()
	return out
}

// tzif_name_ok refuses a name that could leave the zoneinfo directory.
fn tzif_name_ok(name string) bool {
	if name == '' || name.starts_with('/') || name.contains('..') || name.contains('\\') {
		return false
	}
	for c in name {
		if !(c.is_letter() || c.is_digit() || c in [`/`, `_`, `-`, `+`]) {
			return false
		}
	}
	return true
}

// tzif_load answers the zone `name` read from the first directory holding a
// TZif file of that name; cached per process (a miss too).
fn tzif_load(name string) ?&TzInfo {
	if !tzif_name_ok(name) {
		return none
	}
	g_tzif_mu.@lock()
	if z := g_tzif_cache[name] {
		g_tzif_mu.unlock()
		return z
	}
	if name in g_tzif_miss {
		g_tzif_mu.unlock()
		return none
	}
	g_tzif_mu.unlock()
	mut found := ?&TzInfo(none)
	for dir in tzif_dirs() {
		p := os.join_path(dir, name)
		if !os.is_file(p) {
			continue
		}
		b := os.read_bytes(p) or { continue }
		if z := tzif_parse(b) {
			found = z
			break
		}
	}
	if found == none {
		// no database holds it: the bundled snapshot (time.md §3.8 item 3)
		if b := tzsnap_bytes(name) {
			if z := tzif_parse(b) {
				found = z
			}
		}
	}
	g_tzif_mu.@lock()
	defer {
		g_tzif_mu.unlock()
	}
	if z := found {
		g_tzif_cache[name] = z
		return z
	}
	g_tzif_miss[name] = true
	return none
}

fn tzif_be32(b []u8, o int) i64 {
	return i64(i32(u32(b[o]) << 24 | u32(b[o + 1]) << 16 | u32(b[o + 2]) << 8 | u32(b[o + 3])))
}

fn tzif_be64(b []u8, o int) i64 {
	mut v := u64(0)
	for k in 0 .. 8 {
		v = v << 8 | u64(b[o + k])
	}
	return i64(v)
}

// tzif_parse reads RFC 8536 TZif (v1, or the v2+ 64-bit block and footer).
fn tzif_parse(b []u8) ?&TzInfo {
	if b.len < 44 || b[0] != `T` || b[1] != `Z` || b[2] != `i` || b[3] != `f` {
		return none
	}
	version := b[4]
	mut o := 0
	mut tsize := 4
	if version >= `2` {
		// skip the v1 block to the v2 header
		isut := int(tzif_be32(b, 20))
		isstd := int(tzif_be32(b, 24))
		leap := int(tzif_be32(b, 28))
		tcnt := int(tzif_be32(b, 32))
		tycnt := int(tzif_be32(b, 36))
		ccnt := int(tzif_be32(b, 40))
		o = 44 + tcnt * 4 + tcnt + tycnt * 6 + ccnt + leap * 8 + isstd + isut
		tsize = 8
		if o + 44 > b.len || b[o] != `T` || b[o + 1] != `Z` {
			return none
		}
	}
	isut := int(tzif_be32(b, o + 20))
	isstd := int(tzif_be32(b, o + 24))
	leap := int(tzif_be32(b, o + 28))
	tcnt := int(tzif_be32(b, o + 32))
	tycnt := int(tzif_be32(b, o + 36))
	ccnt := int(tzif_be32(b, o + 40))
	mut p := o + 44
	need := tcnt * tsize + tcnt + tycnt * 6 + ccnt + leap * (tsize + 4) + isstd + isut
	if tycnt < 1 || p + need > b.len {
		return none
	}
	mut trans := []i64{cap: tcnt}
	for k in 0 .. tcnt {
		trans << if tsize == 8 { tzif_be64(b, p + k * 8) } else { tzif_be32(b, p + k * 4) }
	}
	p += tcnt * tsize
	mut idx := []u8{cap: tcnt}
	for k in 0 .. tcnt {
		ix := b[p + k]
		if int(ix) >= tycnt {
			return none
		}
		idx << ix
	}
	p += tcnt
	mut types := []TzType{cap: tycnt}
	for k in 0 .. tycnt {
		types << TzType{
			utoff: tzif_be32(b, p + k * 6)
			isdst: b[p + k * 6 + 4] != 0
		}
	}
	p += tycnt * 6 + ccnt + leap * (tsize + 4) + isstd + isut
	mut z := &TzInfo{
		trans: trans
		idx:   idx
		types: types
	}
	if tsize == 8 && p < b.len && b[p] == `\n` {
		e := b[p + 1..].bytestr().index('\n') or { -1 }
		if e > 0 {
			if r := tz_posix_parse(b[p + 1..p + 1 + e].bytestr()) {
				z.footer = r
				z.has_footer = true
			}
		}
	}
	return z
}

// tzif_offset_s answers the zone's UTC offset (seconds east) at Unix second s.
fn tzif_offset_s(z &TzInfo, s i64) i64 {
	if z.trans.len == 0 {
		if z.has_footer {
			return tz_posix_offset(z.footer, s)
		}
		return z.types[0].utoff
	}
	if s < z.trans[0] {
		return z.types[0].utoff
	}
	if s >= z.trans[z.trans.len - 1] && z.has_footer {
		return tz_posix_offset(z.footer, s)
	}
	// the last transition at or before s
	mut lo := 0
	mut hi := z.trans.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if z.trans[mid] <= s {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return z.types[z.idx[lo]].utoff
}

// tzif_offset answers the offset at an instant in nanoseconds.
fn tzif_offset(z &TzInfo, instant_ns i64) i64 {
	mut s := instant_ns / ns_per_s
	if instant_ns < 0 && instant_ns % ns_per_s != 0 {
		s--
	}
	return tzif_offset_s(z, s)
}

// tzif_now_rule answers the zone's standard offset, daylight offset and
// whether it keeps daylight time now — the footer when there is one, else the
// last transition's type (the [timezone] element's offset= / dst=).
fn tzif_now_rule(z &TzInfo) (i64, i64, bool) {
	if z.has_footer {
		return z.footer.std_off, z.footer.dst_off, z.footer.has_dst
	}
	t := if z.idx.len > 0 { z.types[z.idx[z.idx.len - 1]] } else { z.types[0] }
	return t.utoff, t.utoff, false
}

// ── the POSIX TZ footer (RFC 8536 §3.3; POSIX.1 TZ with the RFC's extensions) ─

fn tz_posix_name(s string, i0 int) int {
	mut i := i0
	if i < s.len && s[i] == `<` {
		for i < s.len && s[i] != `>` {
			i++
		}
		return if i < s.len { i + 1 } else { -1 }
	}
	for i < s.len && s[i].is_letter() {
		i++
	}
	return if i - i0 >= 3 { i } else { -1 }
}

// tz_posix_hms reads [+|-]hh[:mm[:ss]] as seconds; answers (value, next index).
fn tz_posix_hms(s string, i0 int) ?(i64, int) {
	mut i := i0
	mut sign := i64(1)
	if i < s.len && (s[i] == `+` || s[i] == `-`) {
		if s[i] == `-` {
			sign = -1
		}
		i++
	}
	mut parts := [i64(0), 0, 0]
	for k in 0 .. 3 {
		j := i
		mut v := i64(0)
		for i < s.len && s[i] >= `0` && s[i] <= `9` {
			v = v * 10 + i64(s[i] - `0`)
			i++
		}
		if i == j {
			if k == 0 {
				return none
			}
			break
		}
		parts[k] = v
		if k < 2 && i < s.len && s[i] == `:` {
			i++
		} else {
			break
		}
	}
	return sign * (parts[0] * 3600 + parts[1] * 60 + parts[2]), i
}

fn tz_posix_date(s string, i0 int) ?(TzPosixDate, int) {
	mut i := i0
	mut d := TzPosixDate{
		secs: 7200
	}
	if i < s.len && s[i] == `M` {
		i++
		mut nums := []int{}
		for k in 0 .. 3 {
			j := i
			mut v := 0
			for i < s.len && s[i] >= `0` && s[i] <= `9` {
				v = v * 10 + int(s[i] - `0`)
				i++
			}
			if i == j {
				return none
			}
			nums << v
			if k < 2 {
				if i >= s.len || s[i] != `.` {
					return none
				}
				i++
			}
		}
		d = TzPosixDate{
			...d
			kind: `M`
			m:    nums[0]
			w:    nums[1]
			d:    nums[2]
		}
	} else {
		mut kind := u8(`N`)
		if i < s.len && s[i] == `J` {
			kind = `J`
			i++
		}
		j := i
		mut v := 0
		for i < s.len && s[i] >= `0` && s[i] <= `9` {
			v = v * 10 + int(s[i] - `0`)
			i++
		}
		if i == j {
			return none
		}
		d = TzPosixDate{
			...d
			kind: kind
			n:    v
		}
	}
	if i < s.len && s[i] == `/` {
		t, ni := tz_posix_hms(s, i + 1)?
		d = TzPosixDate{
			...d
			secs: t
		}
		i = ni
	}
	return d, i
}

fn tz_posix_parse(s string) ?TzPosixRule {
	mut i := tz_posix_name(s, 0)
	if i < 0 {
		return none
	}
	std, ni := tz_posix_hms(s, i)?
	i = ni
	mut r := TzPosixRule{
		std_off: -std
		dst_off: -std
	}
	if i >= s.len {
		return r
	}
	i = tz_posix_name(s, i)
	if i < 0 {
		return none
	}
	r = TzPosixRule{
		...r
		dst_off: -std + 3600
		has_dst: true
	}
	if i < s.len && s[i] != `,` {
		dv, nj := tz_posix_hms(s, i)?
		r = TzPosixRule{
			...r
			dst_off: -dv
		}
		i = nj
	}
	if i >= s.len || s[i] != `,` {
		// no rule spelled: the POSIX default (US rules) is not assumed
		return TzPosixRule{
			...r
			has_dst: false
			dst_off: r.std_off
		}
	}
	st, a := tz_posix_date(s, i + 1)?
	if a >= s.len || s[a] != `,` {
		return none
	}
	en, _ := tz_posix_date(s, a + 1)?
	return TzPosixRule{
		...r
		start: st
		end:   en
	}
}

// tz_posix_day answers the civil day number (days_from_civil) of a rule date
// in year y.
fn tz_posix_day(d TzPosixDate, y i64) i64 {
	match d.kind {
		`M` {
			n := if d.w >= 5 { -1 } else { d.w }
			day := nth_weekday_of_month(y, i64(d.m), i64(d.d), n)
			return days_from_civil(y, i64(d.m), day)
		}
		`J` {
			// 1..365, February 29 never counted
			mut n := i64(d.n)
			if time_is_leap(y) && n >= 60 {
				n++
			}
			return days_from_civil(y, 1, 1) + n - 1
		}
		else {
			return days_from_civil(y, 1, 1) + i64(d.n)
		}
	}
}

// tz_posix_offset answers the footer rule's offset at Unix second s.
fn tz_posix_offset(r TzPosixRule, s i64) i64 {
	if !r.has_dst {
		return r.std_off
	}
	y, _, _ := civil_from_days(tz_floor_div(s + r.std_off, 86400))
	// the transitions of y, in UTC: the start is read on standard time, the
	// end on daylight time
	start := tz_posix_day(r.start, y) * 86400 + r.start.secs - r.std_off
	end := tz_posix_day(r.end, y) * 86400 + r.end.secs - r.dst_off
	if start < end {
		return if s >= start && s < end { r.dst_off } else { r.std_off }
	}
	// southern hemisphere: daylight time spans the new year
	return if s >= end && s < start { r.std_off } else { r.dst_off }
}

fn tz_floor_div(a i64, b i64) i64 {
	q := a / b
	return if (a % b != 0) && ((a < 0) != (b < 0)) { q - 1 } else { q }
}

// tzif_resolve_local resolves a wall-clock local datetime in a zoneinfo zone
// (recur_resolve_local's rule, §4.2): a time both offsets name (fall-back
// overlap) takes the EARLIER instant; a skipped time (spring-forward gap)
// rolls forward by the jump. Answers the offset and the (rolled) wall clock.
fn tzif_resolve_local(z &TzInfo, dt TDateTime) (i64, TDateTime) {
	wall := days_from_civil(dt.year, dt.month, dt.day) * 86400 + dt.hour * 3600 +
		dt.minute * 60 + dt.second
	before := tzif_offset_s(z, wall - 86400)
	after := tzif_offset_s(z, wall + 86400)
	mut best := i64(0)
	mut ok := false
	for o in [before, after] {
		if tzif_offset_s(z, wall - o) == o {
			if !ok || wall - o < wall - best {
				best = o
			}
			ok = true
		}
	}
	if ok {
		return best, dt
	}
	gap := after - before
	rolled := dt_from_instant((wall + gap) * ns_per_s, 0)
	return tzif_offset_s(z, wall + gap - after), rolled
}

// tzif_list answers the zone names of the first zoneinfo directory that
// holds any, sorted — every file that is TZif data, outside posix/ and
// right/ (the database's leap-second-variant copies); with none, the
// bundled snapshot's zones.
fn tzif_list() []string {
	for dir in tzif_dirs() {
		if !os.is_dir(dir) {
			continue
		}
		mut out := []string{}
		tzif_walk(dir, '', mut out)
		if out.len > 0 {
			out.sort()
			return out
		}
	}
	return tzsnap_list()
}

fn tzif_walk(root string, rel string, mut out []string) {
	here := if rel == '' { root } else { os.join_path(root, rel) }
	ents := os.ls(here) or { return }
	for e in ents {
		r := if rel == '' { e } else { rel + '/' + e }
		p := os.join_path(root, r)
		if os.is_dir(p) {
			if rel == '' && e in ['posix', 'right'] {
				continue
			}
			tzif_walk(root, r, mut out)
			continue
		}
		if e in ['posixrules', 'localtime', 'Factory'] || !tzif_name_ok(r) {
			continue
		}
		mut f := os.open(p) or { continue }
		mut hdr := []u8{len: 4}
		n := f.read(mut hdr) or { 0 }
		f.close()
		if n == 4 && hdr[0] == `T` && hdr[1] == `Z` && hdr[2] == `i` && hdr[3] == `f` {
			out << r
		}
	}
}
