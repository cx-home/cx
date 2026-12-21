module code

import cx
import math

// stdlib_xlsx_dates.v — the number and date rules of xlsx.md §2.2 and §2.4, shared
// by the read path, the write path, the streaming verbs and ods: a cell's number
// text to an int or a float node, a date serial to a date / datetime / time /
// duration node (openpyxl's from_excel, exactly), a date-kind node back to its
// serial (to_excel's inverse), and the number-format classification that says
// which of those a numeric cell is.

// ── numbers ───────────────────────────────────────────────────────────

// xlsx_number_node reads a cell's number text as openpyxl's reader does: text
// with no `.`, `e` or `E` is an int (when it fits i64), anything else a float.
// A text that is not a number at all answers none.
fn xlsx_number_node(raw string) ?cx.Node {
	if raw.len == 0 {
		return none
	}
	if !raw.contains_any('.eE') {
		mut i := 0
		if raw[0] == `-` || raw[0] == `+` {
			i = 1
		}
		if i >= raw.len {
			return none
		}
		for j in i .. raw.len {
			if raw[j] < `0` || raw[j] > `9` {
				return none
			}
		}
		// 19 digits may overflow i64; read through f64 past that
		if raw.len - i <= 18 {
			return cx.mk_int(raw.i64())
		}
	}
	f := xlsx_parse_f64(raw) or { return none }
	return cx.mk_float(f)
}

// xlsx_parse_f64 reads a decimal or exponent number; none when the text is not one.
fn xlsx_parse_f64(raw string) ?f64 {
	s := raw.trim_space()
	if s.len == 0 {
		return none
	}
	mut i := 0
	if s[0] == `-` || s[0] == `+` {
		i = 1
	}
	mut digits := 0
	mut seen_dot := false
	mut seen_exp := false
	for i < s.len {
		c := s[i]
		if c >= `0` && c <= `9` {
			digits++
		} else if c == `.` && !seen_dot && !seen_exp {
			seen_dot = true
		} else if (c == `e` || c == `E`) && !seen_exp && digits > 0 {
			seen_exp = true
			if i + 1 < s.len && (s[i + 1] == `-` || s[i + 1] == `+`) {
				i++
			}
			if i + 1 >= s.len {
				return none
			}
		} else {
			return none
		}
		i++
	}
	if digits == 0 {
		return none
	}
	return s.f64()
}

// xlsx_float_text writes a float as a cell stores it: the shortest text that
// reads back to the same double, always carrying a `.` or an exponent so it
// reads back as a float (§2.2: an int is written as digits alone).
fn xlsx_float_text(f f64) string {
	if math.is_nan(f) || math.is_inf(f, 0) {
		return '0.0'
	}
	mut s := f.str()
	if s.contains('e') && !s.contains('.') {
		// V writes 1e+21 as `1e+21`; a bare mantissa reads as an int, so
		// write `1.0e+21`
		s = s.replace('e', '.0e')
	}
	if !s.contains_any('.eE') {
		s += '.0'
	}
	return s
}

// ── date serials (§2.4) ────────────────────────────────────────────────

// xlsx_serial_kind — what a numeric cell under a number format is.
enum XlsxSerialKind {
	number   // no date format: an int or a float
	date     // a date format with no time symbol
	datetime // a date format with a time symbol
	time     // a time-only format
	elapsed  // an elapsed-time format: [h], [mm], [ss]
}

// xlsx_serial_node answers the typed node of a date serial under `kind`
// (openpyxl's from_excel): the fraction is rounded to the millisecond; under
// the 1900 system a serial 0 < n < 60 is one day later than the epoch
// arithmetic says; a serial 0 <= n < 1 under a date or time format is a time.
// An elapsed format answers a duration of the serial's days.
fn xlsx_serial_node(v f64, kind XlsxSerialKind, epoch1904 bool) cx.Node {
	if kind == .elapsed {
		ns := i64(math.round(v * 86400.0 * 1000.0)) * 1_000_000
		return cx.mk_scalar(.duration_type, cx.sv_of(format_duration_canonical(ns)))
	}
	day := math.floor(v)
	ms := i64(math.round((v - day) * 86400.0 * 1000.0))
	mut days := i64(day)
	mut millis := ms
	if millis >= 86_400_000 {
		days += 1
		millis -= 86_400_000
	}
	if kind == .time || (v >= 0 && v < 1 && days == 0) {
		return cx.mk_scalar(.time_type, cx.sv_string(xlsx_time_text(millis)))
	}
	if !epoch1904 && v > 0 && v < 60 {
		days += 1
	}
	epoch_days := if epoch1904 { zip_days_from_civil(1904, 1, 1) } else { zip_days_from_civil(1899, 12, 30) }
	y, m, d := zip_civil_from_days(epoch_days + days)
	date_text := '${y:04}-${m:02}-${d:02}'
	if kind == .date && millis == 0 {
		return cx.mk_scalar(.date_type, cx.sv_string(date_text))
	}
	return cx.mk_scalar(.datetime_type, cx.sv_string('${date_text}T${xlsx_time_text(millis)}'))
}

