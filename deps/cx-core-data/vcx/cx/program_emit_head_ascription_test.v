module cx

// The element-level glued `::T` head annotation, #1341.
//
// `emit_construction_attr` already emitted the ATTRIBUTE-level ascription and
// an attribute ascription round-tripped; the ELEMENT-level one had no lane, so
// `[count::int 42]` canonicalized to `[count 42]` — for `::i64` a real meaning
// change, since the D3 annotation is what selects the width — and
// `prog_shape_of` fingerprints `data_type`, which made `cx fmt` decline the
// whole file rather than corrupt it.

fn round_trips(src string) (string, bool) {
	prog := parse_program(src) or { return 'parse: ${err}', false }
	canon := program_node_to_source(prog.body)
	again := parse_program(canon) or { return 'canon does not re-parse: ${canon}: ${err}', false }
	return canon, program_node_to_source(again.body) == canon
		&& prog_shape_of(again) == prog_shape_of(prog)
}

fn test_an_element_head_ascription_survives_the_canonical_form() {
	for src in [
		'[?let [= $x [count::int 42]] $x]',
		'[?let [= $x [id::i64 9007199254740993]] $x]',
		'[?let [= $x [tags::string[] ("a", "b")]] $x]',
		'[?let [= $x [xs::[] (1, 2)]] $x]',
	] {
		canon, ok := round_trips(src)
		assert ok, 'not a fixed point / shape moved for ${src}: ${canon}'
		assert canon.contains('::'), 'the head ascription was DROPPED from ${src}: ${canon}'
	}
}

// The five files this fixed in the checkout all carry the same shape; the
// attribute form is the control that already worked, pinned so a future change
// to one lane cannot quietly take the other with it.
fn test_the_attribute_ascription_still_round_trips() {
	canon, ok := round_trips('[?let [= $r [rec id::i64=1]] $r]')
	assert ok, 'attribute ascription regressed: ${canon}'
	assert canon.contains('id::i64=1'), canon
}

// `cx fmt` on a file whose only blocker was this must now format it.
fn test_fmt_no_longer_declines_a_head_ascription_file() {
	src := '[?let [= $x  [count::int   42]]  $x]\n'
	out := fmt_source(src) or { panic('fmt: ${err}') }
	assert out != src.trim_right('\n'), 'still a no-op: ${out}'
	assert out.contains('count::int'), 'the ascription must survive: ${out}'
	assert out == '[?let [= $x [count::int 42]] $x]', out
}

// ── canonical.md §2.5's integer image, RULED 1058-Q2 ───────────────────────
//
// Every case below is a PROGRAM position — a `[?let]` binding, a sequence
// element, a call argument. That distinction is the whole point and I got it
// wrong first: `[hash::bytes 0x3a7bd3e2]` was ALREADY formatting before this
// change, because `fmt_source_lane` tries the DATA candidate first and the
// data emitter copies the number token verbatim. Testing that shape would
// have asserted nothing about the program emitter.
//
// And the input carries DOUBLED SPACES, because comparing `fmt_source(src)`
// to `src` on already-canonical text cannot tell "formatted correctly" from
// "declined" — both answer `src`. Only a lane that actually ran can collapse
// the spaces. The first version of this file made exactly that mistake, on
// the same day the #1318/#1320 record warned about it.

// Hex survives where the emitted image and the source token agree.
fn test_a_hex_integer_in_program_position_keeps_its_base() {
	for src, want in {
		'[?let [= $x  0x1f]  $x]':            '[?let [= $x 0x1f] $x]'
		'[?let [= $x  -0x1f]  $x]':           '[?let [= $x -0x1f] $x]'
		'[?for [in $i  (0x1f)]  [yield $i]]': '[?for [in $i (0x1f)] [yield $i]]'
		'[?let [= $x  [f  0x1f]]  $x]':       '[?let [= $x [f 0x1f]] $x]'
	} {
		out := fmt_source(src + '\n') or { panic('fmt ${src}: ${err}') }
		assert out != src, 'the lane DECLINED, so this probe says nothing: ${src}'
		assert out == want, 'got |${out}| want |${want}|'
	}
}

// The DECLARED LIMIT that remains after 1347-a, and it is a limit rather than
// an omission.
//
// `prog_shape_of` hashes `shape_src_image`, which is the raw
// `ProgramLiteral.src` for everything §2.5 lets the SOURCE decide and the
// canonical image for what it does not. Underscores are the second kind and
// now normalize (RULED 1347-a); the hex form is the first kind and is
// preserved by `cx_int_image`, so a hex token round-trips.
//
// UPPER-CASE hex was neither: §2.5 wants `0x1f`, the emitter wrote `0x1f`,
// and the fingerprint saw `0x1F` against the re-parse's `0x1f`, so the file
// failed closed — 1347-a's declared limit. cx-core-data#14's fmt sweep (RULED:
// 1566-c) lifted it: the fingerprint reads the hex digits case-folded, so the
// file now formats to its §2.5 image. This row is the day that landed.
fn test_upper_case_hex_formats_to_its_canonical_image() {
	src := '[?let [= $x  0x1F]  $x]' // upper-case digits; §2.5 wants 0x1f
	out := fmt_source(src + '\n') or { panic('fmt ${src}: ${err}') }
	assert out == '[?let [= $x 0x1f] $x]', 'expected the §2.5 image (#1347 lifted by cx-core-data#14) for ${src}, got: ${out}'
}

