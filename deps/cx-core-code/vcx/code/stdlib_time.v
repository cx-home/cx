module code

import cx

// stdlib_time.v — native primitives backing the `cx-stdlib/time` module
// (spec/03-approved/stdlib/time.md): its CLOCK-FREE half, composed into
// every profile (RULED: TIMEP-1). The six wall-clock reads are the `time`
// pack, stdlib_time_clock_notd_cx_no_pack_time.v, which an embed build
// leaves out. Date / datetime / duration / instant logic is
// not expressible in pure CX `[?def]` bodies (Gregorian calendar math,
// ISO/RFC parsing, LDML formatting, tz offsets), so the bundle bodies
// bottom out in the primitives dispatched here. See stdlib_dispatch.v
// for the registration line.
//
// ── CX value model (spec §2) ────────────────────────────────────────
//   instant  → i64 nanoseconds since the Unix epoch, ScalarType.int_type.
//   duration → i64 signed nanoseconds internally; ANSWERED as the
//              ScalarType.duration_type scalar (canonical shorthand text,
//              `1h30m`), READ from that scalar or an int (TDUR-1).
//   date     → ScalarType.date_type, ScalarValue string "YYYY-MM-DD".
//   datetime → ScalarType.datetime_type, canonical ISO-8601 string.
//   weekday  → ScalarType.atom_type ("monday".."sunday").
//
// All calendar math is computed internally on a proleptic Gregorian
// calendar (Western only, §7) so results are deterministic regardless
// of the host clock or zoneinfo. The host clock is touched only by the
// impure time-source primitives.
//
// Errors are returned as `[err :code cx-err:CXERxxxx :message …]`
// element nodes (the renderer surfaces the code string, which the
// conformance harness matches against `--- out_err`).

// ── scalar builders ─────────────────────────────────────────────────

fn time_int(v i64) cx.Node {
	return cx.mk_int(v)
}

// time_duration answers the DURATION scalar — the type a `1s` / `100ms`
// literal carries (eval.v's .duration_lit), its text the canonical
// shorthand format-duration writes — so a duration attribute slot
// (`[?timeout per-attempt=…]`, `[?retry delay=…]`) takes the answer of a
// `[returns duration]` verb (time.md §3.5/§3.6; RULED: TDUR-1, #1681) —
// since cx-core-code#44 also duration-add/-sub/-mul/-div and diff. The one
// i64 with no negation, -2^63, has no duration text the grammar reads back
// (time.md §2's range is symmetric), so it is the range refusal, never a
// garbled image.
fn time_duration(ns i64) cx.Node {
	if ns == min_i64 {
		return time_err('cx-err:CXER3304', time_range_msg)
	}
	return cx.mk_scalar(.duration_type, cx.sv_of(format_duration_canonical(ns)))
}

// time_arg_duration reads a `$d::duration` argument as signed nanoseconds:
// the duration scalar (a literal, or a §3.5/§3.6 constructor's answer —
// its text parsed exactly as parse-duration parses), or an int (time.md §1:
// `duration` refines `int`, so a nanosecond count stays a duration).
fn time_arg_duration(n cx.Node) ?i64 {
	if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.duration_type {
		v := n.scalar_value()
		if v.kind() == .string_kind {
			if d := parse_duration_str(v.string_value()) {
				return d
			}
		}
		note_operand_fault('time', 'time-', 'duration', n)
		return none
	}
	return time_arg_int(n)
}

fn time_float(v f64) cx.Node {
	return cx.mk_float(v)
}

fn time_bool(v bool) cx.Node {
	return cx.mk_bool(v)
}

fn time_str(v string) cx.Node {
	return cx.mk_string(v)
}

fn time_atom(v string) cx.Node {
	return cx.mk_scalar(.atom_type, cx.sv_string(v))
}

fn time_date_node(v string) cx.Node {
	return cx.mk_scalar(.date_type, cx.sv_string(v))
}


fn time_null() cx.Node {
	return cx.mk_null()
}

fn time_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__', items: items })
}

fn time_err(err_code string, msg string) cx.Node {
	// err scalar fields (code/message) are attributes; reuse the
	// shared err shape so all err values round-trip identically.
	return mk_err(err_code, msg)
}

// ── argument readers ────────────────────────────────────────────────


fn time_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			.string_kind {
				// A leading-zero numeric token (`01`, `00`) is NOT an Integer
				// per lexicon [L20c] — it is preserved as a string (ZIP/SKU
				// rule). When such a token lands in an integer-parameter
				// position (`[$time:datetime 2030 01 01 00 00 00]`) CX coerces
				// it leniently to the integer it denotes, rather than failing
				// the whole call to a misleading "no callable". Only a pure
				// optionally-signed decimal run coerces; anything else stays
				// rejected.
				return decimal_int_str(v.string_value())
			}
			else {}
		}
	} else if n.is_text_node() {
		n_txt := n.text_node()
		return decimal_int_str(n_txt.value)
	}
	note_operand_fault('time', 'time-', 'int', n)
	return none
}

// decimal_int_str returns the i64 a pure optionally-signed decimal string
// denotes (`05` → 5, `-007` → -7), or none if `s` is not a bare decimal
// integer run. Used for lenient coercion of leading-zero numeric tokens
// ([L20c]) sitting in integer-parameter position.
fn decimal_int_str(s string) ?i64 {
	if s.len == 0 {
		return none
	}
	mut i := 0
	if s[0] == `-` || s[0] == `+` {
		i = 1
	}
	if i >= s.len {
		return none
	}
	for ; i < s.len; i++ {
		if s[i] < `0` || s[i] > `9` {
			return none
		}
	}
	return s.i64()
}

fn time_arg_type(n cx.Node) ?cx.ScalarType {
	if n.is_scalar_node() {
		return n.scalar_kind()
	}
	note_operand_fault('time', 'time-', 'scalar', n)
	return none
}


// ── duration formatting ──────────────────────────────────────────────

fn format_duration_canonical(ns_in i64) string {
	if ns_in == 0 {
		return '0s'
	}
	mut ns := ns_in
	mut sign := ''
	if ns < 0 {
		sign = '-'
		ns = -ns
	}
	mut out := ''
	d := ns / ns_per_day
	if d > 0 {
		out += '${d}d'
		ns %= ns_per_day
	}
	h := ns / ns_per_hour
	if h > 0 {
		out += '${h}h'
		ns %= ns_per_hour
	}
	m := ns / ns_per_min
	if m > 0 {
		out += '${m}m'
		ns %= ns_per_min
	}
	s := ns / ns_per_s
	if s > 0 {
		out += '${s}s'
		ns %= ns_per_s
	}
	if ns > 0 {
		if ns % ns_per_ms == 0 {
			out += '${ns / ns_per_ms}ms'
		} else if ns % ns_per_us == 0 {
			out += '${ns / ns_per_us}us'
		} else {
			out += '${ns}ns'
		}
	}
	return sign + out
}

// ── timezone table (curated IANA subset + offset rules) ──────────────

struct TzRule {
	name       string
	std_offset i64
	dst_offset i64
	dst_kind   int // 0=none, 1=US, 2=EU, 3=AU(Sydney), 9=zoneinfo with daylight time now
	// zi — the zone read from zoneinfo (stdlib_time_tzif.v, cx-core-code#129);
	// nil for the bundled table's rules. std_offset / dst_offset / dst_kind
	// then describe the zone NOW (the footer rule), for [timezone].
	zi &TzInfo = unsafe { nil }
}

const tz_rules = [
	TzRule{ name: 'UTC', std_offset: 0, dst_offset: 0, dst_kind: 0 },
	TzRule{ name: 'Etc/UTC', std_offset: 0, dst_offset: 0, dst_kind: 0 },
	TzRule{ name: 'America/New_York', std_offset: -5 * 3600, dst_offset: -4 * 3600, dst_kind: 1 },
	TzRule{ name: 'America/Chicago', std_offset: -6 * 3600, dst_offset: -5 * 3600, dst_kind: 1 },
	TzRule{ name: 'America/Denver', std_offset: -7 * 3600, dst_offset: -6 * 3600, dst_kind: 1 },
	TzRule{ name: 'America/Los_Angeles', std_offset: -8 * 3600, dst_offset: -7 * 3600, dst_kind: 1 },
	TzRule{ name: 'Europe/London', std_offset: 0, dst_offset: 1 * 3600, dst_kind: 2 },
	TzRule{ name: 'Europe/Paris', std_offset: 1 * 3600, dst_offset: 2 * 3600, dst_kind: 2 },
	TzRule{ name: 'Europe/Berlin', std_offset: 1 * 3600, dst_offset: 2 * 3600, dst_kind: 2 },
	TzRule{ name: 'Asia/Tokyo', std_offset: 9 * 3600, dst_offset: 9 * 3600, dst_kind: 0 },
	TzRule{ name: 'Asia/Kolkata', std_offset: 5 * 3600 + 1800, dst_offset: 5 * 3600 + 1800, dst_kind: 0 },
	TzRule{ name: 'Australia/Sydney', std_offset: 10 * 3600, dst_offset: 11 * 3600, dst_kind: 3 },
]

fn lookup_tz(name string) ?TzRule {
	// CX_TZ_DIR, then the system tz database, then the bundled snapshot
	// (time.md §3.8; cx-core-code#129, #243); the twelve-zone table only if
	// a build carries no snapshot
	if z := tzif_load(name) {
		std, dst, has := tzif_now_rule(z)
		return TzRule{
			name:       name
			std_offset: std
			dst_offset: dst
			dst_kind:   if has { 9 } else { 0 }
			zi:         z
		}
	}
	for r in tz_rules {
		if r.name == name {
			return r
		}
	}
	return none
}

fn nth_weekday_of_month(y i64, m i64, weekday i64, n int) i64 {
	if n > 0 {
		first_dow := weekday_of(y, m, 1)
		mut delta := weekday - first_dow
		if delta < 0 {
			delta += 7
		}
		return 1 + delta + i64(n - 1) * 7
	}
	last := time_days_in_month(y, m)
	last_dow := weekday_of(y, m, last)
	mut delta := last_dow - weekday
	if delta < 0 {
		delta += 7
	}
	return last - delta
}

fn weekday_of(y i64, m i64, d i64) i64 {
	dc := days_from_civil(y, m, d)
	mut w := (dc + 4) % 7
	if w < 0 {
		w += 7
	}
	return w
}

fn civil_local_to_utc(y i64, m i64, d i64, h i64, mi i64, s i64, offset i64) i64 {
	dc := days_from_civil(y, m, d)
	local_ns := dc * ns_per_day + h * ns_per_hour + mi * ns_per_min + s * ns_per_s
	return local_ns - offset * ns_per_s
}

// dt_instant_overflows reports whether a date falls outside the i64-nanosecond
// instant range (≈ 1677-09-21 .. 2262-04-11 from the 1970 epoch). Beyond it,
// civil_local_to_utc's `dc * ns_per_day` silently wraps to a bogus (often
// negative) instant, so a recurrence walked past it would compare/return
// garbage (an occurrence appearing BEFORE `after`). Callers raise CXER3304.
// The day bound is i64.max / ns_per_day ≈ 106751; ±106750 keeps headroom for
// the intra-day + offset terms.
const max_instant_days = i64(106750)

fn dt_instant_overflows(dt TDateTime) bool {
	dc := days_from_civil(dt.year, dt.month, dt.day)
	return dc > max_instant_days || dc < -max_instant_days
}

// ── #1225: duration arithmetic REFUSES the instant range instead of wrapping ──
//
// `add-hours` (and the whole add / subtract family) computed `instant_ns() +
// delta` on plain i64s: 2263-01-01T00:00:00Z + 720h answered 1678-07-12 — an
// instant in the PAST, which every expiry comparison reads as long overdue
// (fail-open in the destructive direction: a retention sweep would erase).
// time.md §2 bounds instants to ~±292 years of the epoch and names CXER3304
// E_TIME_DURATION_OVERFLOW for arithmetic that leaves it; these helpers make
// that true at every step — the source civil value, the multiply, the add and
// the result are each checked, and a year past ±9999 on the calendar arms is
// CXER3300 (§2's date range).
const time_range_msg = 'E_TIME_DURATION_OVERFLOW: the result lies outside the instant range (~±292 years of the epoch, i64 nanoseconds) — duration arithmetic on a date/datetime is defined only inside it (time.md §2)'
const time_year_msg = 'E_TIME_INVALID_COMPONENT: the result year lies outside ±9999 (time.md §2)'

fn time_ns_mul_checked(n i64, unit i64) ?i64 {
	if n == 0 {
		return i64(0)
	}
	lim := max_i64 / unit
	if n > lim || n < -lim {
		return none
	}
	return n * unit
}

fn time_ns_add_checked(a i64, b i64) ?i64 {
	if (b > 0 && a > max_i64 - b) || (b < 0 && a < min_i64 - b) {
		return none
	}
	return a + b
}

// time_i64_sub_checked is a - b, none where it leaves the i64 range.
fn time_i64_sub_checked(a i64, b i64) ?i64 {
	if (b < 0 && a > max_i64 + b) || (b > 0 && a < min_i64 + b) {
		return none
	}
	return a - b
}

// time_i64_mul_checked is a × n for any signs, none where it leaves the i64
// range (time_ns_mul_checked divides by its unit, so it takes a positive one).
fn time_i64_mul_checked(a i64, n i64) ?i64 {
	if a == 0 || n == 0 {
		return i64(0)
	}
	if (a == -1 && n == min_i64) || (n == -1 && a == min_i64) {
		return none
	}
	p := a * n
	if p / n != a {
		return none
	}
	return p
}

// time_shift_dt shifts a civil date/datetime by delta_ns; none when the source,
// the sum or the result lies outside the instant range.
fn time_shift_dt(dt TDateTime, delta_ns i64, offset i64) ?TDateTime {
	if dt_instant_overflows(dt) {
		return none
	}
	ni := time_ns_add_checked(dt.instant_ns(), delta_ns) or { return none }
	res := dt_from_instant(ni, offset)
	if dt_instant_overflows(res) {
		return none
	}
	return res
}

fn time_year_in_range(y i64) bool {
	return y >= -9999 && y <= 9999
}

fn tz_offset_for(rule TzRule, instant_ns i64) i64 {
	if !isnil(rule.zi) {
		return tzif_offset(rule.zi, instant_ns)
	}
	if rule.dst_kind == 0 {
		return rule.std_offset
	}
	utc := dt_from_instant(instant_ns, 0)
	year := utc.year
	match rule.dst_kind {
		1 {
			start_day := nth_weekday_of_month(year, 3, 0, 2)
			end_day := nth_weekday_of_month(year, 11, 0, 1)
			start_instant := civil_local_to_utc(year, 3, start_day, 2, 0, 0, rule.std_offset)
			end_instant := civil_local_to_utc(year, 11, end_day, 2, 0, 0, rule.dst_offset)
			if instant_ns >= start_instant && instant_ns < end_instant {
				return rule.dst_offset
			}
			return rule.std_offset
		}
		2 {
			start_day := nth_weekday_of_month(year, 3, 0, -1)
			end_day := nth_weekday_of_month(year, 10, 0, -1)
			start_instant := civil_local_to_utc(year, 3, start_day, 1, 0, 0, 0)
			end_instant := civil_local_to_utc(year, 10, end_day, 1, 0, 0, 0)
			if instant_ns >= start_instant && instant_ns < end_instant {
				return rule.dst_offset
			}
			return rule.std_offset
		}
		3 {
			oct_day := nth_weekday_of_month(year, 10, 0, 1)
			apr_day := nth_weekday_of_month(year, 4, 0, 1)
			dst_start := civil_local_to_utc(year, 10, oct_day, 2, 0, 0, rule.std_offset)
			dst_end := civil_local_to_utc(year, 4, apr_day, 3, 0, 0, rule.dst_offset)
			if instant_ns >= dst_start || instant_ns < dst_end {
				return rule.dst_offset
			}
			return rule.std_offset
		}
		else {
			return rule.std_offset
		}
	}
}

// ── LDML pattern formatting (§3.7, root locale English) ───────────────

const month_names_full = ['January', 'February', 'March', 'April', 'May', 'June', 'July',
	'August', 'September', 'October', 'November', 'December']
const month_names_short = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep',
	'Oct', 'Nov', 'Dec']
const weekday_names_full = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday',
	'Saturday']
const weekday_names_short = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
const weekday_atoms = ['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday',
	'saturday']

fn hour_12(h i64) i64 {
	hh := h % 12
	return if hh == 0 { 12 } else { hh }
}

fn format_ldml(dt TDateTime, pattern string) ?string {
	mut out := ''
	mut i := 0
	wd := weekday_of(dt.year, dt.month, dt.day)
	for i < pattern.len {
		c := pattern[i]
		if c == `'` {
			if i + 1 < pattern.len && pattern[i + 1] == `'` {
				out += "'"
				i += 2
				continue
			}
			mut j := i + 1
			for j < pattern.len && pattern[j] != `'` {
				out += pattern[j].ascii_str()
				j++
			}
			i = j + 1
			continue
		}
		is_letter := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
		if !is_letter {
			out += c.ascii_str()
			i++
			continue
		}
		mut j := i
		for j < pattern.len && pattern[j] == c {
			j++
		}
		run := j - i
		tok := c.ascii_str().repeat(run)
		piece := ldml_token(dt, wd, tok) or { return none }
		out += piece
		i = j
	}
	return out
}