// xlsx_time_text renders milliseconds of a day as HH:MM:SS[.fff].
fn xlsx_time_text(millis i64) string {
	h := millis / 3_600_000
	mi := (millis / 60_000) % 60
	s := (millis / 1000) % 60
	frac := millis % 1000
	if frac == 0 {
		return '${h:02}:${mi:02}:${s:02}'
	}
	mut f := '${frac:03}'
	for f.ends_with('0') {
		f = f[..f.len - 1]
	}
	return '${h:02}:${mi:02}:${s:02}.${f}'
}

// xlsx_node_serial answers the date serial of a date, datetime, time or
// duration node (openpyxl's to_excel): a date or datetime before 1900-03-01
// under the 1900 system is one serial lower; a time is its day fraction; a
// duration is its length in days. none for any other node.
fn xlsx_node_serial(n cx.Node, epoch1904 bool) ?f64 {
	if !n.is_scalar_node() {
		return none
	}
	sv := n.scalar_value()
	match n.scalar_kind() {
		.date_type, .datetime_type {
			text := sv.string_value()
			y, mo, d, millis := xlsx_parse_iso(text) or { return none }
			epoch_days := if epoch1904 { zip_days_from_civil(1904, 1, 1) } else { zip_days_from_civil(1899, 12, 30) }
			mut days := zip_days_from_civil(y, mo, d) - epoch_days
			if !epoch1904 && days > 0 && days <= 60 {
				days -= 1
			}
			return f64(days) + f64(millis) / 86_400_000.0
		}
		.time_type {
			text := sv.string_value()
			millis := xlsx_parse_clock(text) or { return none }
			return f64(millis) / 86_400_000.0
		}
		.duration_type {
			ns := parse_duration_str(sv.string_value()) or { return none }
			return f64(ns) / (86_400.0 * 1e9)
		}
		else {
			return none
		}
	}
}

// xlsx_parse_iso reads `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM:SS[.fff][Z|±hh:mm]`
// into its civil date and the clock's milliseconds; a zone is read as UTC.
fn xlsx_parse_iso(text string) ?(int, int, int, i64) {
	if text.len < 10 || text[4] != `-` || text[7] != `-` {
		return none
	}
	y := text[0..4].int()
	mo := text[5..7].int()
	d := text[8..10].int()
	if y == 0 || mo < 1 || mo > 12 || d < 1 || d > 31 {
		return none
	}
	if text.len == 10 {
		return y, mo, d, i64(0)
	}
	if text[10] != `T` && text[10] != ` ` {
		return none
	}
	mut clock := text[11..]
	// drop a trailing zone designator: Z, +hh:mm or -hh:mm (a clock carries
	// no other sign); the zone is read as UTC (§2.4: zoneless wall clocks)
	if clock.ends_with('Z') {
		clock = clock[..clock.len - 1]
	} else if p := clock.index('+') {
		clock = clock[..p]
	} else if p := clock.index('-') {
		clock = clock[..p]
	}
	millis := xlsx_parse_clock(clock) or { return none }
	return y, mo, d, millis
}

// xlsx_parse_clock reads HH:MM[:SS[.fraction]] as milliseconds of the day.
fn xlsx_parse_clock(text string) ?i64 {
	parts := text.split(':')
	if parts.len < 2 || parts.len > 3 {
		return none
	}
	h := parts[0].i64()
	mi := parts[1].i64()
	mut s := i64(0)
	mut frac := i64(0)
	if parts.len == 3 {
		sp := parts[2].split('.')
		s = sp[0].i64()
		if sp.len == 2 {
			mut f := sp[1]
			for f.len < 3 {
				f += '0'
			}
			frac = f[..3].i64()
		}
	}
	if h < 0 || h > 23 || mi < 0 || mi > 59 || s < 0 || s > 60 {
		return none
	}
	return ((h * 60 + mi) * 60 + s) * 1000 + frac
}