// A MALFORMED grouping is not a spelling to normalize, and `strip_underscores`
// (the Ring-0 rule) returns none for one, so the fingerprint keeps hashing the
// raw token and the lane stays fail-closed. Pinned because the fix's whole
// mechanism is that function's success path.
fn test_a_malformed_underscore_grouping_still_fails_closed() {
	for src in ['[?let [= $x  1__0]  $x]', '[?let [= $x  1_]  $x]'] {
		if out := fmt_source(src + '\n') {
			assert out == src, 'expected fail-closed for ${src}, got: ${out}'
		}
		// A refusal is also fail-closed: the token is not a number at all,
		// so the parse raises before any fingerprint is taken.
	}
}

// ── RULED 1347-a: the underscore rows this test used to hold ───────────────
//
// `1_000` and `0x1_f` were pinned here as fail-closed with the note "these
// rows fail the day that lands". That day is 1347-a. They now live in
// `conformance/fmt.cxd` fmt-028 / fmt-029 as FORMATTING cases, and the
// exception that keeps the change sound is fmt-031 — pinned from the V side
// below, because the reachability argument is what the ruling turns on and a
// fixture id alone does not carry it.
//
// The raw token IS the value under a TEXT-coercing ascription:
//
//   [note::string 1_000]   ->  '1_000'   five characters
//   [note::string 1000]    ->  '1000'    four
//   [rec n::string=1_000]  ->  n='1_000' the D3 attribute form too
//
// and the danger is REACHABLE, not theoretical. A comment-free file takes the
// DATA candidate, which copies a number token verbatim and preserves the value
// by accident; a comment-bearing one takes `program_source_with_comments`,
// whose candidate comes from the PROGRAM emitter and renders an int from
// `int_val`. Built with the ascription test removed, both inputs below format
// and their values silently become the four characters `1000` — measured, not
// inferred.
fn test_a_text_coercing_ascription_keeps_the_raw_token() {
	for src in [
		'[?let [= $x  [note::string  1_000]]  $x]  # note',
		'[?let [= $x  [rec n::string=1_000]]  $x]  # note',
		'[?let [= $x  [b::bytes  0x1_f]]  $x]  # note',
	] {
		out := fmt_source(src + '\n') or { panic('fmt ${src}: ${err}') }
		assert out == src, 'a text-coerced token must not be normalized: ${src} -> ${out}'
	}
}

// The other side of the same predicate: an ascription whose target normalizes
// the token anyway is NOT text-coercing and must format, or the exception
// would be satisfied by declining every ascribed file.
fn test_a_value_normalizing_ascription_formats() {
	for src, want in {
		'[?let [= $x  [n::decimal  1_000]]  $x]': '[?let [= $x [n::decimal 1000]] $x]'
		'[?let [= $x  [id::i64  1_000]]  $x]':    '[?let [= $x [id::i64 1000]] $x]'
		'[?let [= $x  [xs::[] (1_000, 2)]]  $x]': '[?let [= $x [xs::[] (1000, 2)]] $x]'
	} {
		out := fmt_source(src + '\n') or { panic('fmt ${src}: ${err}') }
		assert out != src, 'the lane DECLINED, so this probe says nothing: ${src}'
		assert out == want, 'got |${out}| want |${want}|'
	}
}

// An untyped attribute is governed by NO ascription — the element's head
// annotation coerces the BODY ([L25d]), never a sibling attribute — so it
// normalizes even inside an ascribed element.
fn test_an_untyped_attribute_under_an_ascribed_head_formats() {
	src := '[?let [= $x  [note::string  b=1_000  "s"]]  $x]  # note'
	out := fmt_source(src + '\n') or { panic('fmt: ${err}') }
	// The body's `"s"` re-quotes to `'s'` — canonical.md §2.4's quote choice,
	// unrelated to this change and measured rather than predicted.
	assert out == "[?let [= \$x [note::string b=1000 's']] \$x]  # note", out
}


// ── RULED: 1347-b — the float image and the decimal fingerprint ─────────────

// An exponent-spelled float formats to its §2.5 image AND re-parses as a FLOAT:
// the exponent is the kind's self-description, so this is the kind-preservation
// guarantee the ruling names (the property the refused (b) would have broken).
fn test_an_exponent_float_formats_and_stays_a_float() {
	out := fmt_source('[?let [= $x  1.10e0]  $x]\n') or { panic(err) }
	assert out == '[?let [= $x 1.1e0] $x]', 'got: ${out}'
	// The kind the emitted token re-parses as is decided by the number lexer:
	// `1.1e0` is a float; the image the refused (b) would have written, `1.1`,
	// is a DECIMAL — the collapse §2.5 forbids.
	lit := parse_number_literal(ProgramToken{ text: '1.1e0' }) or { panic(err) }
	assert lit.kind == .float_lit, 'the formatted literal re-typed to ${lit.kind}'
	assert lit.flt_val() == 1.1
	dec := parse_number_literal(ProgramToken{ text: '1.1' }) or { panic(err) }
	assert dec.kind == .decimal_lit
	// and the meaning is unchanged
	got := parse_program(out) or { panic(err) }
	want := parse_program('[?let [= $x 1.10e0] $x]') or { panic(err) }
	assert program_node_to_source(got.body) == program_node_to_source(want.body)
}