fn ldml_token(dt TDateTime, wd i64, tok string) ?string {
	match tok {
		'yyyy' { return pad4(dt.year) }
		'yy' { return pad2(dt.year % 100) }
		'y' { return dt.year.str() }
		'MMMM' { return month_names_full[int(dt.month) - 1] }
		'MMM' { return month_names_short[int(dt.month) - 1] }
		'MM' { return pad2(dt.month) }
		'M' { return dt.month.str() }
		'dd' { return pad2(dt.day) }
		'd' { return dt.day.str() }
		'HH' { return pad2(dt.hour) }
		'H' { return dt.hour.str() }
		'hh' { return pad2(hour_12(dt.hour)) }
		'h' { return hour_12(dt.hour).str() }
		'a' { return if dt.hour < 12 { 'AM' } else { 'PM' } }
		'mm' { return pad2(dt.minute) }
		'm' { return dt.minute.str() }
		'ss' { return pad2(dt.second) }
		's' { return dt.second.str() }
		'SSS' { return pad3(dt.nanos / ns_per_ms) }
		'EEEE' { return weekday_names_full[int(wd)] }
		'EEE' { return weekday_names_short[int(wd)] }
		'z' { return if dt.offset == 0 { 'UTC' } else { fmt_offset(dt.offset) } }
		'Z' { return fmt_offset(dt.offset) }
		else { return none }
	}
}

// ── strftime parsing (§3.6 legacy escape hatch) ──────────────────────

fn parse_strftime(s string, format string) !TDateTime {
	mut year := i64(1970)
	mut month := i64(1)
	mut day := i64(1)
	mut hour := i64(0)
	mut minute := i64(0)
	mut second := i64(0)
	mut si := 0
	mut fi := 0
	for fi < format.len {
		if format[fi] == `%` && fi + 1 < format.len {
			tok := format[fi + 1]
			fi += 2
			match tok {
				`Y` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					year = v
					si = ni
				}
				`m` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					month = v
					si = ni
				}
				`d` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					day = v
					si = ni
				}
				`H` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					hour = v
					si = ni
				}
				`M` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					minute = v
					si = ni
				}
				`S` {
					v, ni := parse_uint_run(s, si)
					if ni == si { return error('malformed') }
					second = v
					si = ni
				}
				`%` {
					if si >= s.len || s[si] != `%` { return error('malformed') }
					si++
				}
				else {
					return error('unknown-token')
				}
			}
		} else {
			if si >= s.len || s[si] != format[fi] {
				return error('malformed')
			}
			si++
			fi++
		}
	}
	if si != s.len {
		return error('malformed')
	}
	if !valid_date(year, month, day) || !valid_time_of_day(hour, minute, second) {
		return error('malformed')
	}
	return TDateTime{ year: year, month: month, day: day, hour: hour, minute: minute,
		second: second, offset: 0 }
}

// ── RFC 2822 parsing (§3.6) ──────────────────────────────────────────

const rfc2822_months = {
	'Jan': i64(1), 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
	'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12
}

fn parse_rfc2822_str(s_in string) ?TDateTime {
	mut s := s_in.trim_space()
	if comma := s.index(',') {
		if comma <= 3 {
			s = s[comma + 1..].trim_space()
		}
	}
	parts := s.split(' ').filter(it != '')
	if parts.len < 5 {
		return none
	}
	day := parts[0].i64()
	month := rfc2822_months[parts[1]] or { return none }
	year_raw := parts[2].i64()
	year := if parts[2].len == 2 {
		if year_raw < 70 { 2000 + year_raw } else { 1900 + year_raw }
	} else {
		year_raw
	}
	tparts := parts[3].split(':')
	if tparts.len < 2 {
		return none
	}
	hour := tparts[0].i64()
	minute := tparts[1].i64()
	second := if tparts.len >= 3 { tparts[2].i64() } else { i64(0) }
	offset := parse_rfc2822_zone(parts[4]) or { return none }
	if !valid_date(year, month, day) || !valid_time_of_day(hour, minute, second) {
		return none
	}
	return TDateTime{ year: year, month: month, day: day, hour: hour, minute: minute,
		second: second, offset: offset }
}

fn parse_rfc2822_zone(z string) ?i64 {
	match z {
		'UT', 'GMT', 'Z' { return i64(0) }
		'EST' { return i64(-5 * 3600) }
		'EDT' { return i64(-4 * 3600) }
		'CST' { return i64(-6 * 3600) }
		'CDT' { return i64(-5 * 3600) }
		'MST' { return i64(-7 * 3600) }
		'MDT' { return i64(-6 * 3600) }
		'PST' { return i64(-8 * 3600) }
		'PDT' { return i64(-7 * 3600) }
		else {}
	}
	if z.len == 5 && (z[0] == `+` || z[0] == `-`) {
		sign := if z[0] == `-` { i64(-1) } else { i64(1) }
		oh := z[1..3].i64()
		om := z[3..5].i64()
		return sign * (oh * 3600 + om * 60)
	}
	return none
}

// ── LDML parsing ─────────────────────────────────────────────────────

fn parse_ldml(s string, pattern string) !TDateTime {
	mut year := i64(1970)
	mut month := i64(1)
	mut day := i64(1)
	mut hour := i64(0)
	mut minute := i64(0)
	mut second := i64(0)
	mut si := 0
	mut pi := 0
	for pi < pattern.len {
		c := pattern[pi]
		if c == `'` {
			if pi + 1 < pattern.len && pattern[pi + 1] == `'` {
				if si >= s.len || s[si] != `'` {
					return error('malformed')
				}
				si++
				pi += 2
				continue
			}
			mut j := pi + 1
			for j < pattern.len && pattern[j] != `'` {
				if si >= s.len || s[si] != pattern[j] {
					return error('malformed')
				}
				si++
				j++
			}
			pi = j + 1
			continue
		}
		is_letter := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
		if !is_letter {
			if si >= s.len || s[si] != c {
				return error('malformed')
			}
			si++
			pi++
			continue
		}
		mut j := pi
		for j < pattern.len && pattern[j] == c {
			j++
		}
		run := j - pi
		tok := c.ascii_str().repeat(run)
		match tok {
			'yyyy', 'yy', 'y' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				year = if tok == 'yy' && v < 100 {
					if v < 70 { 2000 + v } else { 1900 + v }
				} else { v }
				si = ni
			}
			'MM', 'M' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				month = v
				si = ni
			}
			'MMM' {
				if si + 3 > s.len { return error('malformed') }
				mname := s[si..si + 3]
				month = rfc2822_months[mname] or { return error('malformed') }
				si += 3
			}
			'MMMM' {
				mut matched := false
				for mi2, mn in month_names_full {
					if s[si..].starts_with(mn) {
						month = i64(mi2 + 1)
						si += mn.len
						matched = true
						break
					}
				}
				if !matched { return error('malformed') }
			}
			'dd', 'd' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				day = v
				si = ni
			}
			'HH', 'H', 'hh', 'h' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				hour = v
				si = ni
			}
			'mm', 'm' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				minute = v
				si = ni
			}
			'ss', 's' {
				v, ni := parse_uint_run(s, si)
				if ni == si { return error('malformed') }
				second = v
				si = ni
			}
			'a' {
				if s[si..].starts_with('PM') {
					if hour < 12 { hour += 12 }
					si += 2
				} else if s[si..].starts_with('AM') {
					if hour == 12 { hour = 0 }
					si += 2
				} else {
					return error('malformed')
				}
			}
			else {
				return error('unknown-token')
			}
		}
		pi = j
	}
	if si != s.len {
		return error('malformed')
	}
	if !valid_date(year, month, day) || !valid_time_of_day(hour, minute, second) {
		return error('malformed')
	}
	return TDateTime{ year: year, month: month, day: day, hour: hour, minute: minute,
		second: second, offset: 0 }
}

// ── element builders ─────────────────────────────────────────────────

// time_int_attr builds an int-typed attribute. duration-parts
// timezone scalar fields are attributes, not labeled slots.
fn time_int_attr(label string, v i64) cx.Attribute {
	return cx.new_attribute(label, cx.sv_of(v), cx.AttributeMeta{
		data_type: ?string('int')
	})
}

fn duration_parts_element(ns_in i64) cx.Node {
	mut ns := ns_in
	mut neg := false
	if ns < 0 {
		neg = true
		ns = -ns
	}
	days := ns / ns_per_day
	ns %= ns_per_day
	hours := ns / ns_per_hour
	ns %= ns_per_hour
	mins := ns / ns_per_min
	ns %= ns_per_min
	secs := ns / ns_per_s
	ns %= ns_per_s
	sign := if neg { i64(-1) } else { i64(1) }
	return cx.mk_element(cx.Element{
		name: 'duration-parts'
		attrs: [
			time_int_attr('days', sign * days),
			time_int_attr('hours', sign * hours),
			time_int_attr('minutes', sign * mins),
			time_int_attr('seconds', sign * secs),
			time_int_attr('nanoseconds', sign * ns),
		]
	})
}

fn iso_week_of_year(y i64, m i64, d i64) i64 {
	dc := days_from_civil(y, m, d)
	mut iso_dow := weekday_of(y, m, d)
	iso_dow = if iso_dow == 0 { 7 } else { iso_dow }
	thursday := dc + (4 - iso_dow)
	ty, _, _ := civil_from_days(thursday)
	jan1 := days_from_civil(ty, 1, 1)
	return (thursday - jan1) / 7 + 1
}

fn timezone_element(rule TzRule) cx.Node {
	has_dst := rule.dst_kind != 0
	// name/offset/dst are scalar fields → attributes.
	return cx.mk_element(cx.Element{
		name: 'timezone'
		attrs: [
			cx.new_attribute('name', cx.sv_of(rule.name), cx.AttributeMeta{
				data_type: ?string(none)
			}),
			time_int_attr('offset', rule.std_offset),
			cx.new_attribute('dst', cx.sv_of(has_dst), cx.AttributeMeta{
				data_type: ?string('bool')
			}),
		]
	})
}

fn format_rfc2822(dt TDateTime) string {
	wd := weekday_of(dt.year, dt.month, dt.day)
	zone := if dt.offset == 0 {
		'+0000'
	} else {
		sign := if dt.offset < 0 { '-' } else { '+' }
		a := if dt.offset < 0 { -dt.offset } else { dt.offset }
		'${sign}${pad2(a / 3600)}${pad2((a % 3600) / 60)}'
	}
	return '${weekday_names_short[int(wd)]}, ${pad2(dt.day)} ${month_names_short[int(dt.month) - 1]} ${pad4(dt.year)} ${pad2(dt.hour)}:${pad2(dt.minute)}:${pad2(dt.second)} ${zone}'
}

fn format_relative(target i64, now i64) string {
	diff := target - now
	a := if diff < 0 { -diff } else { diff }
	future := diff > 0
	mut amount := i64(0)
	mut unit := ''
	if a < ns_per_min {
		amount = a / ns_per_s
		unit = 'second'
	} else if a < ns_per_hour {
		amount = a / ns_per_min
		unit = 'minute'
	} else if a < ns_per_day {
		amount = a / ns_per_hour
		unit = 'hour'
	} else if a < 30 * ns_per_day {
		amount = a / ns_per_day
		unit = 'day'
	} else if a < 365 * ns_per_day {
		amount = a / (30 * ns_per_day)
		unit = 'month'
	} else {
		amount = a / (365 * ns_per_day)
		unit = 'year'
	}
	if amount == 0 {
		return 'just now'
	}
	plural := if amount == 1 { '' } else { 's' }
	if future {
		return 'in ${amount} ${unit}${plural}'
	}
	return '${amount} ${unit}${plural} ago'
}

// ── decode helpers ───────────────────────────────────────────────────

fn decode_date(n cx.Node) ?TDateTime {
	s := time_arg_str(n) or { return none }
	if dt := parse_date_iso(s) {
		return dt
	}
	return parse_datetime_iso(s)
}


fn decode_date_or_datetime(n cx.Node) ?TDateTime {
	s := time_arg_str(n) or { return none }
	if dt := parse_datetime_iso(s) {
		return dt
	}
	return parse_date_iso(s)
}

fn decode_any_instant(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		match n.scalar_value().kind() {
			.int_kind {
				return n.scalar_value().int_value()
			}
			.string_kind {
				dt := decode_date_or_datetime(n) or { return none }
				return dt.instant_ns()
			}
			else {}
		}
	}
	return none
}

// time_tod_mixed refuses a time of day paired with a date or datetime: a
// clock with no date names no instant to compare or subtract (cx-private#1876).
fn time_tod_mixed(verb string) cx.Node {
	return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT: ${verb} pairs a time of day with a date or datetime — a time names no instant; compare two times, or cast the datetime with [cast \$dt :time]')
}

// ldml_date_or_zone_symbol answers the first LDML pattern letter outside a
// quoted literal that names a date or zone field (anything but the clock
// symbols H h K k m s S a), or none.
fn ldml_date_or_zone_symbol(pattern string) ?string {
	mut i := 0
	for i < pattern.len {
		c := pattern[i]
		if c == `'` {
			if i + 1 < pattern.len && pattern[i + 1] == `'` {
				i += 2
				continue
			}
			mut j := i + 1
			for j < pattern.len && pattern[j] != `'` {
				j++
			}
			i = j + 1
			continue
		}
		if ((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)) && c !in [`H`, `h`, `K`, `k`, `m`, `s`, `S`, `a`] {
			return c.ascii_str()
		}
		i++
	}
	return none
}

fn time_add_duration(target cx.Node, dur cx.Node, sign i64) ?cx.Node {
	delta := time_arg_duration(dur) or { return none }
	signed := sign * delta
	dtype := time_arg_type(target) or { return none }
	match dtype {
		.int_type {
			base := time_arg_int(target) or { return none }
			sum := time_ns_add_checked(base, signed) or { return time_err('cx-err:CXER3304', time_range_msg) }
			return time_int(sum)
		}
		.date_type {
			dt := decode_date(target) or { return none }
			res := time_shift_dt(dt, signed, 0) or { return time_err('cx-err:CXER3304', time_range_msg) }
			// a duration with a sub-day part answers the date's midnight UTC
			// plus the duration — a datetime — never the date with the part
			// dropped; whole days keep answering a date (time.md §3.4;
			// GAPS-1, cx-private#1809 §21).
			if signed % ns_per_day != 0 {
				return time_datetime_node(res.datetime_string())
			}
			return time_date_node(res.date_string())
		}
		.datetime_type {
			dt := decode_datetime(target) or { return none }
			res := time_shift_dt(dt, signed, dt.offset) or { return time_err('cx-err:CXER3304', time_range_msg) }
			// a zoneless datetime stays zoneless (time.md §2.2; GAPS-1).
			return time_datetime_node(TDateTime{ ...res, zoneless: dt.zoneless }.iso_string())
		}
		.time_type {
			// cx-private#1876: a time of day plus a duration wraps around
			// midnight (modulo 24 h) — java.time LocalTime.plus, SQL
			// `TIME + INTERVAL` (time.md §3.4).
			t := tod_ns_of(target) or { return none }
			return tod_node_of_ns(t + signed % ns_per_day)
		}
		else {
			return none
		}
	}
}

// time_subject_is_datetime reports whether a Period operation's subject
// (one decode_date read) is a datetime — its text not a bare ISO date — whose
// time of day and offset the answer keeps (time.md §2.1; GAPS-1,
// cx-private#1809 §22).
fn time_subject_is_datetime(n cx.Node) bool {
	s := time_arg_str(n) or { return false }
	parse_date_iso(s) or { return true }
	return false
}

// add_months_clamp: keep_time answers a datetime — dt's time of day and
// offset on the later calendar month (time.md §2.1; GAPS-1, cx-private#1809
// §22); otherwise a date.
fn add_months_clamp(dt TDateTime, n i64, strict bool, keep_time bool) cx.Node {
	total := (dt.year * 12 + (dt.month - 1)) + n
	mut y := total / 12
	mut m := total % 12
	if m < 0 {
		m += 12
		y -= 1
	}
	m += 1
	if !time_year_in_range(y) {
		return time_err('cx-err:CXER3300', time_year_msg)
	}
	max_day := time_days_in_month(y, m)
	if dt.day > max_day {
		if strict {
			return time_err('cx-err:CXER3300',
				'E_TIME_INVALID_COMPONENT: day ${dt.day} does not exist in ${y}-${m}')
		}
		if keep_time {
			return time_datetime_node(TDateTime{ ...dt, year: y, month: m, day: max_day }.iso_string())
		}
		return time_date_node(TDateTime{ year: y, month: m, day: max_day }.date_string())
	}
	if keep_time {
		return time_datetime_node(TDateTime{ ...dt, year: y, month: m }.iso_string())
	}
	return time_date_node(TDateTime{ year: y, month: m, day: dt.day }.date_string())
}

// ── recurrence (§3.10 — RFC 5545 RRULE + cron) ───────────────────────
//
// A `[recurrence …]` is a pure, homoiconic value. Internal model:
//
//   [recurrence freq=:weekly interval=2 anchor="…" tz="…" wkst=:monday
//     count=N | until="…"
//     [by-second 0 30] [by-minute …] [by-hour …]
//     [by-day :tuesday [nth -1 :friday]]
//     [by-month-day …] [by-year-day …] [by-week-no …] [by-month …]
//     [by-set-pos …]]
//
// freq / interval / anchor / tz / wkst / count / until are attributes;
// the BY* parts are child elements. `recurrence` builds + validates this
// shape; every other §3.10 function reads it back via `recur_rule_from`.
//
// Expansion semantics mirror RFC 5545 §3.3.10: starting from the anchor,
// each interval of `freq`×`interval` produces a candidate set; BY* parts
// coarser-than-or-equal-to freq FILTER, finer parts EXPAND, in the RFC's
// fixed order; BYSETPOS selects the i-th / i-th-from-last of the sorted
// candidate set of one interval. anchor / until are wall-clock LOCAL in
// `tz`, so BYHOUR/MINUTE/SECOND are evaluated in that zone and a rule
// round-trips through DST without drift (gap→forward / overlap→earlier).

const recur_max_occurrences = i64(100000)

// freq codes (coarse→fine order used for BY* filter/expand classification)
const freq_yearly = 0
const freq_monthly = 1
const freq_weekly = 2
const freq_daily = 3
const freq_hourly = 4
const freq_minutely = 5
const freq_secondly = 6

