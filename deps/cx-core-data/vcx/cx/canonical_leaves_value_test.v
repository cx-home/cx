module cx

import time

// cx-core-data#91, (a) taken by default (issuecomment-6858494332): a value's canonical text and
// its hash are READS. Computing them must leave the caller's value as it was: its entries in
// their order, its attributes as spelled. Before this, the strict-canonical passes wrote into
// the caller's tree. canonicalize_doc rebuilt elements, but maps, sequences, arrays and attribute
// lists stayed shared, so canonicalize_collection_nodes sorted the caller's map in place and
// canonicalize_datetimes rewrote the caller's offset datetimes to UTC. Hashing a plain map then
// changed how it wrote, while a shape-shared record (D2) kept its order: the same value wrote two
// ways, depending on how it was stored (runtime_representation.md §2).

fn clv_text(n Node) string {
	return '${n.str()}|${cx_emit_node_str(n, true)}'
}

// clv_check hashes n and takes its canonical text, then asserts its written form did not move.
fn clv_check(n Node, what string) {
	before := clv_text(n)
	h := cx_node_hash(n) or { panic('${what}: ${err}') }
	c := cx_node_canonical(n) or { panic('${what}: ${err}') }
	assert h.len > 0 && c.len > 0
	after := clv_text(n)
	assert after == before, '${what}: hashing changed the value\n  before ${before}\n  after  ${after}'
}

fn clv_first(src string) Node {
	d := parse(src) or { panic(err) }
	return d.elements[0]
}

fn test_hashing_a_map_leaves_its_entries_in_their_order() {
	r := clv_first('[r {sku: SKU-100, on-hand: 12}]')
	m := r.element().items[0]
	assert m.is_map_node()
	clv_check(m, 'a plain map')
	// still not sorted: a second hash reads it the same way
	assert cx_emit_node_str(m, true).starts_with('{sku:')
}

fn test_hashing_an_element_leaves_its_body_map_as_it_was() {
	clv_check(clv_first('[r {sku: SKU-100, on-hand: 12}]'), 'a map in an element body')
	clv_check(clv_first('[r {z: {b: 1, a: 2}, a: 0}]'), 'a map inside a map')
}

fn test_hashing_a_sequence_leaves_its_maps_as_they_were() {
	r := clv_first('[r {sku: SKU-100, on-hand: 12}]')
	m := r.element().items[0]
	s := mk_sequence_node(SequenceNode{ items: [m, m] })
	clv_check(s, 'maps in a sequence')
	a := mk_array_node(ArrayNode{ items: [m] })
	clv_check(a, 'a map in an array')
}

fn test_hashing_leaves_an_offset_datetime_as_spelled() {
	clv_check(clv_first('[e at=2026-01-01T10:00:00+02:00]'), 'an offset datetime attribute')
	clv_check(clv_first('[e {at: 2026-01-01T10:00:00+02:00, a: 1}]'),
		'an offset datetime map value')
	clv_check(clv_first('[e [f at=2026-01-01T10:00:00.500+02:00]]'), 'a nested element attribute')
}

fn test_hashing_leaves_an_element_inside_a_map_value_as_it_was() {
	// the datetime and annotation passes reach an element that is a map's value
	clv_check(clv_first('[r {a: [e at=2026-01-01T10:00:00+02:00]}]'),
		'a datetime attribute of an element in a map value')
	clv_check(clv_first('[r {a: [e::int 5], b: [f {z: 1, y: 2}]}]'), 'an element in a map value')
	c := cx_node_canonical(clv_first('[r {a: [e at=2026-01-01T10:00:00+02:00]}]'))!
	assert c.contains('2026-01-01T08:00:00Z'), c
}

fn test_the_canonical_text_is_unchanged_by_the_copy() {
	// what the hash reads is the same as before: sorted keys, UTC datetimes
	assert cx_node_canonical(clv_first('[r {sku: SKU-100, on-hand: 12}]'))! == '[r {on-hand: 12, sku: SKU-100}]\n'
	c := cx_node_canonical(clv_first('[e at=2026-01-01T10:00:00+02:00]'))!
	assert c.contains('2026-01-01T08:00:00Z'), c
}

// https://github.com/cx-home/cx-platform-store/issues/29: cx_text_needs_quote answers a
// plain run (cx_text_is_plain_run) from cx_would_autotype alone. Over every string of
// one to three bytes drawn from the bytes any clause looks at, and the bench's own
// values, that answer equals the one every clause gives.
fn test_plain_run_quote_answer_equals_every_clause_29() {
	alpha := 'aZ09._-+:/ \t[]&\\,#=\'"{}$()*@!xe'.bytes()
	mut samples := ['c1234', '12345.67', 'paid', 'open', '2026-10-25T00:00:00Z', 'true', 'null',
		'0x1f', '0b101', '1h30m', 'P1D', '07:32:00', '2026-10-25', '1_000', '1e5', 'e5', '.5',
		'inf', 'nan', 'NaN', 'a/b', 'a:b', 'héllo', 'x-y+z', '9223372036854775808']
	for a in alpha {
		samples << [a].bytestr()
		for b in alpha {
			samples << [a, b].bytestr()
			for c in alpha {
				samples << [a, b, c].bytestr()
			}
		}
	}
	mut plain := 0
	for s in samples {
		if cx_text_is_plain_run(s) {
			plain++
		}
		assert cx_text_needs_quote(s) == cx_text_needs_quote_clauses(s), 'the two answers differ for ${s}'
	}
	assert plain > 1000, 'only ${plain} plain runs among the samples'
}