// The float emitter is the Ring-0 renderer: `1_000.5e0` → `1.0005e3`,
// `100.0e0` → `1.0e2`, `-0.0e0` keeps its sign (RULED 1353-b).
fn test_float_images_are_the_ring0_renderers() {
	out := fmt_source('[?let [= $x  1_000.5e0]  [= $y  100.0e0]  [= $z  -0.0e0]  [k $x $y $z]]\n') or { panic(err) }
	assert out == '[?let [= $x 1.0005e3] [= $y 1.0e2] [= $z -0.0e0] [k $x $y $z]]', 'got: ${out}'
}

// A decimal hashes its normalized image, so an underscored fixed-point literal
// formats, and the scale is untouched.
fn test_an_underscored_decimal_formats_with_its_scale_kept() {
	out := fmt_source('[?let [= $x  1_000.5]  [= $y  1.50]  [k $x $y]]\n') or { panic(err) }
	assert out == '[?let [= $x 1000.5] [= $y 1.50] [k $x $y]]', 'got: ${out}'
}

// Under a text-coercing ascription the raw float token is the value; the
// emitter's canonical image disagrees with it, and the file fails CLOSED —
// never `[note::string 1.1e0]`.
fn test_a_text_coercing_ascription_keeps_a_float_token() {
	src := '[?let [= $x  [note::string  1.10e0]]  $x]  # note\n'
	out := fmt_source(src) or { panic(err) }
	assert out == src.trim_right('\n'), 'the text-coerced float token was rewritten:\n${out}'
}

// program_literal_x_test.v — cx-core-data#71: a ProgramLiteral keeps its
// rarely-set fields in one side record (`x`), nil on the scalar and plain
// element literals a document read as a program is made of, so a literal is
// 216 bytes where it was 512. The same-named methods read the fields as the
// inline fields read; two literals compare by value whatever records they
// hold; a literal built from another with one field changed keeps the rest.

fn plx_items(src string) []ProgramNode {
	prog := parse_program(src) or { panic('parse: ${err}') }
	body := prog.body
	if body is ProgramLiteral {
		return body.items()
	}
	panic('not a literal: ${body.type_name()}')
}

fn test_program_literal_is_slim_and_plain_literals_carry_no_side_record() {
	assert sizeof(ProgramLiteral) <= 216
	items := plx_items('[rec id=1 name="Customer 1" total=7.50 [note "Line one"] [tag a]]')
	assert items.len > 0
	prog := parse_program('[rec id=1 name="Customer 1" total=7.50 [note "Line one"] [tag a]]') or {
		panic(err)
	}
	root := prog.body as ProgramLiteral
	assert isnil(root.x())
	for a in root.attrs() {
		v := a.value as ProgramLiteral
		assert isnil(v.x()), 'attr ${a.name} carries a side record'
	}
	assert root.keys().len == 0
	assert root.path().len == 0
	if _ := root.name_expr() {
		assert false, 'a named element answered a name_expr'
	}
}

fn test_side_record_fields_read_and_compare_by_value() {
	// a map literal's keys, a compact-step postfix and a glued ::T live in x
	m := parse_program('{a: 1, b: 2}') or { panic(err) }
	ml := m.body as ProgramLiteral
	assert ml.kind == .map_lit
	assert ml.keys() == ['a', 'b']
	assert !isnil(ml.x())
	// two parses of one text: distinct records, equal literals
	m2 := parse_program('{a: 1, b: 2}') or { panic(err) }
	ml2 := m2.body as ProgramLiteral
	assert voidptr(ml.x()) != voidptr(ml2.x)
	assert ml == ml2
	m3 := parse_program('{a: 1, c: 2}') or { panic(err) }
	assert ml != (m3.body as ProgramLiteral)
	// one field changed through xv(), the others kept
	changed := program_literal(ProgramLiteralFields{
		...ml.fields()
		x: program_literal_x(ProgramLiteralX{
			...ml.xv()
			data_type: 'int'
		})
	})
	assert changed.keys() == ['a', 'b']
	assert changed.data_type() == 'int'
	assert ml.data_type() == ''
	// every rare field empty: no record at all
	assert isnil(program_literal_x(ProgramLiteralX{}))
	assert program_literal(ProgramLiteralFields{
		kind: .string_lit
		str_val: 'x'
	}) == program_literal(ProgramLiteralFields{
		kind:    .string_lit
		str_val: 'x'
		x:       program_literal_x(ProgramLiteralX{})
	})
}
