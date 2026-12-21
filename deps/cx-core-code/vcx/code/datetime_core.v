module code

import cx

// datetime_core.v — the PURE proleptic-Gregorian datetime core (I4,
// #651/#516): calendar math, TDateTime, ISO-8601/duration parsing and
// canonical string forms, and the datetime scalar decode. Split out of
// the [$time:*] pack file so the EVALUATOR-core surfaces that consume
// it (eval_range_datetime — code.md §6.3 datetime ranges — and the
// crypto/similar pure call sites) survive in artifacts built without
// the local-effect time pack (-d cx_no_pack_time, spec §4 embed
// profile). Everything here is deterministic host-clock-free math;
// the clock-reading primitives stay in the pack file.

pub fn time_datetime_node(v string) cx.Node {
	return cx.mk_scalar(.datetime_type, cx.sv_string(v))
}

fn time_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	return none
}

// ── Gregorian calendar core ──────────────────────────────────────────

const ns_per_us = i64(1_000)
const ns_per_ms = i64(1_000_000)
pub const ns_per_s = i64(1_000_000_000)
const ns_per_min = i64(60) * ns_per_s
const ns_per_hour = i64(3600) * ns_per_s
const ns_per_day = i64(86400) * ns_per_s

const month_lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

fn time_is_leap(year i64) bool {
	return (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
}

fn time_days_in_month(year i64, month i64) int {
	if month < 1 || month > 12 {
		return 0
	}
	if month == 2 && time_is_leap(year) {
		return 29
	}
	return month_lengths[int(month) - 1]
}

fn days_from_civil(y i64, m i64, d i64) i64 {
	yy := if m <= 2 { y - 1 } else { y }
	era := (if yy >= 0 { yy } else { yy - 399 }) / 400
	yoe := yy - era * 400
	doy := (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

fn civil_from_days(z_in i64) (i64, i64, i64) {
	z := z_in + 719468
	era := (if z >= 0 { z } else { z - 146096 }) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	return (if m <= 2 { y + 1 } else { y }), m, d
}

pub struct TDateTime {
pub:
	year   i64
	month  i64
	day    i64
	hour   i64
	minute i64
	second i64
	nanos  i64
	offset i64 // seconds east of UTC
	// zoneless: the text stated no Z and no offset — a local wall clock
	// (cxdm's offset-less datetime). offset is 0 and every instant reading
	// takes it as UTC; iso_string writes it back with no zone (time.md
	// §2.2; GAPS-1, cx-private#1809 §23).
	zoneless bool
}

pub fn (dt TDateTime) instant_ns() i64 {
	day_count := days_from_civil(dt.year, dt.month, dt.day)
	local_ns := day_count * ns_per_day + dt.hour * ns_per_hour + dt.minute * ns_per_min +
		dt.second * ns_per_s + dt.nanos
	return local_ns - dt.offset * ns_per_s
}

// instant_s answers the whole seconds of the instant since the epoch, the
// nanos apart (dt.nanos, always 0 <= nanos < 1e9). Exact over the whole
// datetime range (±9999 years: the seconds fit i64 many times over), where
// instant_ns wraps outside about 1678-2262 (cx-private#1875 §17).
pub fn (dt TDateTime) instant_s() i64 {
	day_count := days_from_civil(dt.year, dt.month, dt.day)
	return day_count * 86400 + dt.hour * 3600 + dt.minute * 60 + dt.second - dt.offset
}

// dt_from_instant_s is dt_from_instant over (seconds, nanos): exact over the
// whole datetime range.
pub fn dt_from_instant_s(secs i64, nanos i64, offset i64) TDateTime {
	local := secs + offset
	mut day_count := local / 86400
	mut rem := local % 86400
	if rem < 0 {
		rem += 86400
		day_count -= 1
	}
	y, m, d := civil_from_days(day_count)
	return TDateTime{
		year:   y
		month:  m
		day:    d
		hour:   rem / 3600
		minute: (rem % 3600) / 60
		second: rem % 60
		nanos:  nanos
		offset: offset
	}
}

pub fn dt_from_instant(instant_ns i64, offset i64) TDateTime {
	local_ns := instant_ns + offset * ns_per_s
	mut day_count := local_ns / ns_per_day
	mut rem := local_ns % ns_per_day
	if rem < 0 {
		rem += ns_per_day
		day_count -= 1
	}
	y, m, d := civil_from_days(day_count)
	hour := rem / ns_per_hour
	rem2 := rem % ns_per_hour
	minute := rem2 / ns_per_min
	rem3 := rem2 % ns_per_min
	second := rem3 / ns_per_s
	nanos := rem3 % ns_per_s
	return TDateTime{
		year: y, month: m, day: d, hour: hour, minute: minute,
		second: second, nanos: nanos, offset: offset
	}
}

// ── canonical string forms ───────────────────────────────────────────

fn pad2(v i64) string {
	s := v.str()
	return if s.len < 2 { '0'.repeat(2 - s.len) + s } else { s }
}

fn pad3(v i64) string {
	s := v.str()
	return if s.len < 3 { '0'.repeat(3 - s.len) + s } else { s }
}

fn pad4(v i64) string {
	neg := v < 0
	a := if neg { -v } else { v }
	mut s := a.str()
	if s.len < 4 {
		s = '0'.repeat(4 - s.len) + s
	}
	return if neg { '-' + s } else { s }
}

fn pad9(v i64) string {
	s := v.str()
	return if s.len < 9 { '0'.repeat(9 - s.len) + s } else { s }
}

fn fmt_offset(offset_secs i64) string {
	if offset_secs == 0 {
		return 'Z'
	}
	sign := if offset_secs < 0 { '-' } else { '+' }
	a := if offset_secs < 0 { -offset_secs } else { offset_secs }
	oh := a / 3600
	om := (a % 3600) / 60
	return '${sign}${pad2(oh)}:${pad2(om)}'
}

fn (dt TDateTime) date_string() string {
	if dt_text_fields_fit(dt) {
		return dt_text_write(dt, false)
	}
	return '${pad4(dt.year)}-${pad2(dt.month)}-${pad2(dt.day)}'
}

// dt_text_fields_fit: every field of the datetime fits the fixed widths the
// one-buffer writer gives it (a four-digit year either sign, two-digit
// fields, nanos under a second, an offset under 100 hours) — always so for a
// datetime in the ±9999-year range; the piecewise writers below take anything
// else (cx-core-code#471).
@[inline]
fn dt_text_fields_fit(dt TDateTime) bool {
	return dt.year > -10000 && dt.year < 10000 && u64(dt.month) < 100 && u64(dt.day) < 100
		&& u64(dt.hour) < 100 && u64(dt.minute) < 100 && u64(dt.second) < 100
		&& u64(dt.nanos) < 1_000_000_000 && dt.offset > -360_000 && dt.offset < 360_000
}

@[direct_array_access; inline]
fn dt_put2(p &u8, at int, v i64) {
	unsafe {
		p[at] = u8(`0` + v / 10)
		p[at + 1] = u8(`0` + v % 10)
	}
}

// dt_text_write writes the date (`with_time` false) or the datetime text in
// ONE allocation — the same bytes the piecewise writers (date_string's fallback,
// datetime_string_pieces) write. The clock read and format-rfc3339 each wrote it as ten small strings
// (pad2 / pad4 through i64.str(), '0'.repeat, the interpolation), ten
// allocations a write (cx-core-code#471: 40 % of the clock loop).
@[direct_array_access]
fn dt_text_write(dt TDateTime, with_time bool) string {
	mut p := unsafe { malloc_noscan(40) }
	mut at := 0
	mut y := dt.year
	if y < 0 {
		unsafe {
			p[0] = `-`
		}
		at = 1
		y = -y
	}
	dt_put2(p, at, y / 100)
	dt_put2(p, at + 2, y % 100)
	at += 4
	unsafe {
		p[at] = `-`
	}
	dt_put2(p, at + 1, dt.month)
	unsafe {
		p[at + 3] = `-`
	}
	dt_put2(p, at + 4, dt.day)
	at += 6
	if with_time {
		unsafe {
			p[at] = `T`
		}
		dt_put2(p, at + 1, dt.hour)
		unsafe {
			p[at + 3] = `:`
		}
		dt_put2(p, at + 4, dt.minute)
		unsafe {
			p[at + 6] = `:`
		}
		dt_put2(p, at + 7, dt.second)
		at += 9
		if dt.nanos != 0 {
			// nine digits, trailing zeros dropped down to three (pad9 + the trim)
			unsafe {
				p[at] = `.`
			}
			mut n := dt.nanos
			for k := 9; k >= 1; k-- {
				unsafe {
					p[at + k] = u8(`0` + n % 10)
				}
				n /= 10
			}
			mut fl := 9
			for fl > 3 && unsafe { p[at + fl] } == `0` {
				fl--
			}
			at += 1 + fl
		}
		if dt.offset == 0 {
			unsafe {
				p[at] = `Z`
			}
			at++
		} else {
			a := if dt.offset < 0 { -dt.offset } else { dt.offset }
			unsafe {
				p[at] = if dt.offset < 0 { `-` } else { `+` }
				p[at + 3] = `:`
			}
			dt_put2(p, at + 1, a / 3600)
			dt_put2(p, at + 4, (a % 3600) / 60)
			at += 6
		}
	}
	unsafe {
		p[at] = 0
	}
	return unsafe { tos(p, at) }
}

pub fn (dt TDateTime) datetime_string() string {
	if dt_text_fields_fit(dt) {
		return dt_text_write(dt, true)
	}
	return dt.datetime_string_pieces()
}

// datetime_string_pieces is the piecewise writer, kept for a field outside the
// fixed widths (and as the reference the one-buffer writer is tested against).
fn (dt TDateTime) datetime_string_pieces() string {
	mut base := '${pad4(dt.year)}-${pad2(dt.month)}-${pad2(dt.day)}T${pad2(dt.hour)}:${pad2(dt.minute)}:${pad2(dt.second)}'
	if dt.nanos != 0 {
		mut frac := pad9(dt.nanos)
		for frac.len > 3 && frac.ends_with('0') {
			frac = frac[..frac.len - 1]
		}
		base += '.' + frac
	}
	return base + fmt_offset(dt.offset)
}

// iso_string is the datetime's ISO 8601 form as the time verbs write it: the
// datetime_string, without a zone for a zoneless datetime — which round-trips
// as it was read (time.md §2.2; GAPS-1, cx-private#1809 §23). A datetime
// with a stated Z or offset writes exactly as datetime_string does.
pub fn (dt TDateTime) iso_string() string {
	if !dt.zoneless {
		return dt.datetime_string()
	}
	s := dt.datetime_string()
	return s[..s.len - 1] // a zoneless datetime has offset 0, written `Z`
}

// ── parsing ──────────────────────────────────────────────────────────

fn parse_uint_run(s string, start int) (i64, int) {
	mut i := start
	mut v := i64(0)
	for i < s.len && s[i] >= `0` && s[i] <= `9` {
		v = v * 10 + i64(s[i] - `0`)
		i++
	}
	return v, i
}

fn valid_date(y i64, m i64, d i64) bool {
	if y < -9999 || y > 9999 {
		return false
	}
	if m < 1 || m > 12 {
		return false
	}
	if d < 1 || d > time_days_in_month(y, m) {
		return false
	}
	return true
}

fn valid_time_of_day(h i64, mi i64, s i64) bool {
	return h >= 0 && h <= 23 && mi >= 0 && mi <= 59 && s >= 0 && s <= 60
}

fn parse_date_iso(s string) ?TDateTime {
	mut i := 0
	mut neg := false
	if i < s.len && (s[i] == `-` || s[i] == `+`) {
		neg = s[i] == `-`
		i++
	}
	year_raw, ni := parse_uint_run(s, i)
	if ni == i || ni >= s.len || s[ni] != `-` {
		return none
	}
	year := if neg { -year_raw } else { year_raw }
	month, mi := parse_uint_run(s, ni + 1)
	if mi == ni + 1 || mi >= s.len || s[mi] != `-` {
		return none
	}
	day, di := parse_uint_run(s, mi + 1)
	if di == mi + 1 || di != s.len {
		return none
	}
	if !valid_date(year, month, day) {
		return none
	}
	return TDateTime{ year: year, month: month, day: day, offset: 0 }
}

fn scale_fraction(frac_raw i64, digits int) i64 {
	mut v := frac_raw
	mut d := digits
	for d < 9 {
		v *= 10
		d++
	}
	for d > 9 {
		v /= 10
		d--
	}
	return v
}

fn parse_datetime_iso(s string) ?TDateTime {
	mut i := 0
	mut neg := false
	if i < s.len && (s[i] == `-` || s[i] == `+`) {
		neg = s[i] == `-`
		i++
	}
	year_raw, ni := parse_uint_run(s, i)
	if ni == i || ni >= s.len || s[ni] != `-` {
		return none
	}
	year := if neg { -year_raw } else { year_raw }
	month, mi := parse_uint_run(s, ni + 1)
	if mi == ni + 1 || mi >= s.len || s[mi] != `-` {
		return none
	}
	day, di := parse_uint_run(s, mi + 1)
	if di == mi + 1 {
		return none
	}
	if di >= s.len {
		return none
	}
	if s[di] != `T` && s[di] != ` ` && s[di] != `t` {
		return none
	}
	hour, hi := parse_uint_run(s, di + 1)
	if hi == di + 1 || hi >= s.len || s[hi] != `:` {
		return none
	}
	minute, mni := parse_uint_run(s, hi + 1)
	if mni == hi + 1 {
		return none
	}
	mut second := i64(0)
	mut nanos := i64(0)
	mut idx := mni
	if idx < s.len && s[idx] == `:` {
		sec, si := parse_uint_run(s, idx + 1)
		if si == idx + 1 {
			return none
		}
		second = sec
		idx = si
		if idx < s.len && s[idx] == `.` {
			fstart := idx + 1
			frac_raw, fi := parse_uint_run(s, fstart)
			if fi == fstart {
				return none
			}
			fdigits := fi - fstart
			nanos = scale_fraction(frac_raw, fdigits)
			idx = fi
		}
	}
	mut offset := i64(0)
	zoneless := idx >= s.len
	if idx < s.len {
		c := s[idx]
		if c == `Z` || c == `z` {
			offset = 0
			idx++
		} else if c == `+` || c == `-` {
			osign := if c == `-` { i64(-1) } else { i64(1) }
			oh, ohi := parse_uint_run(s, idx + 1)
			if ohi == idx + 1 {
				return none
			}
			mut om := i64(0)
			mut j := ohi
			if j < s.len && s[j] == `:` {
				m2, mj := parse_uint_run(s, j + 1)
				if mj == j + 1 {
					return none
				}
				om = m2
				j = mj
			} else if ohi - (idx + 1) == 4 {
				om = oh % 100
				offset = osign * ((oh / 100) * 3600 + om * 60)
				idx = ohi
				if idx != s.len {
					return none
				}
				if !valid_date(year, month, day) || !valid_time_of_day(hour, minute, second) {
					return none
				}
				return TDateTime{ year: year, month: month, day: day, hour: hour,
					minute: minute, second: second, nanos: nanos, offset: offset }
			}
			offset = osign * (oh * 3600 + om * 60)
			idx = j
		} else {
			return none
		}
	}
	if idx != s.len {
		return none
	}
	if !valid_date(year, month, day) || !valid_time_of_day(hour, minute, second) {
		return none
	}
	return TDateTime{ year: year, month: month, day: day, hour: hour, minute: minute,
		second: second, nanos: nanos, offset: offset, zoneless: zoneless }
}

fn parse_duration_str(s_in string) ?i64 {
	s := s_in.trim_space()
	if s.len == 0 {
		return none
	}
	mut neg := false
	mut body := s
	if body.starts_with('-') {
		neg = true
		body = body[1..]
	} else if body.starts_with('+') {
		body = body[1..]
	}
	mut total := i64(0)
	if body.len > 0 && (body[0] == `P` || body[0] == `p`) {
		total = parse_iso_duration(body) or { return none }
	} else {
		total = parse_shorthand_duration(body) or { return none }
	}
	return if neg { -total } else { total }
}

fn parse_iso_duration(body string) ?i64 {
	mut i := 1
	mut total := i64(0)
	mut in_time := false
	mut saw_any := false
	for i < body.len {
		c := body[i]
		if c == `T` || c == `t` {
			in_time = true
			i++
			continue
		}
		num, ni := parse_uint_run(body, i)
		if ni == i {
			return none
		}
		mut frac := i64(0)
		mut frac_digits := 0
		mut after := ni
		if after < body.len && (body[after] == `.` || body[after] == `,`) {
			f, fi := parse_uint_run(body, after + 1)
			if fi == after + 1 {
				return none
			}
			frac = f
			frac_digits = fi - (after + 1)
			after = fi
		}
		if after >= body.len {
			return none
		}
		unit := body[after]
		i = after + 1
		saw_any = true
		mult := match unit {
			`W`, `w` {
				// ISO 8601 PnW — a date-part designator, like D.
				if in_time {
					return none
				}
				7 * ns_per_day
			}
			`D`, `d` {
				ns_per_day
			}
			`H`, `h` {
				if !in_time {
					return none
				}
				ns_per_hour
			}
			`M`, `m` {
				if !in_time {
					return none
				}
				ns_per_min
			}
			`S`, `s` {
				if !in_time {
					return none
				}
				ns_per_s
			}
			else {
				return none
			}
		}
		// checked: past the ~±292-year range is no duration, never a wrapped
		// one (time.md §2).
		term := time_ns_mul_checked(num, mult) or { return none }
		total = time_ns_add_checked(total, term) or { return none }
		if mult == ns_per_s && frac_digits > 0 {
			total = time_ns_add_checked(total, scale_fraction(frac, frac_digits)) or { return none }
		}
	}
	if !saw_any {
		return none
	}
	return total
}

fn parse_shorthand_duration(body string) ?i64 {
	mut i := 0
	mut total := i64(0)
	mut saw_any := false
	for i < body.len {
		num, ni := parse_uint_run(body, i)
		if ni == i {
			return none
		}
		if ni >= body.len {
			return none
		}
		mut j := ni
		for j < body.len && ((body[j] >= `a` && body[j] <= `z`) || (body[j] >= `A` && body[j] <= `Z`)) {
			j++
		}
		unit := body[ni..j].to_lower()
		mult := match unit {
			'ns' { i64(1) }
			'us' { ns_per_us }
			'ms' { ns_per_ms }
			's' { ns_per_s }
			'm' { ns_per_min }
			'h' { ns_per_hour }
			'd' { ns_per_day }
			'w' { 7 * ns_per_day }
			else { i64(0) }
		}
		if mult == 0 {
			return none
		}
		// checked: a term past the ~292-year range is no duration, never a
		// wrapped one (time.md, the duration row of its range table).
		term := time_ns_mul_checked(num, mult) or { return none }
		total = time_ns_add_checked(total, term) or { return none }
		i = j
		saw_any = true
	}
	if !saw_any {
		return none
	}
	return total
}

// time_iso_canonical reports whether `s` is already the text iso_string writes for the datetime it
// reads: `YYYY-MM-DDTHH:MM:SSZ`, or the zoneless `YYYY-MM-DDTHH:MM:SS`, every field its width of
// digits, a real day and time of day. Such a text writes back as itself, so time:parse-datetime
// answers it with no new text (cx-core-code#298: 1e7 such cells were parsed and written again).
fn time_iso_canonical(s string) bool {
	if s.len != 20 && s.len != 19 {
		return false
	}
	if s.len == 20 && s[19] != `Z` {
		return false
	}
	if s[4] != `-` || s[7] != `-` || s[10] != `T` || s[13] != `:` || s[16] != `:` {
		return false
	}
	yh := time_iso_2digits(s, 0)
	yl := time_iso_2digits(s, 2)
	month := time_iso_2digits(s, 5)
	day := time_iso_2digits(s, 8)
	hour := time_iso_2digits(s, 11)
	minute := time_iso_2digits(s, 14)
	second := time_iso_2digits(s, 17)
	if yh < 0 || yl < 0 || month < 0 || day < 0 || hour < 0 || minute < 0 || second < 0 {
		return false
	}
	return valid_date(yh * 100 + yl, month, day) && valid_time_of_day(hour, minute, second)
}

// time_iso_2digits reads the two decimal digits at s[i], s[i + 1], or -1.
@[inline]
fn time_iso_2digits(s string, i int) i64 {
	a := s[i]
	b := s[i + 1]
	if a < `0` || a > `9` || b < `0` || b > `9` {
		return -1
	}
	return i64(a - `0`) * 10 + i64(b - `0`)
}

// time_parse_datetime_text is time:parse-datetime's answer as its text (time.md §3.6): an ISO 8601
// datetime, or a date-only string as its zoneless midnight, written as iso_string writes it; none
// for any other text. The column load (fused_load_*.v) writes a [$time:parse-datetime $r.F] field
// with it, so the verb and the load write one text (cx-core-code#298).
fn time_parse_datetime_text(s string) ?string {
	if time_iso_canonical(s) {
		return s
	}
	dt := parse_datetime_iso(s) or {
		d := parse_date_iso(s) or { return none }
		TDateTime{
			...d
			zoneless: true
		}
	}
	return dt.iso_string()
}

// parse_datetime_or_date_iso reads an ISO 8601 datetime, or a date-only
// string as its midnight UTC — the reading time:parse-datetime,
// time:parse-instant and [cast … :datetime] share (time.md §3.6, code.md
// §6.5 P6; GAPS-1, cx-private#1809 §20).
fn parse_datetime_or_date_iso(s string) ?TDateTime {
	if dt := parse_datetime_iso(s) {
		return dt
	}
	return parse_date_iso(s)
}

// cast_to_datetime is [cast v :datetime] (code.md §6.5 P6): a datetime casts
// to itself; a date, or a string holding an ISO 8601 date, to its midnight
// UTC; a string holding an ISO 8601 datetime as time:parse-datetime reads it.
// Every other source is CXER0290 (GAPS-1, cx-private#1809 §20).
fn cast_to_datetime(v cx.Node) cx.Node {
	if !v.is_scalar_node() {
		return mk_err('cx-err:CXER0290',
			'cast: cannot cast a non-scalar to :datetime — a date, a datetime or an ISO 8601 date/datetime string casts')
	}
	k := v.scalar_kind()
	sv := v.scalar_value()
	if sv.is_null() {
		return mk_err('cx-err:CXER0290',
			'cast: cannot cast null to :datetime — check for null explicitly first')
	}
	if k == cx.ScalarType.datetime_type {
		return v
	}
	if (k == cx.ScalarType.date_type || k == cx.ScalarType.string_type) && sv.is_string() {
		s := sv.string_value()
		if dt := parse_date_iso(s) {
			return time_datetime_node(dt.datetime_string())
		}
		if k == cx.ScalarType.string_type {
			if dt := parse_datetime_iso(s) {
				return time_datetime_node(dt.iso_string())
			}
		}
		return mk_err('cx-err:CXER0290',
			'cast: cannot cast `${s}` to :datetime — not an ISO 8601 date or datetime')
	}
	return mk_err('cx-err:CXER0290',
		'cast: cannot cast a ${scalar_type_label(k)} to :datetime — a date, a datetime or an ISO 8601 date/datetime string casts')
}

pub fn decode_datetime(n cx.Node) ?TDateTime {
	s := time_arg_str(n) or { return none }
	if dt := parse_datetime_iso(s) {
		return dt
	}
	return parse_date_iso(s)
}

// ── time of day (cx-private#1876) ────────────────────────────────────
// cxdm's `time` kind: `hh:mm:ss[.f]`, no date, no zone (lexicon [L24a]). The
// scalar carries its CX image; arithmetic reads it as nanoseconds since
// midnight (cx.time_image_nanos — the data-bin 0x34 reading) and writes the
// canonical image back (cx.time_image_from_nanos: fraction only when
// non-zero, trailing zeros stripped).

pub fn time_tod_node(v string) cx.Node {
	return cx.mk_scalar(.time_type, cx.sv_string(v))
}

// tod_ns_of reads a time-kind scalar as nanoseconds since midnight; none for
// any other value (a time-shaped STRING is not a time — cast it).
pub fn tod_ns_of(n cx.Node) ?i64 {
	if !n.is_scalar_node() || n.scalar_kind() != .time_type {
		return none
	}
	v := n.scalar_value()
	if !v.is_string() {
		return none
	}
	return i64(cx.time_image_nanos(v.string_value()) or { return none })
}

// tod_node_of_ns is the time at `ns` nanoseconds past midnight, wrapped into
// the day (modulo 24 h, so a negative count counts back from midnight).
pub fn tod_node_of_ns(ns i64) cx.Node {
	mut w := ns % ns_per_day
	if w < 0 {
		w += ns_per_day
	}
	return time_tod_node(cx.time_image_from_nanos(u64(w)) or { '00:00:00' })
}

// cast_to_time is [cast v :time] (cx-private#1876): a time casts to itself; a
// string holding a TimeLiteral [L24a] to that time; a datetime to its wall
// clock as written (its local time in its own offset, a zoneless one's own
// clock). Every other source is CXER0290.
fn cast_to_time(v cx.Node) cx.Node {
	if !v.is_scalar_node() {
		return mk_err('cx-err:CXER0290',
			'cast: cannot cast a non-scalar to :time — a time, a datetime or an `HH:MM:SS[.fff]` string casts')
	}
	k := v.scalar_kind()
	sv := v.scalar_value()
	if sv.is_null() {
		return mk_err('cx-err:CXER0290', 'cast: cannot cast null to :time — check for null explicitly first')
	}
	if k == cx.ScalarType.time_type {
		return v
	}
	if k == cx.ScalarType.string_type && sv.is_string() {
		s := sv.string_value()
		if cx.is_time(s) {
			return time_tod_node(cx.canonical_time_text(s))
		}
		return mk_err('cx-err:CXER0290',
			'cast: cannot cast `${s}` to :time — not an `HH:MM:SS[.fff]` time of day (00-23:00-59:00-59)')
	}
	if k == cx.ScalarType.datetime_type && sv.is_string() {
		if dt := parse_datetime_iso(sv.string_value()) {
			return tod_node_of_ns(dt.hour * 3_600_000_000_000 + dt.minute * 60_000_000_000 +
				dt.second * 1_000_000_000 + dt.nanos)
		}
	}
	return mk_err('cx-err:CXER0290',
		'cast: cannot cast a ${scalar_type_label(k)} to :time — a time, a datetime or an `HH:MM:SS[.fff]` string casts')
}
