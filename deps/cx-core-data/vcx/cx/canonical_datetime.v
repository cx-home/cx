module cx

// canonical_datetime.v — strict-canonical UTC-Z datetime normalization
// (I1 identity epoch; campaign stream 12, W-7/L20: "datetime strict → UTC Z").
//
// One instant, one address: a datetime carrying a UTC offset rewrites to the
// SAME INSTANT rendered Zulu (`2026-08-05T10:00:00+02:00` →
// `2026-08-05T08:00:00Z`), a bare `+00:00`/`-00:00` becomes `Z`, and
// trailing fractional zeros are stripped (`…T10:00:00.500Z` → `…T10:00:00.5Z`,
// `.000` drops entirely) — otherwise the same instant has unbounded distinct
// canonical spellings, hence unbounded Tier-1 addresses (W-7).
//
// Offset-LESS datetimes (`2026-08-05T10:00:00`) are local/floating times with
// no defined instant; they pass through untouched — normalizing them would
// invent an instant the author never stated.
//
// The arithmetic is pure Gregorian civil math (days-from-civil / civil-from-
// days, the standard proleptic algorithm) — Ring 0 stays free of V's time
// module and of any platform timezone database (only fixed offsets exist in
// the grammar, so none is needed).

// canonicalize_datetimes rewrites every datetime-typed scalar (element body
// scalars, attribute values, map keys/values, sequence/array items, table
// cells) to the strict-canonical UTC-Z form.
pub fn canonicalize_datetimes(mut doc Document) {
	canonical_dt_nodes(mut doc.prolog)
	canonical_dt_nodes(mut doc.elements)
}

// canonical_dt_nodes puts every datetime and time in `nodes` in its canonical
// spelling. `nodes` is canonicalize_doc's own list (the document's, or an element's
// items): an element there is canonicalize_node's rebuild, and its attribute array
// the namespace pass's copy, so they are written in place. A value is the caller's
// (cx-core-data#91): canonical_dt_value never writes it.
fn canonical_dt_nodes(mut nodes []Node) {
	for i := 0; i < nodes.len; i++ {
		n := nodes[i]
		// `match mut n` smart-cast a COPY here; the accessor aliases, so the
		// element arm takes the copy explicitly before mutating it.
		if n.is_element() {
			mut e := n.element_mut()
			if attrs := canonical_dt_attrs(e.attrs) {
				e.attrs = attrs
			}
			canonical_dt_nodes(mut e.items)
			if td := e.table_opt() {
				if t2 := canonical_dt_table(td) {
					// with_table returns a NEW Element, so this arm REPLACES the
					// node rather than mutating it
					nodes[i] = mk_element(e.with_table(t2))
				}
			}
		} else {
			v, changed := canonical_dt_value(n)
			if changed {
				nodes[i] = v
			}
		}
	}
}

// canonical_dt_value is n with every datetime and time in it in canonical spelling,
// and whether that is a new value. Copy on write (cx-core-data#91): n is the
// caller's, so what changes is copied, with every sequence, array, map and element
// on the way down to it; a value already canonical is left as it is.
fn canonical_dt_value(n Node) (Node, bool) {
	match n.kind() {
		.scalar_node {
			// The scalar is carried INLINE, so there is no shared payload to
			// write through: canonicalising rebuilds the node.
			if n.is_string() {
				if n.scalar_kind() == .datetime_type {
					s := n.string_value()
					c := canonical_dt_text(s)
					if c != s {
						return mk_scalar(.datetime_type, sv_string(c)), true
					}
				} else if n.scalar_kind() == .time_type {
					s := n.string_value()
					c := canonical_time_text(s)
					if c != s {
						return mk_scalar(.time_type, sv_string(c)), true
					}
				}
			}
		}
		.sequence_node {
			if items := canonical_dt_values(n.sequence_node().items) {
				return mk_sequence_node(SequenceNode{
					items: items
				}), true
			}
		}
		.array_node {
			if items := canonical_dt_values(n.array_node().items) {
				return mk_array_node(ArrayNode{
					items: items
				}), true
			}
		}
		.map_node {
			r := canon_map_read(n)
			mut es := []MapEntry{}
			mut copied := false
			for j in 0 .. r.len() {
				k := r.key(j)
				mut key_text := ''
				if k.key_value.is_string() {
					kvs := k.key_value.string_value()
					if k.key_type == .datetime_type && is_datetime(kvs) {
						key_text = canonical_dt_text(kvs)
					} else if k.key_type == .time_type && is_time(kvs) {
						key_text = canonical_time_text(kvs)
					}
					if key_text == kvs {
						key_text = ''
					}
				}
				v, changed := canonical_dt_value(r.value(j))
				if key_text != '' || changed {
					if !copied {
						es = r.entries()
						copied = true
					}
					if key_text != '' {
						es[j].key_value = sv_of(key_text)
					}
					if changed {
						es[j].value = v
					}
				}
			}
			if copied {
				return mk_map_node(MapNode{
					es: es
				}), true
			}
		}
		.element {
			// an element inside a collection value: its parts are the caller's too
			e := n.element()
			attrs := canonical_dt_attrs(e.attrs)
			items := canonical_dt_values(e.items)
			mut table := e.table
			if td := e.table_opt() {
				if t2 := canonical_dt_table(td) {
					table = t2
				}
			}
			if attrs != none || items != none || table != e.table {
				return mk_element(Element{
					name:  e.name
					attrs: attrs or { e.attrs }
					items: items or { e.items }
					meta:  e.meta
					table: table
				}), true
			}
		}
		else {}
	}
	return n, false
}