fn recur_freq_from_atom(a string) ?int {
	return match a {
		'yearly' { freq_yearly }
		'monthly' { freq_monthly }
		'weekly' { freq_weekly }
		'daily' { freq_daily }
		'hourly' { freq_hourly }
		'minutely' { freq_minutely }
		'secondly' { freq_secondly }
		else { none }
	}
}

fn recur_freq_to_atom(f int) string {
	return match f {
		freq_yearly { 'yearly' }
		freq_monthly { 'monthly' }
		freq_weekly { 'weekly' }
		freq_daily { 'daily' }
		freq_hourly { 'hourly' }
		freq_minutely { 'minutely' }
		freq_secondly { 'secondly' }
		else { 'daily' }
	}
}

fn recur_freq_to_rrule(f int) string {
	return match f {
		freq_yearly { 'YEARLY' }
		freq_monthly { 'MONTHLY' }
		freq_weekly { 'WEEKLY' }
		freq_daily { 'DAILY' }
		freq_hourly { 'HOURLY' }
		freq_minutely { 'MINUTELY' }
		freq_secondly { 'SECONDLY' }
		else { 'DAILY' }
	}
}

fn recur_freq_from_rrule(s string) ?int {
	return match s {
		'YEARLY' { freq_yearly }
		'MONTHLY' { freq_monthly }
		'WEEKLY' { freq_weekly }
		'DAILY' { freq_daily }
		'HOURLY' { freq_hourly }
		'MINUTELY' { freq_minutely }
		'SECONDLY' { freq_secondly }
		else { none }
	}
}

// weekday atom ↔ index. RFC 5545 numbers weekdays MO..SU; this engine
// uses the civil weekday_of convention (0=Sunday .. 6=Saturday).
const recur_weekday_atoms = ['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday',
	'saturday']
const recur_weekday_rrule = ['SU', 'MO', 'TU', 'WE', 'TH', 'FR', 'SA']

fn recur_weekday_from_atom(a string) ?i64 {
	for i, w in recur_weekday_atoms {
		if w == a {
			return i64(i)
		}
	}
	return none
}

fn recur_weekday_from_rrule(s string) ?i64 {
	for i, w in recur_weekday_rrule {
		if w == s {
			return i64(i)
		}
	}
	return none
}

// A BYDAY entry: weekday plus an optional ordinal (0 = no ordinal).
struct RecurByDay {
	weekday i64
	ord     int // 0 = plain; ±N = nth/from-last within month (MONTHLY/YEARLY)
}

// The parsed, validated recurrence rule.
struct RecurRule {
	freq        int
	interval    i64
	anchor      TDateTime // wall-clock local in tz
	tz          string
	wkst        i64 // civil index of week-start
	count       i64 // 0 = unbounded by count
	has_count   bool
	until       TDateTime // wall-clock local in tz
	has_until   bool
	by_second   []i64
	by_minute   []i64
	by_hour     []i64
	by_day      []RecurByDay
	by_monthday []i64
	by_yearday  []i64
	by_weekno   []i64
	by_month    []i64
	by_setpos   []i64
}

fn (r RecurRule) is_finite() bool {
	return r.has_count || r.has_until
}

// ── reading a [recurrence] element into a RecurRule ──────────────────

fn recur_attr_str(el cx.Element, name string) ?string {
	for a in el.attrs {
		if a.name == name {
			v := a.value
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return none
}

fn recur_attr_int(el cx.Element, name string) ?i64 {
	for a in el.attrs {
		if a.name == name {
			v := a.value
			match v.kind() {
				.int_kind { return v.int_value() }
				.float_kind { return i64(v.float_value()) }
				else {}
			}
		}
	}
	return none
}

fn recur_child(el cx.Element, name string) ?cx.Element {
	for it in el.items {
		if it.is_element() && it.element_head().name == name {
			return *it.element()
		}
	}
	return none
}

// recur_int_list reads the bare int items of a `[by-* N N N]` child.
fn recur_int_list(el cx.Element, name string) []i64 {
	mut out := []i64{}
	if c := recur_child(el, name) {
		for it in c.items {
			if it.is_scalar_node() {
				v := it.scalar_value()
				match v.kind() {
					.int_kind { out << v.int_value() }
					.float_kind { out << i64(v.float_value()) }
					else {}
				}
			}
		}
	}
	return out
}

// recur_atom_of reads a scalar node as an atom string (no leading colon).
fn recur_atom_of(n cx.Node) ?string {
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.atom_type {
			v := n.scalar_value()
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return none
}

// recur_parse_byday reads `[by-day :tuesday [nth -1 :friday]]` into
// RecurByDay entries. Plain weekday atoms → ord 0; `[nth N :weekday]` →
// ordinal N. Returns an error string on malformed content.
fn recur_parse_byday(el cx.Element) !([]RecurByDay) {
	mut out := []RecurByDay{}
	c := recur_child(el, 'by-day') or { return out }
	for it in c.items {
		if a := recur_atom_of(it) {
			wd := recur_weekday_from_atom(a) or { return error('bad-weekday') }
			out << RecurByDay{ weekday: wd, ord: 0 }
			continue
		}
		if it.is_element() && it.element_head().name == 'nth' {
			it_el := it.element()
			if it_el.items.len < 2 {
				return error('bad-nth')
			}
			ord := if it_el.items[0].is_scalar_node() {
				v := it_el.items[0].scalar_value()
				match v.kind() {
					.int_kind { int(v.int_value()) }
					.float_kind { int(v.float_value()) }
					else { return error('bad-nth') }
				}
			} else {
				return error('bad-nth')
			}
			wda := recur_atom_of(it_el.items[1]) or { return error('bad-nth') }
			wd := recur_weekday_from_atom(wda) or { return error('bad-weekday') }
			if ord == 0 {
				return error('bad-nth')
			}
			out << RecurByDay{ weekday: wd, ord: ord }
			continue
		}
		return error('bad-byday')
	}
	return out
}

// recur_rule_from validates and lifts a `[recurrence]` element. Returns
// an err Node (CXER3322 / CXER3323) on fault, threaded through `!`-style
// by returning `?` none + a separate validated path. Here we return a
// Result whose error message is the CXER code+mnemonic for the caller.
fn recur_rule_from(n cx.Node) !RecurRule {
	if !n.is_element() {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: not a [recurrence] element')
	}
	el := n.element()
	if el.name != 'recurrence' {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: expected [recurrence], got [${el.name}]')
	}
	// freq (required atom)
	freq_atom := recur_attr_str(el, 'freq') or {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: missing freq')
	}
	freq := recur_freq_from_atom(freq_atom) or {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: unknown freq :${freq_atom}')
	}
	// interval (default 1, positive)
	mut interval := i64(1)
	if iv := recur_attr_int(el, 'interval') {
		interval = iv
	}
	if interval < 1 {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: interval must be positive')
	}
	// anchor (required datetime, wall-clock local)
	anchor_s := recur_attr_str(el, 'anchor') or {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: missing anchor')
	}
	anchor := parse_datetime_iso(anchor_s) or {
		dt := parse_date_iso(anchor_s) or {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: bad anchor ${anchor_s}')
		}
		dt
	}
	// tz (default UTC)
	tz := recur_attr_str(el, 'tz') or { 'UTC' }
	if _ := lookup_tz(tz) {} else {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: unknown tz ${tz}')
	}
	// wkst (default monday)
	mut wkst := i64(1)
	if w := recur_attr_str(el, 'wkst') {
		wkst = recur_weekday_from_atom(w) or {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: unknown wkst :${w}')
		}
	}
	// count / until (mutually exclusive)
	mut has_count := false
	mut count := i64(0)
	if c := recur_attr_int(el, 'count') {
		has_count = true
		count = c
		if count < 1 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: count must be positive')
		}
	}
	mut has_until := false
	mut until := TDateTime{}
	if u := recur_attr_str(el, 'until') {
		has_until = true
		until = parse_datetime_iso(u) or {
			parse_date_iso(u) or {
				return error('CXER3322|E_TIME_RULE_FIELD_INVALID: bad until ${u}')
			}
		}
	}
	if has_count && has_until {
		return error('CXER3323|E_TIME_RULE_CONTRADICTORY: count and until are mutually exclusive')
	}
	// BY* parts
	by_second := recur_int_list(el, 'by-second')
	by_minute := recur_int_list(el, 'by-minute')
	by_hour := recur_int_list(el, 'by-hour')
	by_day := recur_parse_byday(el) or {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: bad by-day')
	}
	by_monthday := recur_int_list(el, 'by-month-day')
	by_yearday := recur_int_list(el, 'by-year-day')
	by_weekno := recur_int_list(el, 'by-week-no')
	by_month := recur_int_list(el, 'by-month')
	by_setpos := recur_int_list(el, 'by-set-pos')
	// range validation
	for v in by_second {
		if v < 0 || v > 60 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-second ${v}')
		}
	}
	for v in by_minute {
		if v < 0 || v > 59 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-minute ${v}')
		}
	}
	for v in by_hour {
		if v < 0 || v > 23 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-hour ${v}')
		}
	}
	for v in by_monthday {
		if v == 0 || v < -31 || v > 31 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-month-day ${v}')
		}
	}
	for v in by_yearday {
		if v == 0 || v < -366 || v > 366 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-year-day ${v}')
		}
	}
	for v in by_weekno {
		if v == 0 || v < -53 || v > 53 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-week-no ${v}')
		}
	}
	for v in by_month {
		if v < 1 || v > 12 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-month ${v}')
		}
	}
	for v in by_setpos {
		if v == 0 || v < -366 || v > 366 {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-set-pos ${v}')
		}
	}
	// ordinal BYDAY only legal under MONTHLY/YEARLY (RFC 5545)
	for bd in by_day {
		if bd.ord != 0 && freq != freq_monthly && freq != freq_yearly {
			return error('CXER3322|E_TIME_RULE_FIELD_INVALID: ordinal by-day requires monthly/yearly freq')
		}
	}
	// BYWEEKNO only valid with YEARLY (RFC 5545)
	if by_weekno.len > 0 && freq != freq_yearly {
		return error('CXER3322|E_TIME_RULE_FIELD_INVALID: by-week-no requires yearly freq')
	}
	rule := RecurRule{
		freq: freq, interval: interval, anchor: anchor, tz: tz, wkst: wkst,
		count: count, has_count: has_count, until: until, has_until: has_until,
		by_second: by_second, by_minute: by_minute, by_hour: by_hour,
		by_day: by_day, by_monthday: by_monthday, by_yearday: by_yearday,
		by_weekno: by_weekno, by_month: by_month, by_setpos: by_setpos,
	}
	// contradiction check: a fixed BYMONTH+BYMONTHDAY combination that can
	// never occur (e.g. month 2 + day 30).
	recur_check_contradictory(rule)!
	return rule
}

// recur_check_contradictory rejects rules that can provably never fire.
fn recur_check_contradictory(r RecurRule) ! {
	// BYMONTH=M + BYMONTHDAY=D with D exceeding every chosen month's max
	// (using a leap year for February's upper bound).
	if r.by_month.len > 0 && r.by_monthday.len > 0 {
		mut any_ok := false
		for m in r.by_month {
			max_d := time_days_in_month(2000, m) // 2000 is leap → Feb=29
			for d in r.by_monthday {
				ad := if d < 0 { max_d + d + 1 } else { d }
				if ad >= 1 && ad <= max_d {
					any_ok = true
				}
			}
		}
		if !any_ok {
			return error('CXER3323|E_TIME_RULE_CONTRADICTORY: by-month + by-month-day can never coincide')
		}
	}
}

// recur_resolve_local resolves a wall-clock LOCAL datetime in `tz` to its UTC
// offset, handling the two DST edge cases verbatim per §4.2:
//   • OVERLAP (fall-back): the local time exists under BOTH offsets → adopt
//     the EARLIER instant (the pre-transition offset). The prior two-pass
//     SEEDED with std_offset and so resolved to the LATER (post-transition)
//     offset — wrong by one hour for every fall-back-overlap local time.
//   • GAP (spring-forward): the local time exists under NEITHER offset → roll
//     the wall clock FORWARD by the spring jump to the next valid local time,
//     rather than emitting a nonexistent local label.
// Returns the resolved offset AND the (possibly rolled-forward) wall clock.
fn recur_resolve_local(rule TzRule, dt TDateTime) (i64, TDateTime) {
	if !isnil(rule.zi) {
		return tzif_resolve_local(rule.zi, dt)
	}
	if rule.dst_kind == 0 {
		return rule.std_offset, dt
	}
	inst_dst := civil_local_to_utc(dt.year, dt.month, dt.day, dt.hour, dt.minute,
		dt.second, rule.dst_offset)
	inst_std := civil_local_to_utc(dt.year, dt.month, dt.day, dt.hour, dt.minute,
		dt.second, rule.std_offset)
	dst_valid := tz_offset_for(rule, inst_dst) == rule.dst_offset
	std_valid := tz_offset_for(rule, inst_std) == rule.std_offset
	if dst_valid && std_valid {
		// Overlap: both interpretations are self-consistent → the EARLIER
		// instant wins (smaller UTC ns).
		if inst_dst <= inst_std {
			return rule.dst_offset, dt
		}
		return rule.std_offset, dt
	}
	if dst_valid {
		return rule.dst_offset, dt
	}
	if std_valid {
		return rule.std_offset, dt
	}
	// Gap: neither interpretation is valid (the local time is skipped by the
	// spring-forward jump). Roll the wall clock forward by the jump size and
	// resolve at the post-gap offset.
	gap := rule.dst_offset - rule.std_offset
	wall_ns := civil_local_to_utc(dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second, 0)
	rolled := dt_from_instant(wall_ns + gap * ns_per_s, 0)
	inst := civil_local_to_utc(rolled.year, rolled.month, rolled.day, rolled.hour,
		rolled.minute, rolled.second, rule.dst_offset)
	return tz_offset_for(rule, inst), rolled
}

// recur_local_to_instant converts a wall-clock local datetime in `tz`
// to a UTC instant (ns).
fn recur_local_to_instant(tzname string, dt TDateTime) i64 {
	rule := lookup_tz(tzname) or {
		return dt.instant_ns()
	}
	off, rd := recur_resolve_local(rule, dt)
	return civil_local_to_utc(rd.year, rd.month, rd.day, rd.hour, rd.minute, rd.second, off)
}

// recur_render_local builds the canonical datetime string for a local
// wall-clock value in `tz`, carrying the resolved offset (and, for a gap
// time, the rolled-forward wall clock).
fn recur_render_local(tzname string, dt TDateTime) string {
	rule := lookup_tz(tzname) or {
		return TDateTime{ ...dt, offset: 0 }.datetime_string()
	}
	off, rd := recur_resolve_local(rule, dt)
	return TDateTime{ ...rd, offset: off }.datetime_string()
}

// ── expansion engine ─────────────────────────────────────────────────
//
// recur_expand walks intervals from the anchor, building candidate
// wall-clock-local datetimes per interval, applies BYSETPOS, filters to
// the [lo, hi) window (UTC instants), and yields ascending instants
// until `limit` results are gathered, the window upper bound is passed,
// or the rule is exhausted (count / until). `lo_inclusive` controls
// whether a candidate exactly at `lo` is admitted.
//
// Returns (results, hit_budget). hit_budget=true means the search budget
// was exhausted without naturally terminating → CXER3325 for unbounded
// queries.

struct RecurCandidate {
	dt      TDateTime // wall-clock local
	instant i64       // UTC ns
}

// recur_candidates_for_interval builds the sorted candidate set for the
// interval whose "current" reference date is (cy, cm, cd) — interpreted
// per freq. Produces wall-clock-local TDateTime values.
fn recur_candidates_for_interval(r RecurRule, base TDateTime) []TDateTime {
	mut days := [][]i64{} // list of (year, month, day) triples
	match r.freq {
		freq_yearly {
			days = recur_yearly_days(r, base.year)
		}
		freq_monthly {
			days = recur_monthly_days(r, base.year, base.month)
		}
		freq_weekly {
			days = recur_weekly_days(r, base)
		}
		freq_daily {
			days = recur_daily_days(r, base)
		}
		else {
			// HOURLY/MINUTELY/SECONDLY: the single base day/time. Date BY*
			// filter the base day; time BY* at-or-coarser than freq filter
			// base's components, finer parts expand (handled below).
			if recur_passes_filters(r, base.year, base.month, base.day) {
				// hour: filter for HOURLY+ (freq <= hourly grain), expand for
				// nothing coarser here. For HOURLY, by-hour filters base.hour.
				hour_ok := r.by_hour.len == 0 || base.hour in r.by_hour
				// minute: filters for HOURLY/MINUTELY; expands for HOURLY when
				// by-minute present.
				min_filter := r.freq == freq_minutely || r.freq == freq_secondly
				min_ok := !min_filter || r.by_minute.len == 0 || base.minute in r.by_minute
				sec_filter := r.freq == freq_secondly
				sec_ok := !sec_filter || r.by_second.len == 0 || base.second in r.by_second
				if hour_ok && min_ok && sec_ok {
					days = [[base.year, base.month, base.day]]
				}
			}
		}
	}
	mut out := []TDateTime{}
	// time-component expansion. For sub-daily freqs the coarser-or-equal
	// parts were already filtered against `base` above; here we expand the
	// finer parts (and default the rest to base's components).
	mut hours := [base.hour]
	mut mins := [base.minute]
	mut secs := [base.second]
	if r.freq <= freq_daily {
		// coarser than hourly: all time parts expand from their BY lists
		if r.by_hour.len > 0 {
			hours = r.by_hour.clone()
		}
		if r.by_minute.len > 0 {
			mins = r.by_minute.clone()
		}
		if r.by_second.len > 0 {
			secs = r.by_second.clone()
		}
	} else if r.freq == freq_hourly {
		// hour fixed by base; minute/second expand
		if r.by_minute.len > 0 {
			mins = r.by_minute.clone()
		}
		if r.by_second.len > 0 {
			secs = r.by_second.clone()
		}
	} else if r.freq == freq_minutely {
		// hour+minute fixed by base; second expands
		if r.by_second.len > 0 {
			secs = r.by_second.clone()
		}
	}
	for ymd in days {
		for h in hours {
			for mi in mins {
				for s in secs {
					out << TDateTime{
						year: ymd[0], month: ymd[1], day: ymd[2],
						hour: h, minute: mi, second: s, nanos: 0,
					}
				}
			}
		}
	}
	// sort ascending by wall-clock
	out.sort_with_compare(fn (a &TDateTime, b &TDateTime) int {
		ia := civil_local_to_utc(a.year, a.month, a.day, a.hour, a.minute, a.second, 0)
		ib := civil_local_to_utc(b.year, b.month, b.day, b.hour, b.minute, b.second, 0)
		if ia < ib { return -1 }
		if ia > ib { return 1 }
		return 0
	})
	return out
}