// ── number formats (§2.4) ──────────────────────────────────────────────

// xlsx_builtin_format_code — the codes of the built-in number-format ids a
// stylesheet may name without defining (ECMA-376 §18.8.30); `General` for 0
// and any id outside the table.
fn xlsx_builtin_format_code(id int) string {
	return match id {
		1 { '0' }
		2 { '0.00' }
		3 { '#,##0' }
		4 { '#,##0.00' }
		9 { '0%' }
		10 { '0.00%' }
		11 { '0.00E+00' }
		12 { '# ?/?' }
		13 { '# ??/??' }
		14 { 'mm-dd-yy' }
		15 { 'd-mmm-yy' }
		16 { 'd-mmm' }
		17 { 'mmm-yy' }
		18 { 'h:mm AM/PM' }
		19 { 'h:mm:ss AM/PM' }
		20 { 'h:mm' }
		21 { 'h:mm:ss' }
		22 { 'm/d/yy h:mm' }
		27, 28, 29, 30, 31, 36, 50, 51, 52, 53, 54, 55, 56, 57, 58 { 'yyyy-mm-dd' }
		32, 33, 34, 35 { 'h:mm:ss' }
		37 { '#,##0 ;(#,##0)' }
		38 { '#,##0 ;[Red](#,##0)' }
		39 { '#,##0.00;(#,##0.00)' }
		40 { '#,##0.00;[Red](#,##0.00)' }
		45 { 'mm:ss' }
		46 { '[h]:mm:ss' }
		47 { 'mmss.0' }
		48 { '##0.0E+0' }
		49 { '@' }
		else { 'General' }
	}
}

// xlsx_format_kind classifies a number-format code (§2.4): the first section,
// its quoted sections, bracketed sections and escaped characters removed, is
// a date format when a date symbol survives; time-only when only time
// symbols survive; elapsed when a bracketed [h], [mm] or [ss] is present.
fn xlsx_format_kind(fmt string) XlsxSerialKind {
	if fmt.len == 0 || fmt == 'General' || fmt == '@' {
		return .number
	}
	first := fmt.split(';')[0]
	if xlsx_has_elapsed(first) {
		return .elapsed
	}
	mut bare := []u8{cap: first.len}
	mut i := 0
	for i < first.len {
		c := first[i]
		if c == `"` {
			j := first.index_after('"', i + 1) or { break }
			i = j + 1
			continue
		}
		if c == `[` {
			j := first.index_after(']', i + 1) or { break }
			i = j + 1
			continue
		}
		if c == `\\` {
			i += 2
			continue
		}
		bare << c
		i++
	}
	text := bare.bytestr()
	lower := text.to_lower()
	has_ampm := lower.contains('am/pm') || lower.contains('a/p')
	mut date_sym := false
	mut time_sym := false
	mut date_only_sym := false
	for c in lower {
		match c {
			`d`, `y` {
				date_sym = true
				date_only_sym = true
			}
			`m` {
				date_sym = true
			}
			`h`, `s` {
				date_sym = true
				time_sym = true
			}
			else {}
		}
	}
	if has_ampm {
		date_sym = true
		time_sym = true
	}
	if !date_sym {
		return .number
	}
	if time_sym && !date_only_sym {
		// `m` beside h or s is a minute, not a month
		return .time
	}
	if time_sym {
		return .datetime
	}
	return .date
}

fn xlsx_has_elapsed(s string) bool {
	lower := s.to_lower()
	return lower.contains('[h') || lower.contains('[m') || lower.contains('[s')
}

// xlsx_default_format_code — the number format §2.4 gives a date-kind value
// written without one.
fn xlsx_default_format_code(kind XlsxSerialKind) string {
	return match kind {
		.date { 'yyyy-mm-dd' }
		.datetime { 'yyyy-mm-dd hh:mm:ss' }
		.time { 'hh:mm:ss' }
		.elapsed { '[h]:mm:ss' }
		.number { '' }
	}
}

// xlsx_type_atom — the §2.3 type atom of a value node.
fn xlsx_type_atom(n cx.Node) string {
	if n.is_scalar_node() {
		return match n.scalar_kind() {
			.int_type, .float_type, .decimal_type { 'number' }
			.string_type { 'text' }
			.bool_type { 'bool' }
			.date_type { 'date' }
			.datetime_type { 'datetime' }
			.time_type { 'time' }
			.duration_type { 'duration' }
			.null_type { 'empty' }
			else { 'text' }
		}
	}
	return 'empty'
}
