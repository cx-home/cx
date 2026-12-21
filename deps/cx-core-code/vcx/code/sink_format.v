module code

import cx

// sink_format.v — the ONE json-lines record formatter of the stdlib's sink
// layer (prof.md §3.5: "There is one sink/format implementation in the
// stdlib, shared between log and prof; prof MUST NOT carry a divergent
// copy"; log.md §4: json-lines produces parseable JSON per line). It lives
// outside the log pack's conditionally compiled file so every profile that
// carries prof carries it too. cx-core-code#16: prof's own copy interpolated
// the event and caller names unescaped, so an event named `say "hi"` wrote a
// line no JSON reader parses.

// SinkField is one key/value of a sink record. A string value is written as
// a JSON string (escaped); an int value as a JSON number.
struct SinkField {
	key    string
	str    string
	num    i64
	is_num bool
}

fn sink_str_field(key string, v string) SinkField {
	return SinkField{
		key: key
		str: v
	}
}

fn sink_int_field(key string, v i64) SinkField {
	return SinkField{
		key:    key
		num:    v
		is_num: true
	}
}

// sink_json_line renders one record as a single JSON object line (no
// trailing newline), keys and string values escaped by the data codec's
// JSON string writer.
fn sink_json_line(fields []SinkField) string {
	mut parts := []string{cap: fields.len}
	for f in fields {
		v := if f.is_num { f.num.str() } else { cx.json_str_public(f.str) }
		parts << '${cx.json_str_public(f.key)}:${v}'
	}
	return '{${parts.join(',')}}'
}
