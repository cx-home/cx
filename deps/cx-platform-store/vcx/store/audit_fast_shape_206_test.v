module store

import cx
import code { render_canonical }

// cx-platform-store#206: a--fast-valid's two last cx tests (the detail
// registry word and time:parse-rfc3339 of `at`) run in $audit-fast-shape when
// it is given the registry's padded rows. Its `at` read is a stricter subset
// of the strict RFC 3339 date-time the parser takes: a text it accepts the
// parser accepts; a text it refuses goes through a--check unchanged.

fn test_the_native_at_read_takes_rfc3339_date_times_only() {
	for s in ['2026-12-14T22:49:00Z', '2026-12-14t22:49:00.123456789z', '2024-02-29T00:00:00+05:30',
		'2000-02-29T23:59:59-23:59', '0001-01-01T00:00:00Z', '9999-12-31T23:59:59.5+00:00'] {
		assert audit_fast_rfc3339(s), 'refused ${s}'
	}
	for s in ['2026-02-29T00:00:00Z', '1900-02-29T00:00:00Z', '2026-04-31T00:00:00Z',
		'2026-12-14T22:49:60Z', '2026-12-14T23:59:60Z', '2026-12-14T22:49:00.1234567890Z',
		'2026-12-14T22:49:00', '2026-12-14 22:49:00Z', '2026-13-01T00:00:00Z', '2026-00-01T00:00:00Z',
		'2026-01-00T00:00:00Z', '0000-01-01T00:00:00Z', '2026-12-14T24:00:00Z',
		'2026-12-14T22:60:00Z', '2026-12-14T22:49:00+24:00', '2026-12-14T22:49:00+05:60',
		'2026-12-14T22:49:00+0530', '2026-12-14T22:49:00.Z', '2026-12-14T22:49:00Zx',
		'2026-12-14T22:49:00+05:30:00', '+2026-12-14T22:49:00Z', '2026-1-14T22:49:00Z',
		'2026-12-14T22:49Z', '２026-12-14T22:49:00Z', ''] {
		assert !audit_fast_rfc3339(s), 'accepted ${s}'
	}
}

fn af206_record(at string, detail string) cx.Node {
	src := '[audit module="connector" action=:publish actor="service:fabric" authority="test:suite" subject="s/1" decision=:permit at="${at}" [detail [${detail} n=1]]]'
	return (cx.parse(src) or { panic('parse') }).elements[0]
}

fn test_the_native_pass_reads_the_registry_and_at_when_given_the_rows() {
	reg := cx.mk_map([cx.mk_entry('connector', cx.mk_string(' outbound inbound '))])
	none_reg := cx.mk_map([cx.mk_entry('mail', cx.mk_string(' outbound '))])
	ok := af206_record('2026-12-14T22:49:00Z', 'outbound')
	// one argument: the shape alone, as before
	assert audit_fast_shape([ok]).string_value() == 'outbound'
	assert audit_fast_shape([ok, reg]).string_value() == 'outbound'
	// an unregistered detail, a module with no row, a bad `at`: "" (a--check)
	assert audit_fast_shape([af206_record('2026-12-14T22:49:00Z', 'outbo'), reg]).string_value() == ''
	assert audit_fast_shape([af206_record('2026-12-14T22:49:00Z', 'outbound'), none_reg]).string_value() == ''
	assert audit_fast_shape([af206_record('2026-02-30T22:49:00Z', 'outbound'), reg]).string_value() == ''
	assert audit_fast_shape([af206_record('2026-02-30T22:49:00Z', 'outbound')]).string_value() == 'outbound'
}

// the canonical-length bound is never under the rendered length (escapes, non-ASCII,
// control bytes, typed and numeric values, text and nested items)
fn test_the_canonical_bound_is_never_under_the_text() {
	for src in ['[outbound n=1]', '[outbound to="a\\"b\\\\c" n=-12345678901 f=1.5e300 ok=true]',
		'[outbound s="tab\there" u="ünïcødé 🙂 ✓" z=:atom [x [y [z k="v"]]] "text \\"q\\"" 42]',
		'[outbound [rows [r i=1] [r i=2] [r i=3]] [note "a b"]]'] {
		k := (cx.parse(src) or { panic('parse ${src}') }).elements[0]
		b := audit_fast_canon_bound(k.element(), 1)
		r := render_canonical(k).len
		assert b >= r, 'bound ${b} under the canonical ${r} B of ${render_canonical(k)}'
	}
	mut big := '[outbound'
	for i in 0 .. 2000 {
		big += ' a${i}="${'x'.repeat(20)}"'
	}
	big += ']'
	k := (cx.parse(big) or { panic('parse big') }).elements[0]
	assert audit_fast_canon_bound(k.element(), 1) > 65536
}