// canonical_dt_values is items with canonical_dt_value applied to each, as a new
// list, or none when no item changed.
fn canonical_dt_values(items []Node) ?[]Node {
	mut out := []Node{}
	mut copied := false
	for i, it in items {
		v, changed := canonical_dt_value(it)
		if changed {
			if !copied {
				out = items.clone()
				copied = true
			}
			out[i] = v
		}
	}
	if copied {
		return out
	}
	return none
}

// canonical_dt_attrs is attrs with each datetime and time value in canonical
// spelling, as a new array, or none when no spelling moves (cx-core-data#74: a
// canonical datetime leaves the parse's own node untouched — canonical_pass_inert,
// the node lane cx_node_hash_doc).
fn canonical_dt_attrs(attrs []Attribute) ?[]Attribute {
	mut out := []Attribute{}
	mut copied := false
	for j, a in attrs {
		v := a.value
		if !v.is_string() {
			continue
		}
		sv := v.string_value()
		mut c := sv
		if is_datetime(sv) {
			c = canonical_dt_text(sv)
		} else if (a.data_type() or { '' }) == 'time' && is_time(sv) {
			c = canonical_time_text(sv)
		}
		if c != sv {
			if !copied {
				out = attrs.clone()
				copied = true
			}
			out[j].value = sv_of(c)
		}
	}
	if copied {
		return out
	}
	return none
}

// canonical_dt_table is td with each datetime and time cell in canonical spelling,
// as a new table, or none when no cell moves.
fn canonical_dt_table(td &TableData) ?&TableData {
	mut rows := [][]TableCellValue{}
	mut copied := false
	for r := 0; r < td.rows.len; r++ {
		mut row := []TableCellValue{}
		mut row_copied := false
		for c := 0; c < td.rows[r].len; c++ {
			cv := td.rows[r][c]
			if cv is string {
				mut t := cv
				if is_datetime(cv) {
					t = canonical_dt_text(cv)
				} else if is_time(cv) {
					t = canonical_time_text(cv)
				}
				if t != cv {
					if !row_copied {
						row = td.rows[r].clone()
						row_copied = true
					}
					row[c] = TableCellValue(t)
				}
			}
		}
		if row_copied {
			if !copied {
				rows = td.rows.clone()
				copied = true
			}
			rows[r] = row
		}
	}
	if copied {
		return &TableData{
			cols:         td.cols.clone()
			rows:         rows
			from_chunked: td.from_chunked
		}
	}
	return none
}

// canonical_time_text normalizes ONE time-of-day literal (cx-private#1876):
// a time has no zone to normalize, so only the datetime rule's fraction half
// applies — trailing fractional zeros strip and an all-zero fraction drops
// (W-7), so `07:32:00.500` and `07:32:00.5` are one value at one address.
// Input that is not `is_time` returns unchanged.
pub fn canonical_time_text(s string) string {
	if !is_time(s) || s.len == 8 {
		return s
	}
	frac := s[9..].trim_right('0')
	return if frac.len == 0 { s[..8] } else { s[..9] + frac }
}

// time_spelling_moves is canonical_time_text(s) != s, read in place
// (https://github.com/cx-home/cx-core-code/issues/422 S1): a time of more than 8 bytes is
// `hh:mm:ss.` and digits, and its canonical spelling strips the trailing zeros of those digits
// (all of them, with the dot, when every one is zero), so it moves exactly when it ends in `0`.
fn time_spelling_moves(s string) bool {
	if !is_time(s) || s.len == 8 {
		return false
	}
	return s[s.len - 1] == `0`
}

