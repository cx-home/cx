module code

// table_asof_instant_test.v — cx-core-code#310 (cx pivots verbs native against polars: the r2 as-of
// join, 1.70x) / cx-core-code#309. An as-of join over columns reads each row's on: instant from
// its datetime text, every row of both sides, every call: at 1e7 left rows the general parse
// (parse_datetime_iso: a digit run a field, a TDateTime, then its instant) was about two thirds
// of the join's worker time. A datetime column holds its canonical text, YYYY-MM-DDTHH:MM:SSZ, so
// table_text_instant reads that form in place — fixed positions, the same validity rules
// (valid_date, valid_time_of_day), the same instant arithmetic (TDateTime.instant_ns, its wrap
// outside 1678–2262 included) — and leaves every other text to the general parse. The instants
// stay parse_datetime_iso's (else parse_date_iso's), bit for bit, text by text.

fn tai_general(t string) ?i64 {
	if dt := parse_datetime_iso(t) {
		return dt.instant_ns()
	}
	d := parse_date_iso(t) or { return none }
	return d.instant_ns()
}

fn test_a_canonical_datetime_text_reads_its_instant_in_place_as_the_general_parse() {
	// the canonical form: read in place
	canon := [
		'2024-01-01T00:00:00Z',
		'2024-02-29T23:59:59Z',
		'1970-01-01T00:00:00Z',
		'1969-12-31T23:59:59Z',
		'2000-12-31T12:34:56Z',
		'1999-03-01T00:00:01Z',
		'2016-12-31T23:59:60Z',
		'0001-01-01T00:00:00Z',
		'9999-12-31T23:59:59Z',
		'1678-01-01T00:00:00Z',
		'2262-04-11T23:47:16Z',
		'1600-02-29T06:07:08Z',
	]
	// every other text: the general parse's answer (an instant or none)
	other := [
		'2024-13-01T00:00:00Z',
		'2023-02-29T00:00:00Z',
		'2024-00-10T00:00:00Z',
		'2024-01-00T00:00:00Z',
		'2024-01-01T24:00:00Z',
		'2024-01-01T00:60:00Z',
		'2024-01-01T00:00:61Z',
		'2024-01-01t00:00:00z',
		'2024-01-01 00:00:00Z',
		'2024-01-01T00:00:00',
		'2024-01-01T00:00:00.5Z',
		'2024-01-01T00:00:00+01:00',
		'2024-01-01T00:00:00-0130',
		'2024-01-01T00:00Z',
		'2024-1-1T0:0:0Z',
		'+2024-01-01T00:00:00Z',
		'-0044-03-15T00:00:00Z',
		'12024-01-01T00:00:00Z',
		'2024-01-01',
		'2024-01-01T00:00:0aZ',
		'2024/01/01T00:00:00Z',
		'2024-01-01T00-00-00Z',
		'20x4-01-01T00:00:00Z',
		'2024-01-01T00:00:00Zz',
		'not a datetime at all',
		'',
	]
	g_table_iso_fast = 0
	for t in canon {
		want := tai_general(t) or { panic('the general parse refuses ${t}') }
		got := table_text_instant(t) or { panic('table_text_instant refuses ${t}') }
		assert got == want, '${t}: ${got} is not the general parse\'s ${want}'
	}
	assert int(g_table_iso_fast) == canon.len, '${g_table_iso_fast} of ${canon.len} canonical texts read in place'
	for t in other {
		mut wn := false
		mut gn := false
		want := tai_general(t) or {
			wn = true
			i64(0)
		}
		got := table_text_instant(t) or {
			gn = true
			i64(0)
		}
		assert wn == gn, '"${t}": refused ${gn}, the general parse ${wn}'
		assert got == want, '"${t}": ${got} is not the general parse\'s ${want}'
	}
	assert int(g_table_iso_fast) == canon.len, 'a text outside the canonical form was read in place (${g_table_iso_fast})'
}