// https://github.com/cx-home/cx-platform-connector/issues/55 (P6 core-render): the writer asks
// cx_would_autotype of every bare text it writes, and a long letter-led run was walked about
// five times (contains ' ', strip_underscores' copy, contains '.'/'e'/'E', the date, time and
// span tests) before the answer no. p6_would_autotype_before is that function as it was; the
// answer must stay byte-for-byte the same on every try_autotype shape and a 10,000-run fuzz
// corpus, and a call on a 1 KB letter-led run must cost within 2x of one on 16 bytes.
fn p6_would_autotype_before(s string) bool {
	if s.contains(' ') { return false }
	if s.starts_with('0x') || s.starts_with('0X')
		|| s.starts_with('-0x') || s.starts_with('-0X') { return true }
	if _ := radix_int_value(s) { return true }
	if s == 'true' || s == 'false' || s == 'null' { return true }
	if s.len == 0 || s[0].is_digit() || (s.len > 1 && (s[0] == `-` || s[0] == `+`) && s[1].is_digit()) {
		if cx_digits_or_underscores(s) {
			if _ := s.parse_int(10, 64) { return true }
		}
	}
	if cleaned := strip_underscores(s) {
		if is_v34_decimal_int(cleaned) { return true }
		if (cleaned.contains('.') || cleaned.contains('e') || cleaned.contains('E'))
			&& is_float_token_shape(cleaned) {
			return true
		}
	}
	if is_datetime(s) { return true }
	if is_date(s) { return true }
	if is_time(s) { return true }
	if _ := temporal_span_kind(s) { return true }
	if s.len >= 2 && s[0] == `:` && is_atom_pattern_name(s[1..]) {
		name := s[1..]
		if name != 'true' && name != 'false' && name != 'null' { return true }
	}
	return false
}

// every shape try_autotype types, a near miss of each, and the texts beside them
const p6_shapes = ['', 'true', 'false', 'null', 'True', 'nul', 'truex', ':true', ':click', ':order.placed',
	':', ':1a', '0', '-0', '+0', '7', '-7', '+7', '007', '-007', '123', '1_000', '1__0', '_1', '1_',
	'9223372036854775807', '9223372036854775808', '-9223372036854775809', '0x1f', '0XFF', '-0x1f',
	'0x_ff', '0xDEAD_BEEF', '0x', '0b101', '-0b1', '0o17', '0B1_0', '0b2', '1.5', '-1.5', '+.5', '.5',
	'1.', '1e5', '1E-5', '1e+5', 'e5', 'e-1', '.e1', '1e', '1e05', '01.5', '1_e5', '1e_5', '1._5',
	'1.50', '2026-10-25', '2026-02-30', '2026-10-25T00:00:00Z', '2026-10-25T10:00:00.500+02:00',
	'2026-10-25T10:00:00', '2026-10-25T', '07:32:00', '07:32:00.25', '24:00:00', '10:30', '1h30m',
	'100ms', '3mo', '1y', '2w', '1y2h', '5mph', '-1h', '+3d', 'P1D', 'PT1H', 'Z', 'T', 'inf', 'nan',
	'NaN', 'a b', '1 2', ' 1', 'abc', 'SKU-100', 'x-y+z', 'héllo', 'a/b', 'a:b', '-', '+', '.', '-.',
	'--1', '-a', '+e5', '-e5', '.x', ':x y']

const p6_fuzz_alpha = 'abtrufalsenmohdwyszTZPeE0123456789+-_.: '.bytes()