// dt_spelling_moves is canonical_dt_text(s) != s, read in place
// (https://github.com/cx-home/cx-core-code/issues/422 S1: the hash lanes ask it of every quoted
// datetime, and building both spellings to compare them was 141 of the 146 B a child of the
// issue's index cost). The spelling `YYYY-MM-DDThh:mm:ss[.digits][Z|±hh:mm]` with valid fields
// is answered here: its date and clock render as written (a `Z` or no zone shifts nothing),
// its fraction moves when it ends in `0`, and an offset always moves (it renders as `Z`). Any
// other spelling asks canonical_dt_text itself, so the answer is always its answer.
fn dt_spelling_moves(s string) bool {
	if s.len < 19 {
		return false
	}
	b := unsafe { s.str.vbytes(s.len) }
	for k in [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18]! {
		if !is_digit(b[k]) {
			return canonical_dt_text(s) != s
		}
	}
	if b[4] != `-` || b[7] != `-` || b[10] != `T` || b[13] != `:` || b[16] != `:` {
		return canonical_dt_text(s) != s
	}
	y := two_digits(b, 0, 4)
	mo := two_digits(b, 5, 2)
	d := two_digits(b, 8, 2)
	if mo < 1 || mo > 12 || d < 1 || d > days_in_month(y, mo) || two_digits(b, 11, 2) > 23
		|| two_digits(b, 14, 2) > 59 || two_digits(b, 17, 2) > 59 {
		return canonical_dt_text(s) != s
	}
	mut pos := 19
	mut frac_moves := false
	if pos < b.len && b[pos] == `.` {
		mut end := pos + 1
		for end < b.len && is_digit(b[end]) {
			end++
		}
		if end == pos + 1 {
			return canonical_dt_text(s) != s
		}
		frac_moves = b[end - 1] == `0`
		pos = end
	}
	if pos == b.len || (pos + 1 == b.len && b[pos] == `Z`) {
		return frac_moves
	}
	if pos + 6 == b.len && (b[pos] == `+` || b[pos] == `-`) && is_digit(b[pos + 1])
		&& is_digit(b[pos + 2]) && b[pos + 3] == `:` && is_digit(b[pos + 4]) && is_digit(b[pos + 5]) {
		return true
	}
	return canonical_dt_text(s) != s
}

// canonical_dt_text normalizes ONE datetime literal. Input is guaranteed
// `is_datetime` (YYYY-MM-DDTHH:MM:SS with optional .frac and optional
// Z | ±HH:MM). Unparseable input returns unchanged (fail-safe: never
// corrupt a value the guard admitted but this parser cannot read).
fn canonical_dt_text(s string) string {
	b := s.bytes()
	if b.len < 19 {
		return s
	}
	year := dt_int(b, 0, 4)
	mon := dt_int(b, 5, 2)
	day := dt_int(b, 8, 2)
	hh := dt_int(b, 11, 2)
	mm := dt_int(b, 14, 2)
	ss := dt_int(b, 17, 2)
	if year < 0 || mon < 0 || day < 0 || hh < 0 || mm < 0 || ss < 0 {
		return s
	}
	mut pos := 19
	mut frac := ''
	if pos < b.len && b[pos] == `.` {
		start := pos + 1
		mut end := start
		for end < b.len && b[end] >= `0` && b[end] <= `9` {
			end++
		}
		frac = s[start..end]
		pos = end
	}
	// Trailing fractional zeros strip; an all-zero fraction drops (W-7).
	frac = frac.trim_right('0')
	mut off_min := 0
	mut had_offset := false
	if pos < b.len {
		c := b[pos]
		if c == `Z` || c == `z` {
			had_offset = true
			pos++
		} else if c == `+` || c == `-` {
			oh := dt_int(b, pos + 1, 2)
			om := dt_int(b, pos + 4, 2)
			if oh < 0 || om < 0 || pos + 6 > b.len || b[pos + 3] != `:` {
				return s
			}
			off_min = oh * 60 + om
			if c == `-` {
				off_min = -off_min
			}
			had_offset = true
			pos += 6
		}
	}
	if pos != b.len {
		return s
	}
	if !had_offset {
		// Floating local time: no instant to normalize; only the fraction
		// canonicalizes.
		return dt_render(year, mon, day, hh, mm, ss, frac, false)
	}
	// Shift to UTC: total minutes since civil epoch, minus the offset.
	mut total_min := i64(days_from_civil(year, mon, day)) * 1440 + i64(hh) * 60 + i64(mm) - i64(off_min)
	mut days := total_min / 1440
	mut rem := total_min % 1440
	if rem < 0 {
		rem += 1440
		days--
	}
	y2, mo2, d2 := civil_from_days(days)
	return dt_render(y2, mo2, d2, int(rem / 60), int(rem % 60), ss, frac, true)
}

fn dt_int(b []u8, pos int, n int) int {
	if pos + n > b.len {
		return -1
	}
	mut v := 0
	for i in pos .. pos + n {
		if b[i] < `0` || b[i] > `9` {
			return -1
		}
		v = v * 10 + int(b[i] - `0`)
	}
	return v
}

fn dt_render(y int, mo int, d int, hh int, mm int, ss int, frac string, zulu bool) string {
	mut out := '${y:04}-${mo:02}-${d:02}T${hh:02}:${mm:02}:${ss:02}'
	if frac.len > 0 {
		out += '.' + frac
	}
	if zulu {
		out += 'Z'
	}
	return out
}

// days_from_civil / civil_from_days — the standard proleptic-Gregorian
// conversion (era-based; exact over the full year range the grammar admits).
fn days_from_civil(y int, m int, d int) i64 {
	yy := if m <= 2 { y - 1 } else { y }
	era := (if yy >= 0 { yy } else { yy - 399 }) / 400
	yoe := yy - era * 400
	mp := (m + 9) % 12
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return i64(era) * 146097 + i64(doe) - 719468
}

fn civil_from_days(z0 i64) (int, int, int) {
	z := z0 + 719468
	era := (if z >= 0 { z } else { z - 146096 }) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := if mp < 10 { mp + 3 } else { mp - 9 }
	yy := if m <= 2 { y + 1 } else { y }
	return int(yy), int(m), int(d)
}
