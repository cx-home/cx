module code

// datetime_text_one_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/471
// (a ten-attribute record with a formatted clock cost 86,000 instructions a
// turn; the datetime text was 40 % of the clock loop). The clock read writes
// the instant as its text and format-rfc3339 writes it again; each write was
// ten small strings (pad2 / pad4 through i64.str(), '0'.repeat, the
// interpolation). The text is now written in one buffer: one allocation a
// write, and the same bytes the piecewise writer wrote.

// t471_ref_* is the piecewise writer as it stood before the issue, the
// reference the one-buffer text must equal byte for byte.
fn t471_pad(v i64, w int) string {
	s := v.str()
	return if s.len < w { '0'.repeat(w - s.len) + s } else { s }
}

fn t471_ref_year(v i64) string {
	neg := v < 0
	a := if neg { -v } else { v }
	s := t471_pad(a, 4)
	return if neg { '-' + s } else { s }
}

fn t471_ref_offset(offset_secs i64) string {
	if offset_secs == 0 {
		return 'Z'
	}
	sign := if offset_secs < 0 { '-' } else { '+' }
	a := if offset_secs < 0 { -offset_secs } else { offset_secs }
	return '${sign}${t471_pad(a / 3600, 2)}:${t471_pad((a % 3600) / 60, 2)}'
}

fn t471_ref_date(dt TDateTime) string {
	return '${t471_ref_year(dt.year)}-${t471_pad(dt.month, 2)}-${t471_pad(dt.day, 2)}'
}

fn t471_ref_datetime(dt TDateTime) string {
	mut base := '${t471_ref_date(dt)}T${t471_pad(dt.hour, 2)}:${t471_pad(dt.minute, 2)}:${t471_pad(dt.second, 2)}'
	if dt.nanos != 0 {
		mut frac := t471_pad(dt.nanos, 9)
		for frac.len > 3 && frac.ends_with('0') {
			frac = frac[..frac.len - 1]
		}
		base += '.' + frac
	}
	return base + t471_ref_offset(dt.offset)
}

fn t471_cases() []TDateTime {
	mut out := []TDateTime{}
	years := [i64(-9999), -100, -1, 0, 1, 7, 99, 999, 1969, 1970, 2026, 9999]
	nanos := [i64(0), 1, 10, 100, 1_000, 120_000_000, 123_000_000, 123_400_000, 123_456_000,
		123_456_789, 999_999_999, 500_000_000, 50_000_000, 5_000_000]
	offsets := [i64(0), 3600, -3600, 19800, -34200, 50400, -43200, 61, -59, 86_399]
	for y in years {
		for k, n in nanos {
			off := offsets[k % offsets.len]
			out << TDateTime{
				year:   y
				month:  1 + i64(k % 12)
				day:    1 + i64((k * 7) % 28)
				hour:   i64((k * 5) % 24)
				minute: i64((k * 13) % 60)
				second: i64((k * 17) % 60)
				nanos:  n
				offset: off
			}
		}
	}
	// instants through the clock read's own path
	for ns in [i64(0), 1, -1, 1_765_000_000_123_456_789, -62_135_596_800_000_000,
		4_102_444_800_000_000_000, 1_234_567_890_000_000_000] {
		for off in offsets {
			out << dt_from_instant(ns, off)
		}
	}
	return out
}

// the one-buffer datetime and date text equal the piecewise writer's, every
// sign of year, every fraction length, zero and non-zero offsets
fn test_datetime_text_equals_the_piecewise_writer() {
	cases := t471_cases()
	assert cases.len > 150
	for dt in cases {
		assert dt.datetime_string() == t471_ref_datetime(dt), 'datetime ${dt}'
		assert dt.date_string() == t471_ref_date(dt), 'date ${dt}'
	}
}

// a field outside the fixed widths still writes what the piecewise writer
// wrote (a five-digit year, an out-of-range field from a constructor)
fn test_datetime_text_out_of_width_fields_keep_the_piecewise_text() {
	for dt in [TDateTime{
		year:  12345
		month: 1
		day:   2
	}, TDateTime{
		year:  -12345
		month: 1
		day:   2
	}, TDateTime{
		year:   2026
		month:  1
		day:    2
		offset: 400_000
	}] {
		assert dt.datetime_string() == t471_ref_datetime(dt)
		assert dt.date_string() == t471_ref_date(dt)
	}
}

fn t471_bytes_a_write(dt TDateTime, with_time bool, n int) i64 {
	_ = if with_time { dt.datetime_string() } else { dt.date_string() }
	a0 := gc_thread_allocated()
	for _ in 0 .. n {
		_ = if with_time { dt.datetime_string() } else { dt.date_string() }
	}
	return i64(gc_thread_allocated() - a0) / i64(n)
}

// bar: a datetime text is one allocation — at most 64 bytes a write for the
// longest text (fraction and offset), where the ten pieces took several
// hundred
fn test_datetime_text_is_one_allocation() {
	long := TDateTime{
		year:   2026
		month:  12
		day:    17
		hour:   7
		minute: 50
		second: 1
		nanos:  123_456_789
		offset: -18000
	}
	clock := dt_from_instant(1_765_957_801_123_456_000, 0)
	b1 := t471_bytes_a_write(long, true, 2000)
	b2 := t471_bytes_a_write(clock, true, 2000)
	b3 := t471_bytes_a_write(long, false, 2000)
	println('471 read: datetime_string ${b1} B a write (fraction + offset), ${b2} B (clock read), date_string ${b3} B')
	assert b1 <= 64
	assert b2 <= 64
	assert b3 <= 64
}