fn recur_passes_filters(r RecurRule, y i64, m i64, d i64) bool {
	if r.by_month.len > 0 && m !in r.by_month {
		return false
	}
	if r.by_monthday.len > 0 {
		max_d := time_days_in_month(y, m)
		mut ok := false
		for md in r.by_monthday {
			ad := if md < 0 { max_d + md + 1 } else { md }
			if ad == d {
				ok = true
			}
		}
		if !ok {
			return false
		}
	}
	if r.by_yearday.len > 0 {
		ydays := if time_is_leap(y) { i64(366) } else { i64(365) }
		doy := days_from_civil(y, m, d) - days_from_civil(y, 1, 1) + 1
		mut ok := false
		for yd in r.by_yearday {
			ad := if yd < 0 { ydays + yd + 1 } else { yd }
			if ad == doy {
				ok = true
			}
		}
		if !ok {
			return false
		}
	}
	if r.by_day.len > 0 {
		wd := weekday_of(y, m, d)
		mut ok := false
		for bd in r.by_day {
			if bd.weekday != wd {
				continue
			}
			if bd.ord == 0 {
				ok = true
				continue
			}
			// ordinal within month
			target := nth_weekday_of_month(y, m, bd.weekday, bd.ord)
			if target == d {
				ok = true
			}
		}
		if !ok {
			return false
		}
	}
	if r.by_weekno.len > 0 {
		wk := iso_week_of_year(y, m, d)
		// support negative week numbers relative to year's last ISO week
		last_wk := iso_week_of_year(y, 12, 28)
		mut ok := false
		for wn in r.by_weekno {
			aw := if wn < 0 { last_wk + wn + 1 } else { wn }
			if aw == wk {
				ok = true
			}
		}
		if !ok {
			return false
		}
	}
	return true
}

// recur_yearly_days enumerates all (y,m,d) in `year` satisfying the date
// BY* filters; if none of the date-narrowing BY* parts are present, the
// anchor's month/day seeds the set.
fn recur_yearly_days(r RecurRule, year i64) [][]i64 {
	mut out := [][]i64{}
	has_date_by := r.by_month.len > 0 || r.by_monthday.len > 0 || r.by_yearday.len > 0
		|| r.by_day.len > 0 || r.by_weekno.len > 0
	if !has_date_by {
		// RFC 5545 §3.3.10: a recurrence computed to an invalid date (a YEARLY
		// rule anchored on Feb 29 evaluated in a non-leap year) is IGNORED, not
		// clamped to Feb 28. Skip the year rather than emit 2025-02-29.
		if !valid_date(year, r.anchor.month, r.anchor.day) {
			return out
		}
		out << [year, r.anchor.month, r.anchor.day]
		return out
	}
	for m in 1 .. 13 {
		dim := time_days_in_month(year, m)
		for d in 1 .. (dim + 1) {
			if recur_passes_filters(r, year, m, d) {
				out << [year, i64(m), i64(d)]
			}
		}
	}
	return out
}

fn recur_monthly_days(r RecurRule, year i64, month i64) [][]i64 {
	mut out := [][]i64{}
	if r.by_month.len > 0 && month !in r.by_month {
		return out
	}
	has_day_by := r.by_monthday.len > 0 || r.by_day.len > 0 || r.by_yearday.len > 0
	if !has_day_by {
		// RFC 5545 §3.3.10: a MONTHLY rule with no BYMONTHDAY recurs on the
		// anchor's day-of-month; a month that lacks that day (the 31st in Feb/
		// Apr/Jun/Sep/Nov) is SKIPPED, NOT clamped to the month's last day. The
		// §4.1 clamp applies to calendar add-months arithmetic, never to RRULE
		// expansion — clamping here would fabricate instances RFC says to omit.
		dim := time_days_in_month(year, month)
		if r.anchor.day > dim {
			return out
		}
		out << [year, month, r.anchor.day]
		return out
	}
	dim := time_days_in_month(year, month)
	for d in 1 .. (dim + 1) {
		if recur_passes_filters(r, year, month, d) {
			out << [year, month, i64(d)]
		}
	}
	return out
}

fn recur_weekly_days(r RecurRule, base TDateTime) [][]i64 {
	mut out := [][]i64{}
	// the 7 days of the week containing `base`, starting at wkst
	base_dc := days_from_civil(base.year, base.month, base.day)
	base_wd := weekday_of(base.year, base.month, base.day)
	mut delta := base_wd - r.wkst
	if delta < 0 {
		delta += 7
	}
	week_start := base_dc - delta
	for i in 0 .. 7 {
		dc := week_start + i
		y, m, d := civil_from_days(dc)
		if r.by_day.len > 0 {
			wd := weekday_of(y, m, d)
			mut matched := false
			for bd in r.by_day {
				if bd.weekday == wd {
					matched = true
				}
			}
			if !matched {
				continue
			}
		} else {
			// no BYDAY: only the anchor weekday fires
			if weekday_of(y, m, d) != weekday_of(r.anchor.year, r.anchor.month, r.anchor.day) {
				continue
			}
		}
		if r.by_month.len > 0 && m !in r.by_month {
			continue
		}
		out << [y, m, d]
	}
	return out
}

fn recur_daily_days(r RecurRule, base TDateTime) [][]i64 {
	mut out := [][]i64{}
	if recur_passes_filters(r, base.year, base.month, base.day) {
		out << [base.year, base.month, base.day]
	}
	return out
}

// recur_advance_base steps the interval reference forward by
// freq×interval from `base` (wall-clock local).
fn recur_advance_base(r RecurRule, base TDateTime) TDateTime {
	match r.freq {
		freq_yearly {
			return TDateTime{ ...base, year: base.year + r.interval }
		}
		freq_monthly {
			total := (base.year * 12 + (base.month - 1)) + r.interval
			mut y := total / 12
			mut m := total % 12
			if m < 0 {
				m += 12
				y -= 1
			}
			m += 1
			return TDateTime{ ...base, year: y, month: m }
		}
		freq_weekly {
			dc := days_from_civil(base.year, base.month, base.day) + r.interval * 7
			y, m, d := civil_from_days(dc)
			return TDateTime{ ...base, year: y, month: m, day: d }
		}
		freq_daily {
			dc := days_from_civil(base.year, base.month, base.day) + r.interval
			y, m, d := civil_from_days(dc)
			return TDateTime{ ...base, year: y, month: m, day: d }
		}
		freq_hourly {
			ni := civil_local_to_utc(base.year, base.month, base.day, base.hour, base.minute,
				base.second, 0) + r.interval * ns_per_hour
			return dt_from_instant(ni, 0)
		}
		freq_minutely {
			ni := civil_local_to_utc(base.year, base.month, base.day, base.hour, base.minute,
				base.second, 0) + r.interval * ns_per_min
			return dt_from_instant(ni, 0)
		}
		freq_secondly {
			ni := civil_local_to_utc(base.year, base.month, base.day, base.hour, base.minute,
				base.second, 0) + r.interval * ns_per_s
			return dt_from_instant(ni, 0)
		}
		else {
			return base
		}
	}
}

// recur_fast_forward advances `base` (the interval reference) in bulk so
// that the next interval's candidates land at or just before `lo_instant`,
// without overshooting. It steps in halving jumps so it cannot skip the
// first in-window occurrence. Safe only for non-count-bounded rules.
fn recur_fast_forward(r RecurRule, base0 TDateTime, anchor_instant i64, lo_instant i64) TDateTime {
	mut base := base0
	// approximate ns per interval to size the initial jump
	per := recur_interval_ns(r)
	if per <= 0 || lo_instant <= anchor_instant {
		return base
	}
	mut jump := (lo_instant - anchor_instant) / per - 2
	for jump > 0 {
		// cx-core-code#90: advance `jump` intervals in ONE step — every
		// frequency's advance is linear in its interval, so n steps are one
		// step of n × interval. The per-step walk was O(jump) per probe: a
		// per-second cron anchored at 1970 cost ~4 s a next-occurrence, and a
		// $sched:cron timer re-arming every second never caught up (its
		// ?sleep spun at 1 ms slices for ever).
		probe := recur_advance_base(RecurRule{ ...r, interval: r.interval * jump }, base)
		probe_inst := recur_local_to_instant(r.tz, probe)
		if probe_inst < lo_instant {
			base = probe
		} else {
			jump /= 2
		}
	}
	return base
}

// recur_interval_ns is the nominal length of one freq×interval step.
fn recur_interval_ns(r RecurRule) i64 {
	base := match r.freq {
		freq_yearly { i64(365) * ns_per_day }
		freq_monthly { i64(30) * ns_per_day }
		freq_weekly { i64(7) * ns_per_day }
		freq_daily { ns_per_day }
		freq_hourly { ns_per_hour }
		freq_minutely { ns_per_min }
		freq_secondly { ns_per_s }
		else { ns_per_day }
	}
	return base * r.interval
}

// recur_expand walks the rule from the anchor and returns occurrences in
// ascending order. Stops when:
//   - `hi_instant` > 0 and a candidate's instant ≥ hi_instant (window cap), or
//   - `max_results` > 0 and that many results gathered (then keeps the cap), or
//   - the rule's own count / until bound is reached, or
//   - the per-interval budget is exhausted (sets hit_budget=true).
// Returns (results, hit_budget). hit_budget=true only for non-naturally-
// terminating (infinite, uncapped) scans — the caller maps it to CXER3325.
fn recur_expand(r RecurRule, hi_instant i64, max_results int) ([]RecurCandidate, bool, bool) {
	return recur_expand_from(r, 0, hi_instant, max_results)
}

// recur_expand_from is recur_expand with an optional `lo_instant`
// fast-forward. When lo_instant > 0 and the rule is NOT count-bounded
// (count counts from the anchor, so it must walk from there), the base is
// advanced in bulk to within one interval of lo_instant before scanning.
// This keeps cron / unbounded rules anchored at a far-past seed (e.g.
// 1970) from exhausting the per-interval budget.
fn recur_expand_from(r RecurRule, lo_instant i64, hi_instant i64, max_results int) ([]RecurCandidate, bool, bool) {
	mut out := []RecurCandidate{}
	mut base := r.anchor
	mut produced := i64(0)
	mut budget := i64(0)
	anchor_instant := recur_local_to_instant(r.tz, r.anchor)
	until_instant := if r.has_until { recur_local_to_instant(r.tz, r.until) } else { i64(0) }
	if lo_instant > 0 && !r.has_count {
		base = recur_fast_forward(r, base, anchor_instant, lo_instant)
	}
	for {
		// Stop before walking into the unrepresentable instant range: past
		// ≈2262-04 the ns conversion wraps and every comparison below is
		// garbage. Signal overflow so the caller raises CXER3304 rather than
		// returning a bogus occurrence (or silently nothing).
		if dt_instant_overflows(base) {
			return out, false, true
		}
		budget++
		if budget > recur_max_occurrences {
			return out, true, false
		}
		cands := recur_candidates_for_interval(r, base)
		mut resolved := []RecurCandidate{}
		for c in cands {
			inst := recur_local_to_instant(r.tz, c)
			resolved << RecurCandidate{ dt: c, instant: inst }
		}
		// BYSETPOS selects from the sorted candidate set of this interval
		mut selected := resolved.clone()
		if r.by_setpos.len > 0 {
			selected = []RecurCandidate{}
			for sp in r.by_setpos {
				idx := if sp < 0 { resolved.len + int(sp) } else { int(sp) - 1 }
				if idx >= 0 && idx < resolved.len {
					selected << resolved[idx]
				}
			}
			selected.sort_with_compare(fn (a &RecurCandidate, b &RecurCandidate) int {
				if a.instant < b.instant { return -1 }
				if a.instant > b.instant { return 1 }
				return 0
			})
		}
		for c in selected {
			if c.instant < anchor_instant {
				continue
			}
			if r.has_until && c.instant > until_instant {
				return out, false, false
			}
			if hi_instant > 0 && c.instant >= hi_instant {
				return out, false, false
			}
			out << c
			produced++
			if r.has_count && produced >= r.count {
				return out, false, false
			}
			if max_results > 0 && out.len >= max_results {
				return out, false, false
			}
		}
		base = recur_advance_base(r, base)
	}
	return out, false, false
}

// ── RRULE string parse / format ──────────────────────────────────────