fn test_would_autotype_answers_as_before_p6() {
	mut samples := p6_shapes.clone()
	// a deterministic 10,000-run corpus: runs of 1..24 bytes over the bytes every shape reads,
	// and each shape with one byte changed, dropped or doubled
	mut x := u64(0x9e3779b97f4a7c15)
	for samples.len < p6_shapes.len + 10000 {
		x = x * 6364136223846793005 + 1442695040888963407
		if x >> 60 < 6 {
			base := p6_shapes[int((x >> 20) % u64(p6_shapes.len))]
			if base.len == 0 { continue }
			mut b := base.bytes()
			at := int((x >> 8) % u64(b.len))
			c := p6_fuzz_alpha[int((x >> 40) % u64(p6_fuzz_alpha.len))]
			match int((x >> 33) % 3) {
				0 { b[at] = c }
				1 { b.delete(at) }
				else { b.insert(at, b[at]) }
			}
			samples << b.bytestr()
			continue
		}
		n := 1 + int((x >> 16) % 24)
		mut b := []u8{len: n}
		for i in 0 .. n {
			x = x * 6364136223846793005 + 1442695040888963407
			b[i] = p6_fuzz_alpha[int((x >> 33) % u64(p6_fuzz_alpha.len))]
		}
		samples << b.bytestr()
	}
	// step 2: runs led by a digit, a sign or '.', up to 300 bytes, over every byte a shape reads
	// plus hex and base64 letters — and the long typed runs a one-pass scan must still say yes to
	alpha2 := '0123456789abcdefABCDEF+/=_-.eETZ:xXbBoOnsumhdwyP '.bytes()
	lead := '0123456789+-.'.bytes()
	for _ in 0 .. 4000 {
		x = x * 6364136223846793005 + 1442695040888963407
		n := 1 + int((x >> 16) % 300)
		mut b := []u8{len: n}
		b[0] = lead[int((x >> 40) % u64(lead.len))]
		// a run of the typed bytes first, of a random length, then any byte
		x = x * 6364136223846793005 + 1442695040888963407
		clean := int((x >> 20) % u64(n + 1))
		for i in 1 .. n {
			x = x * 6364136223846793005 + 1442695040888963407
			b[i] = if i < clean { lead[int((x >> 33) % 10)] } else { alpha2[int((x >> 33) % u64(alpha2.len))] }
		}
		samples << b.bytestr()
	}
	samples << ['1'.repeat(500), '-' + '7'.repeat(300), '1_0'.repeat(100), '1.' + '5'.repeat(400),
		'1' + '0'.repeat(200) + 'e5', '2026-10-25T10:00:00.' + '1'.repeat(300) + 'Z',
		'2026-10-25T10:00:00.' + '1'.repeat(300) + '+02:00', '07:32:00.' + '9'.repeat(200),
		'1h'.repeat(200), '-' + '1ms'.repeat(100), '1mo'.repeat(50), '0b' + '1'.repeat(62),
		'0o' + '7_7'.repeat(10), '0x' + 'f'.repeat(300), '-0x' + 'z'.repeat(40), '.' + '5'.repeat(300),
		'0123456789abcdef'.repeat(64), '9' + 'Zm9vYmFyYmF6cXV4'.repeat(64)]
	mut yes := 0
	for s in samples {
		want := p6_would_autotype_before(s)
		assert cx_would_autotype(s) == want, 'cx_would_autotype(${s}) is ${!want}, before ${want}'
		if want { yes++ }
	}
	// the corpus reaches both answers, not one
	assert yes > 500, 'only ${yes} of ${samples.len} samples autotype'
	assert samples.len - yes > 8000
}

// p6_ns_a_call is the least of up to 7 rounds of `calls` calls, in ns a call; rounds stop once
// they have taken 300 ms together, so a slow (red) arm reads in one or two rounds
fn p6_ns_a_call(s string, calls int) i64 {
	mut best := i64(0)
	mut spent := i64(0)
	for round in 0 .. 7 {
		mut n := 0
		t0 := time.sys_mono_now()
		for _ in 0 .. calls {
			if cx_would_autotype(s) { n++ }
		}
		dt := i64(time.sys_mono_now() - t0)
		assert n == 0
		if round == 0 || dt < best { best = dt }
		spent += dt
		if spent > 300_000_000 { break }
	}
	return best / calls
}

// p6_run is `pattern` repeated to exactly `size` bytes
fn p6_run(pattern string, size int) string {
	mut b := []u8{len: size}
	for i in 0 .. size {
		b[i] = pattern[i % pattern.len]
	}
	return b.bytestr()
}

// step 2 (design-connector88k 13:02, QUAL-1): the cost of a call is flat in the run's length at 1 KB,
// 8 KB and 64 KB — for a letter-led run, a digit-led hex digest and a digit-led base64 run, each
// within 2x of the same kind at 16 B, with 25 ns of floor: a call of a few ns reads the box's noise
// (a letter-led call read 13 ns against 6 on a loaded box), while one walk of 1 KB is thousands
fn test_would_autotype_cost_is_flat_in_a_letter_led_run_p6() {
	kinds := {
		'letter-led': 'abcdefghijklmnop'
		'hex':        '0123456789abcdef'
		'base64':     '9Zm9vYmFyYmF6cXV4'
	}
	mut over := []string{}
	for kind, pattern in kinds {
		ns16 := p6_ns_a_call(p6_run(pattern, 16), 20000)
		floor := if ns16 < 25 { i64(25) } else { ns16 }
		for size in [1024, 8192, 65536] {
			ns := p6_ns_a_call(p6_run(pattern, size), 20000)
			println('P6 ${kind} ${size} B ${ns} ns a call vs 16 B ${ns16} ns')
			if ns > 2 * floor {
				over << '${kind} ${size} B ${ns} ns vs 16 B ${ns16} ns'
			}
		}
	}
	assert over.len == 0, over.join('; ')
}
