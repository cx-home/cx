module cx

// ── TOML Emitter ──────────────────────────────────────────────────────────────
// Hand-rolled TOML emitter using semantic JSON value.

pub fn emit_toml(doc Document) string {
	val := sem_document(doc)
	top := if val is map[string]JsonVal { val as map[string]JsonVal } else {
		mut m := map[string]JsonVal{}
		m['value'] = val
		m
	}
	return toml_table(top, '')
}

pub fn emit_toml_docs(docs []Document) string {
	return docs.map(emit_toml(it)).join('\n')
}

fn toml_table(obj map[string]JsonVal, prefix string) string {
	mut simple := []string{}
	mut subtables := []string{}

	for k, v in obj {
		full_key := if prefix.len > 0 { '${prefix}.${k}' } else { k }
		match v {
			map[string]JsonVal {
				// nested table
				header := '[${toml_key(full_key)}]'
				content := toml_table(v as map[string]JsonVal, full_key)
				subtables << '${header}\n${content}'
			}
			[]JsonVal {
				arr := v as []JsonVal
				if arr.len > 0 && arr[0] is map[string]JsonVal {
					// array of tables
					for item in arr {
						if item is map[string]JsonVal {
							header := '[[${toml_key(full_key)}]]'
							content := toml_table(item as map[string]JsonVal, full_key)
							subtables << '${header}\n${content}'
						}
					}
				} else {
					simple << '${toml_key(k)} = ${toml_array(arr)}'
				}
			}
			else {
				tv := toml_value(v)
				if tv.len > 0 {
					simple << '${toml_key(k)} = ${tv}'
				}
			}
		}
	}

	mut lines := []string{}
	for s in simple { lines << s }
	for st in subtables {
		if lines.len > 0 { lines << '' }
		lines << st
	}
	if lines.len > 0 { lines << '' }
	return lines.join('\n')
}

fn toml_value(v JsonVal) string {
	return match v {
		JsonNull    { '' } // TOML has no null — omit
		JsonTyped   { toml_typed_scalar(v as JsonTyped) }
		bool        { if v as bool { 'true' } else { 'false' } }
		i64         { (v as i64).str() }
		f64         { format_float(v as f64) }
		string      { toml_str(v as string) }
		[]JsonVal   { toml_array(v as []JsonVal) }
		map[string]JsonVal { toml_inline_table(v as map[string]JsonVal) }
	}
}

// toml_typed_scalar renders a typed CX scalar per the conversions.md §0.2
// TOML column. TOML admits no tag syntax, so every row is the lossy default —
// lossless mode for TOML stays rejected (#416/#445):
//   atom → `:NAME` string · bytes → base64 string (#458) · sized numerics →
//   native number · everything else → its text as a string.
fn toml_typed_scalar(t JsonTyped) string {
	if t.typ == 'atom' {
		return toml_str(':' + t.text)
	}
	if t.typ == 'bytes' {
		return toml_str(bytes_hex_to_base64(t.text))
	}
	if type_name_is_sized_numeric(t.typ) {
		return t.text
	}
	// #1112 (audit F11): date and datetime are NATIVE in TOML — §0.2's TOML
	// column reads "TOML date" / "TOML datetime", not "text". They were
	// emitted quoted, so every timestamp in a config laundered through CX came
	// out a TOML *string*: parse read the type correctly and emit threw it
	// away, and a schema-validating consumer or any typed read then rejected
	// the file. The bare form is emitted only when the text actually IS a TOML
	// date-time literal; anything else stays a quoted string rather than
	// producing TOML this codec could not read back.
	if t.typ == 'date' || t.typ == 'datetime' {
		if toml_is_temporal_literal(t.text) {
			return t.text
		}
	}
	// cx-private#1876: a time of day is a TOML local time, written bare (it
	// was a quoted string while CX had no time kind, #1875 §13 (b)); the CX
	// TimeLiteral [L24a] is exactly TOML 1.0.0's partial-time.
	if t.typ == 'time' && is_time(t.text) {
		return t.text
	}
	return toml_str(t.text)
}

// toml_is_temporal_literal reports whether `s` is a TOML 1.0 offset-date-time,
// local-date-time or local-date literal (§ "Offset Date-Time" … "Local Date").
// Local TIME alone is the `time` kind's own row (toml_typed_scalar,
// cx-private#1876), never a date-time.
fn toml_is_temporal_literal(s string) bool {
	if !toml_is_full_date(s[..int_min(10, s.len)]) {
		return false
	}
	if s.len == 10 {
		return true
	}
	sep := s[10]
	if sep != `T` && sep != `t` && sep != ` ` {
		return false
	}
	return toml_is_full_time(s[11..])
}

// toml_is_full_date checks `YYYY-MM-DD`.
fn toml_is_full_date(s string) bool {
	if s.len != 10 || s[4] != `-` || s[7] != `-` {
		return false
	}
	return toml_all_digits(s[..4]) && toml_all_digits(s[5..7]) && toml_all_digits(s[8..10])
}

// toml_is_full_time checks `HH:MM:SS`, an optional `.frac`, and an optional
// `Z` / `z` / `±HH:MM` offset.
fn toml_is_full_time(s string) bool {
	if s.len < 8 || s[2] != `:` || s[5] != `:` {
		return false
	}
	if !(toml_all_digits(s[..2]) && toml_all_digits(s[3..5]) && toml_all_digits(s[6..8])) {
		return false
	}
	mut rest := s[8..]
	if rest.starts_with('.') {
		mut n := 1
		for n < rest.len && rest[n] >= `0` && rest[n] <= `9` { n++ }
		if n == 1 {
			return false // a `.` with no digits after it
		}
		rest = rest[n..]
	}
	if rest.len == 0 {
		return true // local date-time
	}
	if rest == 'Z' || rest == 'z' {
		return true
	}
	if rest.len == 6 && (rest[0] == `+` || rest[0] == `-`) && rest[3] == `:` {
		return toml_all_digits(rest[1..3]) && toml_all_digits(rest[4..6])
	}
	return false
}

fn toml_all_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for c in s.bytes() {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

fn int_min(a int, b int) int {
	return if a < b { a } else { b }
}

fn toml_str(s string) string {
	escaped := s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')
	return '"${escaped}"'
}

fn toml_array(arr []JsonVal) string {
	items := arr.filter(!(it is JsonNull)).map(toml_value(it))
	return '[${items.join(', ')}]'
}

fn toml_inline_table(obj map[string]JsonVal) string {
	pairs := obj.keys().map('${toml_key(it)} = ${toml_value(obj[it] or { JsonVal(JsonNull{}) })}')
	return '{${pairs.join(', ')}}'
}

fn toml_key(k string) string {
	// Quote if key has special chars
	needs_quote := k.bytes().any(!(it >= `a` && it <= `z`) && !(it >= `A` && it <= `Z`) && !(it >= `0` && it <= `9`) && it != `_` && it != `-`)
	if needs_quote { return '"${k}"' }
	return k
}