fn recur_parse_rrule_to_element(s string, anchor cx.Node, tz string, opts cx.Node) cx.Node {
	anchor_dt := decode_datetime(anchor) or {
		return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: bad anchor')
	}
	mut body := s.trim_space()
	if body.to_upper().starts_with('RRULE:') {
		body = body[6..]
	}
	mut freq_atom := ''
	mut interval := i64(1)
	mut count := i64(0)
	mut has_count := false
	mut until := ''
	mut by_second := []i64{}
	mut by_minute := []i64{}
	mut by_hour := []i64{}
	mut by_day_items := []cx.Node{}
	mut by_monthday := []i64{}
	mut by_yearday := []i64{}
	mut by_weekno := []i64{}
	mut by_month := []i64{}
	mut by_setpos := []i64{}
	mut wkst := ''
	for part in body.split(';') {
		if part.trim_space() == '' {
			continue
		}
		kv := part.split_nth('=', 2)
		if kv.len != 2 {
			return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: ${part}')
		}
		key := kv[0].trim_space().to_upper()
		val := kv[1].trim_space()
		match key {
			'FREQ' {
				f := recur_freq_from_rrule(val.to_upper()) or {
					return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: FREQ=${val}')
				}
				freq_atom = recur_freq_to_atom(f)
			}
			'INTERVAL' {
				interval = val.i64()
				if interval < 1 {
					return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: INTERVAL')
				}
			}
			'COUNT' {
				has_count = true
				count = val.i64()
			}
			'UNTIL' {
				until = recur_rrule_until_to_iso(val) or {
					return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: UNTIL=${val}')
				}
			}
			'WKST' {
				wd := recur_weekday_from_rrule(val.to_upper()) or {
					return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: WKST=${val}')
				}
				wkst = recur_weekday_atoms[wd]
			}
			'BYSECOND' { by_second = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYSECOND') } }
			'BYMINUTE' { by_minute = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYMINUTE') } }
			'BYHOUR' { by_hour = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYHOUR') } }
			'BYMONTHDAY' { by_monthday = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYMONTHDAY') } }
			'BYYEARDAY' { by_yearday = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYYEARDAY') } }
			'BYWEEKNO' { by_weekno = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYWEEKNO') } }
			'BYMONTH' { by_month = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYMONTH') } }
			'BYSETPOS' { by_setpos = recur_csv_ints(val) or {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYSETPOS') } }
			'BYDAY' {
				by_day_items = recur_parse_rrule_byday(val) or {
					return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: BYDAY=${val}')
				}
			}
			else {
				return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: unknown ${key}')
			}
		}
	}
	if freq_atom == '' {
		return time_err('cx-err:CXER3320', 'E_TIME_RRULE_MALFORMED: missing FREQ')
	}
	// build the [recurrence] element, then validate it (reuses CXER3322/3323)
	mut attrs := [
		recur_atom_attr('freq', freq_atom),
	]
	if interval != 1 {
		attrs << time_int_attr('interval', interval)
	}
	attrs << recur_str_attr('anchor', anchor_dt.datetime_string())
	attrs << recur_str_attr('tz', tz)
	if wkst != '' {
		attrs << recur_atom_attr('wkst', wkst)
	}
	if has_count {
		attrs << time_int_attr('count', count)
	}
	if until != '' {
		attrs << recur_str_attr('until', until)
	}
	mut items := []cx.Node{}
	recur_add_int_child(mut items, 'by-second', by_second)
	recur_add_int_child(mut items, 'by-minute', by_minute)
	recur_add_int_child(mut items, 'by-hour', by_hour)
	if by_day_items.len > 0 {
		items << cx.mk_element(cx.Element{ name: 'by-day', items: by_day_items })
	}
	recur_add_int_child(mut items, 'by-month-day', by_monthday)
	recur_add_int_child(mut items, 'by-year-day', by_yearday)
	recur_add_int_child(mut items, 'by-week-no', by_weekno)
	recur_add_int_child(mut items, 'by-month', by_month)
	recur_add_int_child(mut items, 'by-set-pos', by_setpos)
	el := cx.Element{ name: 'recurrence', attrs: attrs, items: items }
	// validate (maps malformed combos to CXER3322/3323)
	recur_rule_from(cx.mk_element(el)) or {
		return recur_error_node(err.msg())
	}
	return cx.mk_element(el)
}

fn recur_rrule_until_to_iso(v string) ?string {
	// RFC 5545 UNTIL is a DATE or DATE-TIME (often basic form YYYYMMDDTHHMMSSZ)
	if v.len == 8 {
		// YYYYMMDD
		y := v[0..4].i64()
		m := v[4..6].i64()
		d := v[6..8].i64()
		if !valid_date(y, m, d) {
			return none
		}
		return TDateTime{ year: y, month: m, day: d }.date_string()
	}
	if v.len >= 15 && (v[8] == `T` || v[8] == `t`) {
		y := v[0..4].i64()
		m := v[4..6].i64()
		d := v[6..8].i64()
		h := v[9..11].i64()
		mi := v[11..13].i64()
		s := v[13..15].i64()
		if !valid_date(y, m, d) || !valid_time_of_day(h, mi, s) {
			return none
		}
		// drop trailing Z; UNTIL is interpreted wall-clock-local per our model
		return TDateTime{ year: y, month: m, day: d, hour: h, minute: mi, second: s }.datetime_string()
	}
	// extended ISO form
	if dt := parse_datetime_iso(v) {
		return TDateTime{ ...dt, offset: 0 }.datetime_string()
	}
	if dt := parse_date_iso(v) {
		return dt.date_string()
	}
	return none
}

fn recur_csv_ints(v string) ?[]i64 {
	mut out := []i64{}
	for tok in v.split(',') {
		t := tok.trim_space()
		if t == '' {
			return none
		}
		mut i := 0
		if t[0] == `+` || t[0] == `-` {
			i = 1
		}
		if i >= t.len {
			return none
		}
		for j in i .. t.len {
			if t[j] < `0` || t[j] > `9` {
				return none
			}
		}
		out << t.i64()
	}
	return out
}

fn recur_parse_rrule_byday(v string) ?[]cx.Node {
	mut out := []cx.Node{}
	for tok in v.split(',') {
		t := tok.trim_space()
		if t.len < 2 {
			return none
		}
		// optional leading ordinal (±N) then 2-letter weekday
		mut i := 0
		mut sign := i64(1)
		if t[i] == `+` {
			i++
		} else if t[i] == `-` {
			sign = -1
			i++
		}
		mut ord := i64(0)
		mut has_ord := false
		for i < t.len && t[i] >= `0` && t[i] <= `9` {
			ord = ord * 10 + i64(t[i] - `0`)
			has_ord = true
			i++
		}
		wd_str := t[i..].to_upper()
		wd := recur_weekday_from_rrule(wd_str) or { return none }
		if has_ord {
			out << cx.mk_element(cx.Element{
				name: 'nth'
				items: [
					time_int(sign * ord),
					time_atom(recur_weekday_atoms[wd]),
				]
			})
		} else {
			out << time_atom(recur_weekday_atoms[wd])
		}
	}
	return out
}

fn recur_format_rrule(r RecurRule) string {
	mut parts := ['FREQ=${recur_freq_to_rrule(r.freq)}']
	if r.interval != 1 {
		parts << 'INTERVAL=${r.interval}'
	}
	if r.has_count {
		parts << 'COUNT=${r.count}'
	}
	if r.has_until {
		u := r.until
		parts << 'UNTIL=${pad4(u.year)}${pad2(u.month)}${pad2(u.day)}T${pad2(u.hour)}${pad2(u.minute)}${pad2(u.second)}Z'
	}
	// WKST only emitted when non-default (MO)
	if r.wkst != 1 {
		parts << 'WKST=${recur_weekday_rrule[r.wkst]}'
	}
	if r.by_month.len > 0 {
		parts << 'BYMONTH=' + recur_ints_csv(r.by_month)
	}
	if r.by_weekno.len > 0 {
		parts << 'BYWEEKNO=' + recur_ints_csv(r.by_weekno)
	}
	if r.by_yearday.len > 0 {
		parts << 'BYYEARDAY=' + recur_ints_csv(r.by_yearday)
	}
	if r.by_monthday.len > 0 {
		parts << 'BYMONTHDAY=' + recur_ints_csv(r.by_monthday)
	}
	if r.by_day.len > 0 {
		mut ds := []string{}
		for bd in r.by_day {
			if bd.ord == 0 {
				ds << recur_weekday_rrule[bd.weekday]
			} else {
				ds << '${bd.ord}${recur_weekday_rrule[bd.weekday]}'
			}
		}
		parts << 'BYDAY=' + ds.join(',')
	}
	if r.by_hour.len > 0 {
		parts << 'BYHOUR=' + recur_ints_csv(r.by_hour)
	}
	if r.by_minute.len > 0 {
		parts << 'BYMINUTE=' + recur_ints_csv(r.by_minute)
	}
	if r.by_second.len > 0 {
		parts << 'BYSECOND=' + recur_ints_csv(r.by_second)
	}
	if r.by_setpos.len > 0 {
		parts << 'BYSETPOS=' + recur_ints_csv(r.by_setpos)
	}
	return parts.join(';')
}

fn recur_ints_csv(xs []i64) string {
	mut out := []string{}
	for x in xs {
		out << x.str()
	}
	return out.join(',')
}

// ── cron parse / format ──────────────────────────────────────────────
//
// 5-field: minute hour day-of-month month day-of-week
// 6-field: second minute hour day-of-month month day-of-week
// @macros: @yearly/@annually @monthly @weekly @daily/@midnight @hourly

fn recur_parse_cron_to_element(s string, tz string, opts cx.Node) cx.Node {
	body := s.trim_space()
	if body == '' {
		return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: empty')
	}
	mut fields := []string{}
	if body.starts_with('@') {
		fields = recur_cron_macro(body) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: unknown macro ${body}')
		}
	} else {
		fields = body.split(' ').filter(it != '')
	}
	mut sec_f := ''
	mut has_sec := false
	mut min_f := ''
	mut hr_f := ''
	mut dom_f := ''
	mut mon_f := ''
	mut dow_f := ''
	if fields.len == 5 {
		min_f, hr_f, dom_f, mon_f, dow_f = fields[0], fields[1], fields[2], fields[3], fields[4]
	} else if fields.len == 6 {
		has_sec = true
		sec_f, min_f, hr_f, dom_f, mon_f, dow_f = fields[0], fields[1], fields[2], fields[3], fields[4], fields[5]
	} else {
		return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: expected 5 or 6 fields, got ${fields.len}')
	}
	by_second := if has_sec {
		recur_cron_field(sec_f, 0, 59) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: second ${sec_f}')
		}
	} else {
		[]i64{}
	}
	min_star := min_f == '*'
	hour_star := hr_f == '*'
	by_minute := if min_star { []i64{} } else {
		recur_cron_field(min_f, 0, 59) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: minute ${min_f}')
		}
	}
	by_hour := if hour_star { []i64{} } else {
		recur_cron_field(hr_f, 0, 23) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: hour ${hr_f}')
		}
	}
	dom_star := dom_f == '*'
	mon_star := mon_f == '*'
	dow_star := dow_f == '*'
	by_monthday := if dom_star { []i64{} } else {
		recur_cron_field(dom_f, 1, 31) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: day-of-month ${dom_f}')
		}
	}
	by_month := if mon_star { []i64{} } else {
		recur_cron_field(mon_f, 1, 12) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: month ${mon_f}')
		}
	}
	dow_vals := if dow_star { []i64{} } else {
		recur_cron_field(dow_f, 0, 7) or {
			return time_err('cx-err:CXER3321', 'E_TIME_CRON_MALFORMED: day-of-week ${dow_f}')
		}
	}
	// cron freq: pick the finest unconstrained time grain so unconstrained
	// (`*`) minute/hour fields expand naturally; dom/mon/dow restrictions
	// ride along as BY* filters (valid under any sub-daily/daily freq). A
	// fully time-fixed cron (minute+hour given) is DAILY-grade.
	mut freq := freq_daily
	if min_star {
		freq = freq_minutely
	} else if hour_star {
		freq = freq_hourly
	}
	// build the element
	mut attrs := [recur_atom_attr('freq', recur_freq_to_atom(freq))]
	// anchor: cron has no anchor; seed at epoch midnight wall-clock so the
	// time-of-day comes entirely from BY* parts. Use a neutral 1970 anchor.
	attrs << recur_str_attr('anchor', '1970-01-01T00:00:00')
	attrs << recur_str_attr('tz', tz)
	mut items := []cx.Node{}
	recur_add_int_child(mut items, 'by-second', by_second)
	recur_add_int_child(mut items, 'by-minute', by_minute)
	recur_add_int_child(mut items, 'by-hour', by_hour)
	if dow_vals.len > 0 {
		mut day_items := []cx.Node{}
		for dv in dow_vals {
			// cron: 0 and 7 are both Sunday → civil 0
			civ := if dv == 7 { i64(0) } else { dv }
			day_items << time_atom(recur_weekday_atoms[civ])
		}
		items << cx.mk_element(cx.Element{ name: 'by-day', items: day_items })
	}
	recur_add_int_child(mut items, 'by-month-day', by_monthday)
	recur_add_int_child(mut items, 'by-month', by_month)
	el := cx.Element{ name: 'recurrence', attrs: attrs, items: items }
	recur_rule_from(cx.mk_element(el)) or {
		return recur_error_node(err.msg())
	}
	return cx.mk_element(el)
}

fn recur_cron_macro(m string) ?[]string {
	return match m {
		'@yearly', '@annually' { ['0', '0', '1', '1', '*'] }
		'@monthly' { ['0', '0', '1', '*', '*'] }
		'@weekly' { ['0', '0', '*', '*', '0'] }
		'@daily', '@midnight' { ['0', '0', '*', '*', '*'] }
		'@hourly' { ['0', '*', '*', '*', '*'] }
		else { none }
	}
}

// recur_cron_field parses a single cron field into a sorted, de-duplicated
// value list. Supports *, N, N-M ranges, */S steps, N-M/S, and comma lists.
fn recur_cron_field(f string, lo int, hi int) ?[]i64 {
	mut set := map[i64]bool{}
	for tok in f.split(',') {
		t := tok.trim_space()
		if t == '' {
			return none
		}
		mut range_part := t
		mut step := 1
		if t.contains('/') {
			sp := t.split('/')
			if sp.len != 2 {
				return none
			}
			range_part = sp[0]
			step = sp[1].int()
			if step < 1 {
				return none
			}
		}
		mut rlo := lo
		mut rhi := hi
		if range_part == '*' {
			// full range
		} else if range_part.contains('-') {
			rp := range_part.split('-')
			if rp.len != 2 {
				return none
			}
			rlo = rp[0].int()
			rhi = rp[1].int()
		} else {
			v := recur_cron_int(range_part) or { return none }
			rlo = v
			rhi = if t.contains('/') { hi } else { v }
		}
		if rlo < lo || rhi > hi || rlo > rhi {
			return none
		}
		mut v := rlo
		for v <= rhi {
			set[i64(v)] = true
			v += step
		}
	}
	mut out := set.keys()
	out.sort()
	return out
}

fn recur_cron_int(s string) ?int {
	if s == '' {
		return none
	}
	for c in s {
		if c < `0` || c > `9` {
			return none
		}
	}
	return s.int()
}

// recur_format_cron renders a cron-expressible rule. Raises CXER3324 for
// anything cron cannot express.
fn recur_format_cron(r RecurRule) cx.Node {
	if r.interval > 1 {
		return time_err('cx-err:CXER3324', 'E_TIME_CRON_INEXPRESSIBLE: interval>1')
	}
	if r.by_setpos.len > 0 {
		return time_err('cx-err:CXER3324', 'E_TIME_CRON_INEXPRESSIBLE: by-set-pos')
	}
	if r.has_count || r.has_until {
		return time_err('cx-err:CXER3324', 'E_TIME_CRON_INEXPRESSIBLE: count/until')
	}
	if r.by_yearday.len > 0 || r.by_weekno.len > 0 {
		return time_err('cx-err:CXER3324', 'E_TIME_CRON_INEXPRESSIBLE: by-year-day/by-week-no')
	}
	for bd in r.by_day {
		if bd.ord != 0 {
			return time_err('cx-err:CXER3324', 'E_TIME_CRON_INEXPRESSIBLE: ordinal by-day')
		}
	}
	// minute / hour fields. A sub-daily frequency wildcards the finer fields:
	// FREQ=HOURLY → hour `*` (fire every hour at the anchor minute); MINUTELY →
	// minute + hour `*`; SECONDLY → second + minute + hour `*`. The prior code
	// emitted the anchor's hour/minute unconditionally, silently collapsing
	// HOURLY/MINUTELY rules to a once-a-day cron (CXER §4.1 cron mapping).
	sub_minute := r.freq == freq_secondly
	sub_hour := r.freq == freq_minutely || sub_minute
	sub_day := r.freq == freq_hourly || sub_hour
	min_field := if r.by_minute.len > 0 {
		recur_ints_csv(sorted_i64(r.by_minute))
	} else if sub_hour {
		'*'
	} else {
		r.anchor.minute.str()
	}
	hr_field := if r.by_hour.len > 0 {
		recur_ints_csv(sorted_i64(r.by_hour))
	} else if sub_day {
		'*'
	} else {
		r.anchor.hour.str()
	}
	dom_field := if r.by_monthday.len > 0 { recur_ints_csv(sorted_i64(r.by_monthday)) } else { '*' }
	mon_field := if r.by_month.len > 0 { recur_ints_csv(sorted_i64(r.by_month)) } else { '*' }
	mut dow_field := '*'
	if r.by_day.len > 0 {
		mut ds := []i64{}
		for bd in r.by_day {
			ds << bd.weekday
		}
		dow_field = recur_ints_csv(sorted_i64(ds))
	}
	if r.by_second.len > 0 || sub_minute {
		sec_field := if r.by_second.len > 0 {
			recur_ints_csv(sorted_i64(r.by_second))
		} else {
			'*'
		}
		return time_str('${sec_field} ${min_field} ${hr_field} ${dom_field} ${mon_field} ${dow_field}')
	}
	return time_str('${min_field} ${hr_field} ${dom_field} ${mon_field} ${dow_field}')
}

fn sorted_i64(xs []i64) []i64 {
	mut out := xs.clone()
	out.sort()
	return out
}

// ── element-build helpers ────────────────────────────────────────────

fn recur_atom_attr(name string, v string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{ data_type: ?string('atom') })
}

fn recur_str_attr(name string, v string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(v), cx.AttributeMeta{ data_type: ?string(none) })
}

fn recur_add_int_child(mut items []cx.Node, name string, vals []i64) {
	if vals.len == 0 {
		return
	}
	mut kids := []cx.Node{}
	for v in vals {
		kids << time_int(v)
	}
	items << cx.mk_element(cx.Element{ name: name, items: kids })
}

// recur_error_node maps a "CXERxxxx|message" error string into an err node.
fn recur_error_node(m string) cx.Node {
	if idx := m.index('|') {
		ecode := m[..idx]
		msg := m[idx + 1..]
		return time_err('cx-err:${ecode}', msg)
	}
	return time_err('cx-err:CXER3322', 'E_TIME_RULE_FIELD_INVALID: ${m}')
}

// recur_validate_to_node runs the validator over a rule node, returning
// the parsed err node on fault or none on success.
fn recur_validate_node(n cx.Node) ?cx.Node {
	recur_rule_from(n) or {
		return recur_error_node(err.msg())
	}
	return none
}

// ── §3.11 business calendars — open-time arithmetic (RULED: WF-24) ────
//
// A `[business-calendar tz= [hours day= from= to=]… [holiday date=]…
// [closure from= to=]…]` is a pure VALUE, and the two functions over it —
// `add-open-duration` and `next-open-instant` — read NO clock: the instant is
// an argument, so the answer is referentially transparent and a fixture
// reproduces it byte for byte (the §3.10 discipline). `flow`'s `calendar=`
// computes its deadline instants here, once, at activation (flow.md §4.22).
//
// Model. `[hours]` rows are wall-clock LOCAL to tz= on their weekday, half-open
// [from, to), `to='24:00'` the end of the local day; a `[holiday]` closes its
// whole local day; a `[closure]` removes the half-open local interval
// [from, to). The endpoints are resolved to instants through §4.2's DST rule
// (the recurrence engine's own resolver: gap → forward, overlap → earlier),
// and open time is measured in REAL elapsed time between those instants — an
// interval spanning a spring-forward gap is an hour shorter than its labels.
//
// Refusals. The shape is closed (CXER3306); a declaration with two readings —
// overlapping closures, overlapping hours on one day, a repeated holiday — or
// none at all — no `[hours]` row, so never open — is CXER3307; a negative
// duration is CXER3308; an unknown tz is §3.8's CXER3302.

struct CalHours {
	from_s i64 // seconds after local midnight
	to_s   i64
}

struct CalClosure {
	from_i i64 // UTC instant (ns)
	to_i   i64
}

struct BizCal {
	tz       string
	rule     TzRule
	hours    [][]CalHours // by civil weekday index, 0 = Sunday
	holidays map[i64]bool // days_from_civil of each holiday
	closures []CalClosure // sorted by from_i, pairwise disjoint
}

const cal_malformed = 'CXER3306|E_TIME_CALENDAR_MALFORMED'
const cal_contradictory = 'CXER3307|E_TIME_CALENDAR_CONTRADICTORY'

// cal_ignorable reports an item a calendar or a row may carry without it
// meaning anything: a comment, or whitespace between rows.
fn cal_ignorable(it cx.Node) bool {
	if it.is_comment_node() {
		return true
	}
	return it.is_text_node() && it.text_node().value.trim_space() == ''
}

fn cal_only_attrs(el cx.Element, allowed []string, what string) ! {
	for a in el.attrs {
		if a.name !in allowed {
			return error('${cal_malformed}: ${what} carries an unknown attribute ${a.name}= (it admits ${allowed.join('=, ')}=)')
		}
	}
	for it in el.items {
		if !cal_ignorable(it) {
			return error('${cal_malformed}: ${what} carries content; it is attributes only')
		}
	}
}

// cal_time_of_day reads `HH:MM` or `HH:MM:SS` as seconds after local
// midnight; `24:00` (the end of the day) is 86400.
fn cal_time_of_day(s string) ?i64 {
	parts := s.split(':')
	if parts.len != 2 && parts.len != 3 {
		return none
	}
	mut vals := []i64{}
	for p in parts {
		if p.len != 2 {
			return none
		}
		for ch in p {
			if ch < `0` || ch > `9` {
				return none
			}
		}
		vals << p.i64()
	}
	h := vals[0]
	m := vals[1]
	sec := if vals.len == 3 { vals[2] } else { i64(0) }
	if m > 59 || sec > 59 {
		return none
	}
	if h == 24 {
		if m == 0 && sec == 0 {
			return i64(86400)
		}
		return none
	}
	if h > 23 {
		return none
	}
	return h * 3600 + m * 60 + sec
}

// cal_has_offset reports a datetime text carrying a zone designator after
// its `T` — a closure bound is wall-clock local to tz=, so one reading only.
fn cal_has_offset(s string) bool {
	t := s.index('T') or { return false }
	rest := s[t + 1..]
	return rest.contains('Z') || rest.contains('z') || rest.contains('+') || rest.contains('-')
}

fn cal_local_bound(tz string, s string, what string) !i64 {
	if cal_has_offset(s) {
		return error('${cal_malformed}: ${what} `${s}` carries an offset; a closure bound is wall-clock local to the calendar\'s tz=')
	}
	dt := parse_datetime_iso(s) or {
		parse_date_iso(s) or { return error('${cal_malformed}: ${what} `${s}` is not a local datetime') }
	}
	if dt_instant_overflows(dt) {
		return error('CXER3304|E_TIME_DURATION_OVERFLOW: ${what} `${s}` lies outside the instant range')
	}
	return recur_local_to_instant(tz, dt)
}

// cal_from validates and lifts a `[business-calendar]` value. The error
// message is `CODE|MNEMONIC: detail`, which recur_error_node renders.
fn cal_from(n cx.Node) !BizCal {
	if !n.is_element() {
		return error('${cal_malformed}: not a [business-calendar] element')
	}
	el := n.element()
	if el.name != 'business-calendar' {
		return error('${cal_malformed}: expected [business-calendar], got [${el.name}]')
	}
	for a in el.attrs {
		if a.name != 'tz' {
			return error('${cal_malformed}: [business-calendar] carries an unknown attribute ${a.name}= (it admits tz=)')
		}
	}
	tz := recur_attr_str(el, 'tz') or {
		return error('${cal_malformed}: [business-calendar] names no tz= (its hours are wall-clock local to one)')
	}
	rule := lookup_tz(tz) or { return error('CXER3302|E_TIME_UNKNOWN_TIMEZONE: ${tz}') }
	mut hours := [][]CalHours{len: 7, init: []CalHours{}}
	mut holidays := map[i64]bool{}
	mut closures := []CalClosure{}
	mut n_hours := 0
	for it in el.items {
		if cal_ignorable(it) {
			continue
		}
		if !it.is_element() {
			return error('${cal_malformed}: [business-calendar] content is [hours], [holiday] and [closure] rows only')
		}
		c := it.element()
		match c.name {
			'hours' {
				cal_only_attrs(c, ['day', 'from', 'to'], '[hours]')!
				day := recur_attr_str(c, 'day') or { return error('${cal_malformed}: [hours] names no day=') }
				wd := recur_weekday_from_atom(day.trim_left(':')) or {
					return error('${cal_malformed}: [hours] day=:${day} is not a weekday atom (:monday … :sunday)')
				}
				fs := recur_attr_str(c, 'from') or { return error('${cal_malformed}: [hours day=:${day}] names no from=') }
				ts := recur_attr_str(c, 'to') or { return error('${cal_malformed}: [hours day=:${day}] names no to=') }
				f := cal_time_of_day(fs) or {
					return error('${cal_malformed}: [hours day=:${day}] from=`${fs}` is not a local time of day (HH:MM or HH:MM:SS)')
				}
				t := cal_time_of_day(ts) or {
					return error('${cal_malformed}: [hours day=:${day}] to=`${ts}` is not a local time of day (HH:MM or HH:MM:SS, 24:00 the end of the day)')
				}
				if f >= t {
					return error('${cal_malformed}: [hours day=:${day}] from=`${fs}` is not before to=`${ts}`; an [hours] row is one span inside one local day')
				}
				hours[int(wd)] << CalHours{ from_s: f, to_s: t }
				n_hours++
			}
			'holiday' {
				cal_only_attrs(c, ['date'], '[holiday]')!
				ds := recur_attr_str(c, 'date') or { return error('${cal_malformed}: [holiday] names no date=') }
				d := parse_date_iso(ds) or { return error('${cal_malformed}: [holiday] date=`${ds}` is not a date (YYYY-MM-DD)') }
				dc := days_from_civil(d.year, d.month, d.day)
				if dc in holidays {
					return error('${cal_contradictory}: [holiday date=${ds}] is declared twice')
				}
				holidays[dc] = true
			}
			'closure' {
				cal_only_attrs(c, ['from', 'to'], '[closure]')!
				fs := recur_attr_str(c, 'from') or { return error('${cal_malformed}: [closure] names no from=') }
				ts := recur_attr_str(c, 'to') or { return error('${cal_malformed}: [closure] names no to=') }
				fi := cal_local_bound(tz, fs, '[closure] from=')!
				ti := cal_local_bound(tz, ts, '[closure] to=')!
				if fi >= ti {
					return error('${cal_malformed}: [closure from=${fs} to=${ts}] does not end after it starts')
				}
				closures << CalClosure{ from_i: fi, to_i: ti }
			}
			else {
				return error('${cal_malformed}: [business-calendar] admits [hours], [holiday] and [closure] rows, not [${c.name}]')
			}
		}
	}
	if n_hours == 0 {
		return error('${cal_contradictory}: the calendar has no [hours] row, so it is never open — no open instant and no open-time sum exists to answer')
	}
	for wd in 0 .. 7 {
		hours[wd].sort(a.from_s < b.from_s)
		for i in 1 .. hours[wd].len {
			if hours[wd][i].from_s < hours[wd][i - 1].to_s {
				return error('${cal_contradictory}: two [hours day=:${recur_weekday_atoms[wd]}] rows overlap')
			}
		}
	}
	closures.sort(a.from_i < b.from_i)
	for i in 1 .. closures.len {
		if closures[i].from_i < closures[i - 1].to_i {
			return error('${cal_contradictory}: two [closure] rows overlap; each closed instant has one declaring row')
		}
	}
	return BizCal{
		tz: tz
		rule: rule
		hours: hours
		holidays: holidays
		closures: closures
	}
}

// cal_local_instant resolves second `sec` after local midnight of civil day
// `dc` (86400 is the next midnight) to its instant under §4.2's DST rule.
fn cal_local_instant(cal BizCal, dc i64, sec i64) i64 {
	mut d := dc
	mut s := sec
	if s >= 86400 {
		d += 1
		s -= 86400
	}
	y, m, dd := civil_from_days(d)
	dt := TDateTime{
		year: y
		month: m
		day: dd
		hour: s / 3600
		minute: (s % 3600) / 60
		second: s % 60
	}
	return recur_local_to_instant(cal.tz, dt)
}

// cal_day_intervals answers the open intervals of local day `dc`, ascending,
// as half-open instant pairs with every closure subtracted.
fn cal_day_intervals(cal BizCal, dc i64) [][]i64 {
	mut out := [][]i64{}
	if dc in cal.holidays {
		return out
	}
	mut wd := (dc + 4) % 7
	if wd < 0 {
		wd += 7
	}
	for h in cal.hours[int(wd)] {
		a := cal_local_instant(cal, dc, h.from_s)
		b := cal_local_instant(cal, dc, h.to_s)
		if b <= a {
			continue
		}
		mut pieces := [[a, b]]
		for c in cal.closures {
			if c.to_i <= a || c.from_i >= b {
				continue
			}
			mut next := [][]i64{}
			for p in pieces {
				if c.to_i <= p[0] || c.from_i >= p[1] {
					next << p
					continue
				}
				if c.from_i > p[0] {
					next << [p[0], c.from_i]
				}
				if c.to_i < p[1] {
					next << [c.to_i, p[1]]
				}
			}
			pieces = next.clone()
		}
		out << pieces
	}
	return out
}

// cal_walk walks the open intervals forward from instant `t`. With `add` it
// answers the EARLIEST instant at which `dur` of open time has elapsed since
// `t` (a zero duration is `t` itself); without, the first open instant at or
// after `t`. Terminates because the calendar has an [hours] row and holidays
// and closures are finite; a walk leaving the instant range is CXER3304.
fn cal_walk(cal BizCal, t i64, dur i64, add bool) !i64 {
	if add && dur == 0 {
		return t
	}
	lt := dt_from_instant(t, tz_offset_for(cal.rule, t))
	mut dc := days_from_civil(lt.year, lt.month, lt.day) - 1
	mut remaining := dur
	for {
		if dc > max_instant_days - 2 {
			return error('CXER3304|E_TIME_DURATION_OVERFLOW: the answer lies past the representable instant range (~2262-04)')
		}
		// a local day wholly inside one closure is skipped to that closure's
		// end in one step — a year-long closure costs one iteration, not 365.
		day_start := cal_local_instant(cal, dc, 0)
		day_end := cal_local_instant(cal, dc, 86400)
		mut jumped := false
		for c in cal.closures {
			if c.from_i <= day_start && c.to_i >= day_end {
				e := dt_from_instant(c.to_i, tz_offset_for(cal.rule, c.to_i))
				ndc := days_from_civil(e.year, e.month, e.day)
				if ndc > dc {
					dc = ndc
					jumped = true
				}
				break
			}
		}
		if jumped {
			continue
		}
		for iv in cal_day_intervals(cal, dc) {
			if iv[1] <= t {
				continue
			}
			start := if iv[0] > t { iv[0] } else { t }
			if !add {
				return start
			}
			avail := iv[1] - start
			if remaining <= avail {
				return start + remaining
			}
			remaining -= avail
		}
		dc++
	}
	return error('CXER3304|E_TIME_DURATION_OVERFLOW: the walk left the instant range')
}

// cal_render answers an instant as a datetime in the calendar's own tz.
fn cal_render(cal BizCal, inst i64) cx.Node {
	return time_datetime_node(dt_from_instant(inst, tz_offset_for(cal.rule, inst)).datetime_string())
}

// cal_arg_duration reads a duration argument: int nanoseconds, or a duration
// scalar's text (`4h`, `PT1H30M` — a literal, or what the §3.5 constructors
// answer since TDUR-1).
fn cal_arg_duration(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind {
				return v.int_value()
			}
			.string_kind {
				s := v.string_value()
				if iv := decimal_int_str(s) {
					return iv
				}
				if d := parse_duration_str(s) {
					return d
				}
			}
			else {}
		}
	}
	note_operand_fault('time', 'time-', 'duration', n)
	return none
}

// ── dispatch table ───────────────────────────────────────────────────

// time_pure_stdlib_builtin dispatches the CLOCK-FREE half of cx-stdlib/time
// (RULED: TIMEP-1, #1586): every primitive except the six wall-clock reads
// (`time_clock_prims`, effect_alignment.v), which live in the `time` pack
// file stdlib_time_clock_notd_cx_no_pack_time.v. This file carries no pack
// gate, so the half is composed into every profile that evaluates — embed,
// cli and platform — and a pure consumer (connector's `validate` reading a
// quoted duration, sync's cursor arithmetic) answers the same at each.
fn time_pure_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// a clock read is the time-clock arm's, asked after this one in the
	// chain: not one of the ~90 names below (cx-core-code#471)
	if name in time_clock_prims {
		return none
	}
	// cx-core-code#183 #192: an instant refines datetime (time.md §2) — the
	// int nanoseconds from-unix, instant-now and parse-instant answer — so a
	// verb that reads a datetime reads an instant as that UTC datetime
	islots := time_instant_slots(name)
	if islots.len > 0 {
		mut conv := false
		for i in islots {
			if i < args.len && args[i].is_scalar_node() && args[i].scalar_value().is_int() {
				conv = true
			}
		}
		if conv {
			mut a2 := args.clone()
			for i in islots {
				if i < a2.len && a2[i].is_scalar_node() && a2[i].scalar_value().is_int() {
					a2[i] = time_datetime_node(dt_from_instant(a2[i].scalar_value().int_value(),
						0).datetime_string())
				}
			}
			return time_pure_dispatch(name, a2)
		}
	}
	return time_pure_dispatch(name, args)
}

// time_instant_slots: the argument positions where a time verb reads a
// datetime (stdlib/time.cx's `::datetime` and datetime-or-date `::any`
// slots), so an instant there is read as its UTC datetime (cx-core-code#183
// #192). The verbs that already take an instant as an int — add, subtract,
// diff, is-before / is-after / is-same — keep their own reading.
// (the answers are consts: a `[0]` written in the arm made an array a call —
// every format-rfc3339 one, cx-core-code#471)
const time_islots_first = [0]
const time_islots_two = [0, 1]
const time_islots_none = []int{}

fn time_instant_slots(name string) []int {
	return match name {
		'time-year', 'time-month', 'time-day', 'time-hour', 'time-minute', 'time-second',
		'time-nanosecond', 'time-weekday', 'time-day-of-year', 'time-week-of-year',
		'time-timezone-offset', 'time-to-unix', 'time-to-unix-ms', 'time-to-unix-ns',
		'time-time-of', 'time-add-days', 'time-add-months', 'time-add-months-strict',
		'time-add-years', 'time-add-hours', 'time-add-minutes', 'time-add-seconds',
		'time-format-iso8601', 'time-format-rfc3339', 'time-format-rfc2822',
		'time-format-with-format', 'time-to-timezone', 'time-to-utc' {
			time_islots_first
		}
		'time-format-relative', 'time-is-same-day' {
			time_islots_two
		}
		else {
			time_islots_none
		}
	}
}

fn time_pure_dispatch(name string, args []cx.Node) ?cx.Node {
	match name {
		'time-now-mock' {
			s := time_arg_str(args[0]) or { return none }
			return time_datetime_node(s)
		}
		'time-today-mock' {
			s := time_arg_str(args[0]) or { return none }
			return time_date_node(s)
		}
		'time-instant-now-mock' {
			i := time_arg_int(args[0]) or { return none }
			return time_int(i)
		}
		'time-mock-advance' {
			return time_null()
		}
		'time-mock-set' {
			return time_null()
		}
		'time-date' {
			y := time_arg_int(args[0]) or { return none }
			m := time_arg_int(args[1]) or { return none }
			d := time_arg_int(args[2]) or { return none }
			if !valid_date(y, m, d) {
				return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT: ${y}-${m}-${d}')
			}
			return time_date_node(TDateTime{ year: y, month: m, day: d }.date_string())
		}
		'time-datetime' {
			y := time_arg_int(args[0]) or { return none }
			m := time_arg_int(args[1]) or { return none }
			d := time_arg_int(args[2]) or { return none }
			h := time_arg_int(args[3]) or { return none }
			mi := time_arg_int(args[4]) or { return none }
			s := time_arg_int(args[5]) or { return none }
			if !valid_date(y, m, d) || !valid_time_of_day(h, mi, s) {
				return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT')
			}
			return time_datetime_node(TDateTime{ year: y, month: m, day: d, hour: h,
				minute: mi, second: s, offset: 0 }.datetime_string())
		}
		'time-datetime-with-tz' {
			y := time_arg_int(args[0]) or { return none }
			m := time_arg_int(args[1]) or { return none }
			d := time_arg_int(args[2]) or { return none }
			h := time_arg_int(args[3]) or { return none }
			mi := time_arg_int(args[4]) or { return none }
			s := time_arg_int(args[5]) or { return none }
			tz := time_arg_str(args[6]) or { return none }
			if !valid_date(y, m, d) || !valid_time_of_day(h, mi, s) {
				return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT')
			}
			rule := lookup_tz(tz) or {
				return time_err('cx-err:CXER3302', 'E_TIME_UNKNOWN_TIMEZONE: ${tz}')
			}
			mut guess := civil_local_to_utc(y, m, d, h, mi, s, rule.std_offset)
			off := tz_offset_for(rule, guess)
			guess = civil_local_to_utc(y, m, d, h, mi, s, off)
			off2 := tz_offset_for(rule, guess)
			return time_datetime_node(TDateTime{ year: y, month: m, day: d, hour: h,
				minute: mi, second: s, offset: off2 }.datetime_string())
		}
		'time-from-unix' {
			secs := time_arg_int(args[0]) or { return none }
			return time_int(secs * ns_per_s)
		}
		'time-from-unix-ms' {
			ms := time_arg_int(args[0]) or { return none }
			return time_int(ms * ns_per_ms)
		}
		'time-from-unix-ns' {
			ns := time_arg_int(args[0]) or { return none }
			return time_int(ns)
		}
		'time-epoch' {
			return time_int(0)
		}
		'time-year' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			return time_int(dt.year)
		}
		'time-month' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			return time_int(dt.month)
		}
		'time-day' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			return time_int(dt.day)
		}
		// cx-private#1876: each clock part reads a time of day as it reads a
		// datetime's clock (time.md §3.3).
		'time-hour' {
			if t := tod_ns_of(args[0]) {
				return time_int(t / 3_600_000_000_000)
			}
			dt := decode_datetime(args[0]) or { return none }
			return time_int(dt.hour)
		}
		'time-minute' {
			if t := tod_ns_of(args[0]) {
				return time_int((t / 60_000_000_000) % 60)
			}
			dt := decode_datetime(args[0]) or { return none }
			return time_int(dt.minute)
		}
		'time-second' {
			if t := tod_ns_of(args[0]) {
				return time_int((t / 1_000_000_000) % 60)
			}
			dt := decode_datetime(args[0]) or { return none }
			return time_int(dt.second)
		}
		'time-nanosecond' {
			if t := tod_ns_of(args[0]) {
				return time_int(t % 1_000_000_000)
			}
			dt := decode_datetime(args[0]) or { return none }
			return time_int(dt.nanos)
		}
		// cx-private#1876: the time-of-day kind's constructor, extractor and
		// parser (time.md §3.2, §3.3, §3.6).
		'time-time' {
			h := time_arg_int(args[0]) or { return none }
			mi := time_arg_int(args[1]) or { return none }
			s := time_arg_int(args[2]) or { return none }
			if !valid_time_of_day(h, mi, s) {
				return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT: ${h}:${mi}:${s} — a time of day is 00-23:00-59:00-59')
			}
			return tod_node_of_ns(h * 3_600_000_000_000 + mi * 60_000_000_000 + s * 1_000_000_000)
		}
		'time-time-of' {
			if _ := tod_ns_of(args[0]) {
				return args[0]
			}
			dt := decode_datetime(args[0]) or { return none }
			return tod_node_of_ns(dt.hour * 3_600_000_000_000 + dt.minute * 60_000_000_000 +
				dt.second * 1_000_000_000 + dt.nanos)
		}
		'time-parse-time' {
			s := time_arg_str(args[0]) or { return none }
			if !cx.is_time(s) {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s} — a time of day is `HH:MM:SS[.fff]` (ISO 8601 extended, 00-23:00-59:00-59)')
			}
			return time_tod_node(cx.canonical_time_text(s))
		}
		'time-weekday' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			wd := weekday_of(dt.year, dt.month, dt.day)
			return time_atom(weekday_atoms[int(wd)])
		}
		'time-day-of-year' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			doy := days_from_civil(dt.year, dt.month, dt.day) - days_from_civil(dt.year, 1, 1) + 1
			return time_int(doy)
		}
		'time-week-of-year' {
			dt := decode_date_or_datetime(args[0]) or { return none }
			return time_int(iso_week_of_year(dt.year, dt.month, dt.day))
		}
		'time-timezone-offset' {
			dt := decode_datetime(args[0]) or { return none }
			return time_int(dt.offset)
		}
		// cx-private#1875 §17: seconds and milliseconds are exact over the whole
		// datetime range (±9999 years) — they went through i64 nanoseconds and
		// wrapped outside about 1678-2262; the nanosecond count is defined only
		// inside the instant range and refuses outside it (CXER3304). Each
		// truncates toward zero, as before.
		'time-to-unix' {
			dt := decode_datetime(args[0]) or { return none }
			secs := dt.instant_s()
			return time_int(if secs < 0 && dt.nanos > 0 { secs + 1 } else { secs })
		}
		'time-to-unix-ms' {
			dt := decode_datetime(args[0]) or { return none }
			secs := dt.instant_s()
			ms := secs * 1000 + dt.nanos / ns_per_ms
			return time_int(if secs < 0 && dt.nanos % ns_per_ms != 0 { ms + 1 } else { ms })
		}
		'time-to-unix-ns' {
			dt := decode_datetime(args[0]) or { return none }
			whole := time_i64_mul_checked(dt.instant_s(), ns_per_s) or {
				return time_err('cx-err:CXER3304', time_range_msg)
			}
			return time_int(time_ns_add_checked(whole, dt.nanos) or {
				return time_err('cx-err:CXER3304', time_range_msg)
			})
		}
		'time-add' {
			return time_add_duration(args[0], args[1], 1)
		}
		'time-subtract' {
			return time_add_duration(args[0], args[1], -1)
		}
		'time-diff' {
			// cx-private#1876: two times of day differ by the signed duration
			// between their clocks on one day (no wrap); a time against a
			// date or datetime names no instant and refuses.
			if ta := tod_ns_of(args[0]) {
				tb := tod_ns_of(args[1]) or { return time_tod_mixed('diff') }
				return time_duration(ta - tb)
			} else if _ := tod_ns_of(args[1]) {
				return time_tod_mixed('diff')
			}
			a := decode_any_instant(args[0]) or { return none }
			b := decode_any_instant(args[1]) or { return none }
			return time_duration(time_i64_sub_checked(a, b) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-add-days' {
			dt := decode_date(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			days := time_ns_add_checked(days_from_civil(dt.year, dt.month, dt.day), n) or {
				return time_err('cx-err:CXER3300', time_year_msg)
			}
			y, m, d := civil_from_days(days)
			if !time_year_in_range(y) {
				return time_err('cx-err:CXER3300', time_year_msg)
			}
			// a datetime keeps its time of day and offset (time.md §2.1;
			// GAPS-1, cx-private#1809 §22).
			if time_subject_is_datetime(args[0]) {
				return time_datetime_node(TDateTime{ ...dt, year: y, month: m, day: d }.iso_string())
			}
			return time_date_node(TDateTime{ year: y, month: m, day: d }.date_string())
		}
		'time-add-months' {
			dt := decode_date(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			return add_months_clamp(dt, n, false, time_subject_is_datetime(args[0]))
		}
		'time-add-months-strict' {
			dt := decode_date(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			return add_months_clamp(dt, n, true, time_subject_is_datetime(args[0]))
		}
		'time-add-years' {
			dt := decode_date(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			return add_months_clamp(dt, n * 12, false, time_subject_is_datetime(args[0]))
		}
		'time-add-hours' {
			dt := decode_datetime(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			delta := time_ns_mul_checked(n, ns_per_hour) or { return time_err('cx-err:CXER3304', time_range_msg) }
			res := time_shift_dt(dt, delta, dt.offset) or { return time_err('cx-err:CXER3304', time_range_msg) }
			return time_datetime_node(TDateTime{ ...res, zoneless: dt.zoneless }.iso_string())
		}
		'time-add-minutes' {
			dt := decode_datetime(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			delta := time_ns_mul_checked(n, ns_per_min) or { return time_err('cx-err:CXER3304', time_range_msg) }
			res := time_shift_dt(dt, delta, dt.offset) or { return time_err('cx-err:CXER3304', time_range_msg) }
			return time_datetime_node(TDateTime{ ...res, zoneless: dt.zoneless }.iso_string())
		}
		'time-add-seconds' {
			dt := decode_datetime(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			delta := time_ns_mul_checked(n, ns_per_s) or { return time_err('cx-err:CXER3304', time_range_msg) }
			res := time_shift_dt(dt, delta, dt.offset) or { return time_err('cx-err:CXER3304', time_range_msg) }
			return time_datetime_node(TDateTime{ ...res, zoneless: dt.zoneless }.iso_string())
		}
		'time-duration-ms' {
			v := time_arg_int(args[0]) or { return none }
			return time_duration(time_ns_mul_checked(v, ns_per_ms) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-s' {
			v := time_arg_int(args[0]) or { return none }
			return time_duration(time_ns_mul_checked(v, ns_per_s) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-m' {
			v := time_arg_int(args[0]) or { return none }
			return time_duration(time_ns_mul_checked(v, ns_per_min) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-h' {
			v := time_arg_int(args[0]) or { return none }
			return time_duration(time_ns_mul_checked(v, ns_per_hour) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-d' {
			v := time_arg_int(args[0]) or { return none }
			return time_duration(time_ns_mul_checked(v, ns_per_day) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-parts' {
			ns := time_arg_duration(args[0]) or { return none }
			return duration_parts_element(ns)
		}
		'time-duration-total-ms' {
			ns := time_arg_duration(args[0]) or { return none }
			return time_int(ns / ns_per_ms)
		}
		'time-duration-total-s' {
			ns := time_arg_duration(args[0]) or { return none }
			return time_int(ns / ns_per_s)
		}
		'time-duration-total-h' {
			ns := time_arg_duration(args[0]) or { return none }
			return time_float(f64(ns) / f64(ns_per_hour))
		}
		'time-duration-add' {
			a := time_arg_duration(args[0]) or { return none }
			b := time_arg_duration(args[1]) or { return none }
			return time_duration(time_ns_add_checked(a, b) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-sub' {
			a := time_arg_duration(args[0]) or { return none }
			b := time_arg_duration(args[1]) or { return none }
			return time_duration(time_i64_sub_checked(a, b) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-mul' {
			a := time_arg_duration(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			return time_duration(time_i64_mul_checked(a, n) or { return time_err('cx-err:CXER3304', time_range_msg) })
		}
		'time-duration-div' {
			a := time_arg_duration(args[0]) or { return none }
			n := time_arg_int(args[1]) or { return none }
			if n == 0 {
				// time.md §5's own row (RULED: DIVZ-1, cx-core-code#45).
				return time_err('cx-err:CXER3305', 'E_TIME_DURATION_DIV_ZERO: duration-div by zero (time.md §5)')
			}
			if a == min_i64 && n == -1 {
				return time_err('cx-err:CXER3304', time_range_msg)
			}
			return time_duration(a / n)
		}
		'time-parse-date' {
			s := time_arg_str(args[0]) or { return none }
			if !time_strict_date_ok(s) {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			dt := parse_date_iso(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_date_node(dt.date_string())
		}
		'time-parse-datetime' {
			// a date-only ISO 8601 string reads as its ZONELESS midnight — no
			// zone written, no zone read, as a zoneless datetime stays
			// zoneless (time.md §3.6; RULED: STREAM-1, cx-private#1843 §20;
			// Python's fromisoformat('2011-04-25') is a naive midnight).
			s := time_arg_str(args[0]) or { return none }
			// a zoneless input stays zoneless (time.md §2.2; GAPS-1, §23).
			iso := time_parse_datetime_text(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_datetime_node(iso)
		}
		'time-parse-instant' {
			s := time_arg_str(args[0]) or { return none }
			dt := parse_datetime_or_date_iso(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_int(dt.instant_ns())
		}
		'time-parse-duration' {
			s := time_arg_str(args[0]) or { return none }
			if e := time_strict_duration_refusal(s) {
				return time_err('cx-err:CXER3301', e)
			}
			ns := parse_duration_str(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_duration(ns)
		}
		'time-parse-rfc3339' {
			s := time_arg_str(args[0]) or { return none }
			if !time_rfc3339_strict_ok(s) {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s} (RFC 3339 §5.6 date-time)')
			}
			dt := parse_datetime_iso(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_datetime_node(dt.datetime_string())
		}
		'time-parse-rfc2822' {
			s := time_arg_str(args[0]) or { return none }
			dt := parse_rfc2822_str(s) or {
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_datetime_node(dt.datetime_string())
		}
		'time-parse-with-format' {
			s := time_arg_str(args[0]) or { return none }
			fmtp := time_arg_str(args[1]) or { return none }
			res := parse_ldml(s, fmtp) or {
				if err.msg() == 'unknown-token' {
					return time_err('cx-err:CXER3303', 'E_TIME_FORMAT_TOKEN_UNKNOWN: ${fmtp}')
				}
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_datetime_node(res.datetime_string())
		}
		'time-parse-strftime' {
			s := time_arg_str(args[0]) or { return none }
			fmtp := time_arg_str(args[1]) or { return none }
			res := parse_strftime(s, fmtp) or {
				if err.msg() == 'unknown-token' {
					return time_err('cx-err:CXER3303', 'E_TIME_FORMAT_TOKEN_UNKNOWN: ${fmtp}')
				}
				return time_err('cx-err:CXER3301', 'E_TIME_PARSE_MALFORMED: ${s}')
			}
			return time_datetime_node(res.datetime_string())
		}
		'time-format-iso8601' {
			if t := tod_ns_of(args[0]) {
				return time_str(cx.time_image_from_nanos(u64(t)) or { return none })
			}
			dt := decode_date_or_datetime(args[0]) or { return none }
			dtype := time_arg_type(args[0]) or { return none }
			if dtype == cx.ScalarType.date_type {
				return time_str(dt.date_string())
			}
			// a zoneless datetime writes no zone (time.md §2.2; GAPS-1, §23).
			return time_str(dt.iso_string())
		}
		'time-format-rfc3339' {
			dt := decode_datetime(args[0]) or { return none }
			return time_str(dt.datetime_string())
		}
		'time-format-rfc2822' {
			dt := decode_datetime(args[0]) or { return none }
			return time_str(format_rfc2822(dt))
		}
		'time-format-with-format' {
			if t := tod_ns_of(args[0]) {
				// cx-private#1876: a time of day renders the clock symbols
				// (H h m s S a); a date or zone symbol names a field a time
				// does not have and refuses.
				fmtp := time_arg_str(args[1]) or { return none }
				if bad := ldml_date_or_zone_symbol(fmtp) {
					return time_err('cx-err:CXER3303', 'E_TIME_FORMAT_TOKEN_UNKNOWN: `${bad}` names a date or zone field — a time of day has only the clock symbols H h m s S a')
				}
				tdt := TDateTime{ year: 1970, month: 1, day: 1, hour: t / 3_600_000_000_000,
					minute: (t / 60_000_000_000) % 60, second: (t / 1_000_000_000) % 60,
					nanos: t % 1_000_000_000, zoneless: true }
				out := format_ldml(tdt, fmtp) or {
					return time_err('cx-err:CXER3303', 'E_TIME_FORMAT_TOKEN_UNKNOWN: ${fmtp}')
				}
				return time_str(out)
			}
			dt := decode_date_or_datetime(args[0]) or { return none }
			fmtp := time_arg_str(args[1]) or { return none }
			out := format_ldml(dt, fmtp) or {
				return time_err('cx-err:CXER3303', 'E_TIME_FORMAT_TOKEN_UNKNOWN: ${fmtp}')
			}
			return time_str(out)
		}
		'time-format-duration' {
			ns := time_arg_duration(args[0]) or { return none }
			return time_str(format_duration_canonical(ns))
		}
		'time-format-relative' {
			dt := decode_datetime(args[0]) or { return none }
			now_dt := decode_datetime(args[1]) or { return none }
			return time_str(format_relative(dt.instant_ns(), now_dt.instant_ns()))
		}
		'time-timezone' {
			nm := time_arg_str(args[0]) or { return none }
			rule := lookup_tz(nm) or {
				return time_err('cx-err:CXER3302', 'E_TIME_UNKNOWN_TIMEZONE: ${nm}')
			}
			return timezone_element(rule)
		}
		'time-to-timezone' {
			dt := decode_datetime(args[0]) or { return none }
			tz := time_arg_str(args[1]) or { return none }
			rule := lookup_tz(tz) or {
				return time_err('cx-err:CXER3302', 'E_TIME_UNKNOWN_TIMEZONE: ${tz}')
			}
			instant := dt.instant_ns()
			off := tz_offset_for(rule, instant)
			return time_datetime_node(dt_from_instant(instant, off).datetime_string())
		}
		'time-to-utc' {
			dt := decode_datetime(args[0]) or { return none }
			// exact over the whole datetime range (cx-private#1875 §17)
			return time_datetime_node(dt_from_instant_s(dt.instant_s(), dt.nanos, 0).datetime_string())
		}
		'time-list-timezones' {
			// the zoneinfo database's zones when one is readable, else the
			// bundled snapshot's (cx-core-code#129, #243)
			names := tzif_list()
			if names.len > 0 {
				mut zitems := []cx.Node{cap: names.len}
				for nm in names {
					zitems << time_str(nm)
				}
				return time_seq(zitems)
			}
			mut items := []cx.Node{cap: tz_rules.len}
			for r in tz_rules {
				items << time_str(r.name)
			}
			return time_seq(items)
		}
		'time-is-leap-year' {
			y := time_arg_int(args[0]) or { return none }
			return time_bool(time_is_leap(y))
		}
		'time-is-before', 'time-is-after', 'time-is-same' {
			// cx-private#1876: two times of day order by their clocks; a time
			// against a date or datetime names no instant and refuses.
			mut a := i64(0)
			mut b := i64(0)
			if ta := tod_ns_of(args[0]) {
				a = ta
				b = tod_ns_of(args[1]) or { return time_tod_mixed(name[5..]) }
			} else if _ := tod_ns_of(args[1]) {
				return time_tod_mixed(name[5..])
			} else {
				a = decode_any_instant(args[0]) or { return none }
				b = decode_any_instant(args[1]) or { return none }
			}
			return time_bool(match name {
				'time-is-before' { a < b }
				'time-is-after' { a > b }
				else { a == b }
			})
		}
		'time-is-same-day' {
			a := decode_datetime(args[0]) or { return none }
			b := decode_datetime(args[1]) or { return none }
			return time_bool(a.year == b.year && a.month == b.month && a.day == b.day)
		}
		'time-days-in-month' {
			y := time_arg_int(args[0]) or { return none }
			m := time_arg_int(args[1]) or { return none }
			if m < 1 || m > 12 {
				return time_err('cx-err:CXER3300', 'E_TIME_INVALID_COMPONENT: month ${m}')
			}
			return time_int(time_days_in_month(y, m))
		}
		// ── §3.10 recurrence ──────────────────────────────────────────
		'time-recurrence' {
			// only a `{…}` map is read (time_opts), so only a `{…}` map is checked
			if args.len > 3 && args[3].is_map_node() {
				if e := opts_refuse_unknown('[\$time:recurrence]', 'cx-err:CXER0100',
					args[3], time_recurrence_opt_keys)
				{
					return e
				}
			}
			return time_recurrence_build(args)
		}
		'time-validate-rule' {
			if e := recur_validate_node(args[0]) {
				return e
			}
			return args[0]
		}
		'time-is-valid-rule' {
			if _ := recur_validate_node(args[0]) {
				return time_bool(false)
			}
			return time_bool(true)
		}
		'time-parse-rrule' {
			s := time_arg_str(args[0]) or { return none }
			tz := time_arg_str(args[2]) or { return none }
			if args.len > 3 && args[3].is_map_node() {
				if e := opts_refuse_unknown('[\$time:parse-rrule]', 'cx-err:CXER0100',
					args[3], []string{})
				{
					return e
				}
			}
			return recur_parse_rrule_to_element(s, args[1], tz, args[3])
		}
		'time-format-rrule' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			return time_str(recur_format_rrule(rule))
		}
		'time-parse-cron' {
			s := time_arg_str(args[0]) or { return none }
			tz := time_arg_str(args[1]) or { return none }
			if args.len > 2 && args[2].is_map_node() {
				if e := opts_refuse_unknown('[\$time:parse-cron]', 'cx-err:CXER0100',
					args[2], []string{})
				{
					return e
				}
			}
			return recur_parse_cron_to_element(s, tz, args[2])
		}
		'time-format-cron' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			return recur_format_cron(rule)
		}
		'time-next-occurrence' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			after := decode_datetime(args[1]) or { return none }
			after_instant := recur_local_to_instant(rule.tz, after)
			// fast-forward to just before `after`, then take the first
			// candidate strictly greater. The cap bounds the scan; the
			// fast-forward lands within ~2 intervals of `after`, so the
			// first `> after` is well inside it.
			results, hit_budget, overflowed := recur_expand_from(rule, after_instant, 0, 10000)
			for c in results {
				if c.instant > after_instant {
					return time_datetime_node(recur_render_local(rule.tz, c.dt))
				}
			}
			if overflowed {
				return time_err('cx-err:CXER3304', 'E_TIME_DURATION_OVERFLOW: next occurrence exceeds the representable instant range (~2262-04)')
			}
			if hit_budget && !rule.is_finite() {
				return time_err('cx-err:CXER3325', 'E_TIME_OCCURRENCE_LIMIT: search budget exceeded')
			}
			// past a bounded rule's last → absence
			return cx.mk_element(cx.Element{})
		}
		'time-occurrences-in' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			from_dt := decode_datetime(args[1]) or { return none }
			to_dt := decode_datetime(args[2]) or { return none }
			from_instant := recur_local_to_instant(rule.tz, from_dt)
			to_instant := recur_local_to_instant(rule.tz, to_dt)
			results, hit_budget, overflowed := recur_expand_from(rule, from_instant, to_instant, 0)
			if overflowed {
				return time_err('cx-err:CXER3304', 'E_TIME_DURATION_OVERFLOW: window exceeds the representable instant range (~2262-04)')
			}
			if hit_budget && !rule.is_finite() {
				return time_err('cx-err:CXER3325', 'E_TIME_OCCURRENCE_LIMIT: search budget exceeded')
			}
			mut items := []cx.Node{}
			for c in results {
				if c.instant >= from_instant {
					items << time_datetime_node(recur_render_local(rule.tz, c.dt))
				}
			}
			return time_seq(items)
		}
		'time-nth-occurrence' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			n := time_arg_int(args[1]) or { return none }
			if n < 1 {
				return time_err('cx-err:CXER3326', 'E_TIME_OCCURRENCE_INDEX: n must be >= 1')
			}
			results, hit_budget, overflowed := recur_expand(rule, 0, int(n))
			if i64(results.len) >= n {
				return time_datetime_node(recur_render_local(rule.tz, results[n - 1].dt))
			}
			if overflowed {
				return time_err('cx-err:CXER3304', 'E_TIME_DURATION_OVERFLOW: nth occurrence exceeds the representable instant range (~2262-04)')
			}
			if hit_budget && !rule.is_finite() {
				return time_err('cx-err:CXER3325', 'E_TIME_OCCURRENCE_LIMIT: search budget exceeded')
			}
			// beyond a bounded last → absence
			return cx.mk_element(cx.Element{})
		}
		'time-rule-freq' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			return time_atom(recur_freq_to_atom(rule.freq))
		}
		'time-rule-bound' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			if rule.has_count {
				return cx.mk_element(cx.Element{ name: 'count', items: [time_int(rule.count)] })
			}
			if rule.has_until {
				return cx.mk_element(cx.Element{
					name: 'until'
					items: [time_datetime_node(recur_render_local(rule.tz, rule.until))]
				})
			}
			return cx.mk_element(cx.Element{})
		}
		'time-rule-is-finite' {
			rule := recur_rule_from(args[0]) or { return recur_error_node(err.msg()) }
			return time_bool(rule.is_finite())
		}
		// ── §3.11 business calendars ─────────────────────────────────
		'time-add-open-duration' {
			cal := cal_from(args[0]) or { return recur_error_node(err.msg()) }
			t := decode_datetime(args[1]) or { return none }
			d := cal_arg_duration(args[2]) or { return none }
			if d < 0 {
				return time_err('cx-err:CXER3308', 'E_TIME_CALENDAR_DURATION_NEGATIVE: an open-time duration counts forward; ${format_duration_canonical(d)} is negative')
			}
			if dt_instant_overflows(t) {
				return time_err('cx-err:CXER3304', time_range_msg)
			}
			at := cal_walk(cal, t.instant_ns(), d, true) or { return recur_error_node(err.msg()) }
			return cal_render(cal, at)
		}
		'time-next-open-instant' {
			cal := cal_from(args[0]) or { return recur_error_node(err.msg()) }
			t := decode_datetime(args[1]) or { return none }
			if dt_instant_overflows(t) {
				return time_err('cx-err:CXER3304', time_range_msg)
			}
			at := cal_walk(cal, t.instant_ns(), 0, false) or { return recur_error_node(err.msg()) }
			return cal_render(cal, at)
		}
		else {
			return none
		}
	}
}

// ── recurrence constructor ───────────────────────────────────────────

// time_recurrence_opt_keys is the closed key set of `recurrence`'s opts map —
// the `[recurrence]` fields of time.md §3.10 a caller supplies (freq, anchor
// and tz are positional). parse-rrule and parse-cron take an opts map that no
// key is defined for: every key is refused there (README §4.1,
// cx-private#1812, case time-198; RULED: GAPS-1).
const time_recurrence_opt_keys = ['interval', 'wkst', 'count', 'until', 'by-second', 'by-minute',
	'by-hour', 'by-day', 'by-month-day', 'by-year-day', 'by-week-no', 'by-month', 'by-set-pos']

// time_opts lifts a map node into a V map (mirrors crypto_opts).
fn time_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if !e.is_decl() {
			m[e.key_str()] = e.value
		}
	}
	return m
}

fn time_opt_int(m map[string]cx.Node, key string) ?i64 {
	n := m[key] or { return none }
	return time_arg_int(n)
}

fn time_opt_str(m map[string]cx.Node, key string) ?string {
	n := m[key] or { return none }
	return time_arg_str(n)
}

fn time_opt_atom(m map[string]cx.Node, key string) ?string {
	n := m[key] or { return none }
	return recur_atom_of(n)
}

// time_opt_int_list reads a list-valued option (sequence / array) into []i64.
fn time_opt_int_list(m map[string]cx.Node, key string) ?[]i64 {
	n := arr_marker_view(m[key] or { return none }) // cx-examples#249
	mut out := []i64{}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		for it in n_seq.items {
			if v := time_arg_int(it) {
				out << v
			}
		}
		return out
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '__cx_arr__' || n_el.name == '__cx_seq__' || n_el.name == '' {
			for it in n_el.items {
				if v := time_arg_int(it) {
					out << v
				}
			}
			return out
		}
	}
	if v := time_arg_int(n) {
		out << v
	}
	return out
}

// time_recurrence_build implements `[?def recurrence ($freq $anchor $tz $opts) …]`.
// The opts map carries interval/wkst/count/until and the BY* parts (as int
// lists; by-day accepts a sequence of weekday atoms / [nth …] elements).
fn time_recurrence_build(args []cx.Node) cx.Node {
	freq_atom := recur_atom_of(args[0]) or {
		return time_err('cx-err:CXER3322', 'E_TIME_RULE_FIELD_INVALID: freq must be an atom')
	}
	anchor := decode_datetime(args[1]) or {
		return time_err('cx-err:CXER3322', 'E_TIME_RULE_FIELD_INVALID: bad anchor')
	}
	tz := time_arg_str(args[2]) or { 'UTC' }
	opts := if args.len > 3 { time_opts(args[3]) } else { map[string]cx.Node{} }
	mut attrs := [recur_atom_attr('freq', freq_atom)]
	if iv := time_opt_int(opts, 'interval') {
		attrs << time_int_attr('interval', iv)
	}
	attrs << recur_str_attr('anchor', anchor.datetime_string())
	attrs << recur_str_attr('tz', tz)
	if w := time_opt_atom(opts, 'wkst') {
		attrs << recur_atom_attr('wkst', w)
	}
	if c := time_opt_int(opts, 'count') {
		attrs << time_int_attr('count', c)
	}
	if u := time_opt_str(opts, 'until') {
		attrs << recur_str_attr('until', u)
	}
	mut items := []cx.Node{}
	if v := time_opt_int_list(opts, 'by-second') {
		recur_add_int_child(mut items, 'by-second', v)
	}
	if v := time_opt_int_list(opts, 'by-minute') {
		recur_add_int_child(mut items, 'by-minute', v)
	}
	if v := time_opt_int_list(opts, 'by-hour') {
		recur_add_int_child(mut items, 'by-hour', v)
	}
	if bd := opts['by-day'] {
		day_items := recur_byday_from_opt(bd)
		if day_items.len > 0 {
			items << cx.mk_element(cx.Element{ name: 'by-day', items: day_items })
		}
	}
	if v := time_opt_int_list(opts, 'by-month-day') {
		recur_add_int_child(mut items, 'by-month-day', v)
	}
	if v := time_opt_int_list(opts, 'by-year-day') {
		recur_add_int_child(mut items, 'by-year-day', v)
	}
	if v := time_opt_int_list(opts, 'by-week-no') {
		recur_add_int_child(mut items, 'by-week-no', v)
	}
	if v := time_opt_int_list(opts, 'by-month') {
		recur_add_int_child(mut items, 'by-month', v)
	}
	if v := time_opt_int_list(opts, 'by-set-pos') {
		recur_add_int_child(mut items, 'by-set-pos', v)
	}
	el := cx.Element{ name: 'recurrence', attrs: attrs, items: items }
	// validate eagerly
	recur_rule_from(cx.mk_element(el)) or {
		return recur_error_node(err.msg())
	}
	return cx.mk_element(el)
}

fn recur_byday_from_opt(bd cx.Node) []cx.Node {
	if bd.is_array_node() {
		return recur_byday_from_opt(arr_marker_view(bd)) // cx-examples#249: the compact array value
	}
	mut out := []cx.Node{}
	mut src := []cx.Node{}
	if bd.is_sequence_node() {
		bd_seq := bd.sequence_node()
		src = bd_seq.items.clone()
	} else if bd.is_element() && (bd.element_head().name == '__cx_arr__' || bd.element_head().name == '__cx_seq__' || bd.element_head().name == '') {
		bd_el := bd.element()
		src = bd_el.items.clone()
	} else {
		src = [bd]
	}
	for it in src {
		if a := recur_atom_of(it) {
			out << time_atom(a)
		} else if it.is_element() && it.element_head().name == 'nth' {
			out << it
		}
	}
	return out
}

// ── strict readers of the three parse verbs (cx-core-code#128) ──────────────
//
// time.md §3.6: `parse-rfc3339` is the strict RFC 3339 reader, `parse-date`
// reads an ISO 8601 calendar date and `parse-duration` an ISO 8601 duration
// (or the shorthand). The shared readers under them (parse_datetime_iso,
// parse_date_iso, parse_duration_str) also serve casts, `parse-datetime`,
// SAML metadata and the recurrence rules, which keep their readings; these
// checks run first in the three verbs only.

fn time_upper(c u8) u8 {
	return if c >= `a` && c <= `z` { c - 32 } else { c }
}

fn time_digits(s string, a int, b int) bool {
	if b > s.len {
		return false
	}
	for i in a .. b {
		if s[i] < `0` || s[i] > `9` {
			return false
		}
	}
	return true
}

fn time_num(s string, a int, b int) i64 {
	mut v := i64(0)
	for i in a .. b {
		v = v * 10 + i64(s[i] - `0`)
	}
	return v
}

// time_rfc3339_strict_ok — RFC 3339 §5.6 date-time: full-date "T" full-time,
// `YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH:MM)` (`t` / `z` lowercase admitted, §5.6
// NOTE), month and day two digits, seconds required, the offset with its
// minutes, offset hour <= 23 and minute <= 59, and a leap second (:60) only
// at 23:59 UTC.
fn time_rfc3339_strict_ok(s string) bool {
	if s.len < 20 || !time_digits(s, 0, 4) || s[4] != `-` || !time_digits(s, 5, 7)
		|| s[7] != `-` || !time_digits(s, 8, 10) || (s[10] != `T` && s[10] != `t`)
		|| !time_digits(s, 11, 13) || s[13] != `:` || !time_digits(s, 14, 16)
		|| s[16] != `:` || !time_digits(s, 17, 19) {
		return false
	}
	y := time_num(s, 0, 4)
	mo := time_num(s, 5, 7)
	d := time_num(s, 8, 10)
	h := time_num(s, 11, 13)
	mi := time_num(s, 14, 16)
	sec := time_num(s, 17, 19)
	if !valid_date(y, mo, d) || h > 23 || mi > 59 || sec > 60 {
		return false
	}
	mut i := 19
	if s[i] == `.` {
		j := i + 1
		i = j
		for i < s.len && s[i] >= `0` && s[i] <= `9` {
			i++
		}
		if i == j {
			return false
		}
	}
	if i >= s.len {
		return false
	}
	mut off_min := i64(0)
	if s[i] == `Z` || s[i] == `z` {
		if i + 1 != s.len {
			return false
		}
	} else if s[i] == `+` || s[i] == `-` {
		if i + 6 != s.len || !time_digits(s, i + 1, i + 3) || s[i + 3] != `:`
			|| !time_digits(s, i + 4, i + 6) {
			return false
		}
		oh := time_num(s, i + 1, i + 3)
		om := time_num(s, i + 4, i + 6)
		if oh > 23 || om > 59 {
			return false
		}
		off_min = (oh * 60 + om) * (if s[i] == `-` { i64(-1) } else { i64(1) })
	} else {
		return false
	}
	if sec == 60 {
		utc := ((h * 60 + mi - off_min) % 1440 + 1440) % 1440
		if utc != 23 * 60 + 59 {
			return false
		}
	}
	return true
}

// time_strict_date_ok — an ISO 8601 calendar date, YYYY-MM-DD: four year
// digits and two each for month and day. A leading `-` is admitted with four
// digits, the image cx itself writes for a year before 1 (pad4), so a date
// value's own text reads back; `+`, a short or long year, and a one- or
// three-digit month or day are refused.
fn time_strict_date_ok(s string) bool {
	t := if s.starts_with('-') { s[1..] } else { s }
	return t.len == 10 && time_digits(t, 0, 4) && t[4] == `-` && time_digits(t, 5, 7)
		&& t[7] == `-` && time_digits(t, 8, 10)
}

// time_strict_duration_refusal — none when `s` is a duration parse-duration
// reads: no surrounding whitespace, and an ISO 8601 duration in order —
// `P[nW]` alone or `P[nD][T[nH][nM][nS]]` (each designator once, in order; a
// part whose value is zero may be absent, so `PT1H2S` is a duration), a
// fraction on the seconds only, a `T` followed by a time part — with cx's
// leading `-` for a negative duration. Years and months are calendar units,
// not exact time (§2.1): they are refused by name, the period verbs
// (`add-months`, `add-years`) being their reading. The shorthand (`1h30m`)
// keeps its own grammar.
fn time_strict_duration_refusal(s string) ?string {
	if s != s.trim_space() {
		return 'E_TIME_PARSE_MALFORMED: `${s}` has surrounding whitespace'
	}
	mut b := s
	if b.starts_with('-') || b.starts_with('+') {
		b = b[1..]
	}
	if b.len == 0 || (b[0] != `P` && b[0] != `p`) {
		return none
	}
	mut last := -1
	mut in_time := false
	mut saw_date := false
	mut saw_time := false
	mut saw_week := false
	mut i := 1
	for i < b.len {
		c := time_upper(b[i])
		if c == `T` {
			if in_time {
				return 'E_TIME_PARSE_MALFORMED: `${s}` has a second T'
			}
			in_time = true
			last = 2
			i++
			continue
		}
		j := i
		for i < b.len && b[i] >= `0` && b[i] <= `9` {
			i++
		}
		if i == j {
			return 'E_TIME_PARSE_MALFORMED: `${s}`'
		}
		mut frac := false
		if i < b.len && (b[i] == `.` || b[i] == `,`) {
			k := i + 1
			i = k
			for i < b.len && b[i] >= `0` && b[i] <= `9` {
				i++
			}
			if i == k {
				return 'E_TIME_PARSE_MALFORMED: `${s}`'
			}
			frac = true
		}
		if i >= b.len {
			return 'E_TIME_PARSE_MALFORMED: `${s}` ends without a designator'
		}
		u := time_upper(b[i])
		i++
		if !in_time && (u == `Y` || u == `M`) {
			return 'E_TIME_DURATION_CALENDAR_UNIT: `${s}` names years or months — calendar units, not exact time (time.md §2.1); add-years / add-months are their reading'
		}
		pos := if in_time {
			match u {
				`H` { 3 }
				`M` { 4 }
				`S` { 5 }
				else { -1 }
			}
		} else {
			match u {
				`W` { 0 }
				`D` { 1 }
				else { -1 }
			}
		}
		if pos < 0 || pos <= last {
			return 'E_TIME_PARSE_MALFORMED: `${s}` — designators run W | D, then T and H M S, each once, in order'
		}
		if frac && u != `S` {
			return 'E_TIME_PARSE_MALFORMED: `${s}` — only the seconds take a fraction'
		}
		if pos == 0 {
			saw_week = true
		} else if pos == 1 {
			saw_date = true
		} else {
			saw_time = true
		}
		last = pos
	}
	if in_time && !saw_time {
		return 'E_TIME_PARSE_MALFORMED: `${s}` has a T with no time part'
	}
	if saw_week && (saw_date || saw_time) {
		return 'E_TIME_PARSE_MALFORMED: `${s}` — a week duration stands alone (PnW)'
	}
	if !saw_week && !saw_date && !saw_time {
		return 'E_TIME_PARSE_MALFORMED: `${s}`'
	}
	return none
}
