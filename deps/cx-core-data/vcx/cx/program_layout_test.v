module cx

// program_layout_test.v — the #1058 T1.2 width-bounded layout.
//
// These live INSIDE `module cx` because the layout entry is private: the
// public surface is `cx fmt` / `fmt_source`, and a test that could only reach
// the layout through the CLI could not pin rule 3 (glued closers) against the
// flat form it replaces.

fn laid(src string, width int) string {
	prog := parse_program(src) or { panic('parse: ${err}') }
	return layout_program_source(prog.body, width)
}

// The canonical form is this emitter at width = unbounded, and that is the
// load-bearing property of the whole design: nothing fits-checks when nothing
// can overflow, so `program_node_to_source` must be byte-identical to the
// unbounded layout for every shape.
fn test_unbounded_layout_is_the_canonical_form() {
	for src in [
		'[?let [= $n 5] [?if [< $n 2] [then 0] [else [+ $n [* $n 2]]]]]',
		'[?def f ($n) [?if [< $n 2] [then 0] [else [+ [$f [- $n 1]] [$f [- $n 2]]]]]]',
		'[?for [in $x (1, 2, 3)] [yield [* $x $x]]]',
		'[record a=1 b="two" c=[nested [deep [deeper 3]]]]',
		'[$strings:join (1, 2, 3) ", "]',
		'{a: 1, b: 2, c: [1, 2, 3]}',
		'[+ 1 2]/x',
	] {
		prog := parse_program(src) or { panic('parse ${src}: ${err}') }
		canon := program_node_to_source(prog.body)
		assert layout_program_source(prog.body, 0) == canon, 'width 0 must be the canonical form for ${src}'
		assert layout_program_source(prog.body, -1) == canon, 'a negative width must be the canonical form for ${src}'
	}
}

// Rule 1: a form that fits is emitted flat, at any width it fits in.
fn test_a_form_that_fits_is_flat() {
	src := '[?if [< $n 2] [then 0] [else 1]]'
	assert laid(src, 80) == '[?if [< $n 2] [then 0] [else 1]]'
}

// Rules 2 + 3: head and first slot hang on the open line; every later slot
// gets its own line at indent + 2; the closer run is GLUED to the last slot.
fn test_an_overlong_form_hangs_and_glues_its_closers() {
	src := '[?if [< $counter 2] [then "the first branch"] [else "the second branch, which is longer"]]'
	out := laid(src, 40)
	lines := out.split('\n')
	assert lines.len == 3, 'expected three lines, got ${lines.len}:\n${out}'
	assert lines[0] == '[?if [< $counter 2]', 'head + first slot hang: ${lines[0]}'
	// The canonical string quote is `'` (canonical.md §2.4 / cx_choose_quote),
	// so the layout's own output carries it — the layout moves whitespace and
	// nothing else.
	assert lines[1] == "  [then 'the first branch']", 'slot 2 at indent 2: ${lines[1]}'
	assert lines[2] == "  [else 'the second branch, which is longer']]", 'closer glued: ${lines[2]}'
	// Rule 3 restated as the property that matters: no line is only closers.
	for l in lines {
		assert l.trim_space().trim(']') != '' || l.trim_space() == '', 'dangling closer line: ${l}'
	}
	// It still means the same thing.
	assert program_node_to_source((parse_program(out) or { panic(err) }).body) == program_node_to_source((parse_program(src) or {
		panic(err)
	}).body)
}

// A depth-8 nest with a long closer run costs ONE line for the closers, not
// eight — the reason #1058's measured bracket density is a layout problem.
fn test_a_deep_nest_costs_one_closer_line() {
	src := '[a [b [c [d [e [f [g [h "the innermost value, which is long enough to force a break"]]]]]]]]'
	out := laid(src, 40)
	assert out.ends_with(']]]]]]]]'), 'the closer run stays glued:\n${out}'
	for l in out.split('\n') {
		assert l.trim_space() != ']', 'a line of nothing but a closer:\n${out}'
	}
}

// A `(…)` sequence literal is how CX spells a STATEMENT SEQUENCE
// (`[else ([$cry …], [?for …], [$cry …])]` is a block, not a data aggregate),
// so it breaks — on the comma, written at the end of the line it already
// ended. A comma is a token, so ending a line on one re-parses.
fn test_a_comma_separated_sequence_breaks_on_the_comma() {
	src := '[?let [= $xs (100, 200, 300, 400, 500, 600, 700, 800, 900, 1000, 1100)] $xs]'
	out := laid(src, 30)
	assert out.contains('(100,\n'), 'the comma must stay at the end of its line:\n${out}'
	assert !out.contains('\n      ,'), 'a leading comma:\n${out}'
	got := parse_program(out) or { panic('does not re-parse:\n${out}\n${err}') }
	want := parse_program(src) or { panic(err) }
	assert program_node_to_source(got.body) == program_node_to_source(want.body), 'meaning changed:\n${out}'
}

// RULED: FMT-2 — a map literal's inter-entry gap `, key: ` is a break site
// AFTER the comma: the following entry is aligned under the first entry after
// `{`, and an entry never breaks inside itself (`key: value` stays one line).
// The data lane's emitter is untouched (RULED 1058-T1.2-b). Before FMT-2 this
// test pinned the map flat.
fn test_an_over_wide_map_literal_breaks_after_each_entry() {
	src := '[?let [= \$m {alpha: 100, bravo: 200, charlie: 300, delta: 400, echo: 500}] \$m]'
	out := laid(src, 30)
	assert out.contains('{alpha: 100,\n'), 'FMT-2: the map breaks after its first entry:\n${out}'
	for entry in ['bravo: 200,', 'charlie: 300,', 'delta: 400,', 'echo: 500}'] {
		assert out.contains(entry), 'an entry broke inside itself or went missing (${entry}):\n${out}'
	}
	mut col := -1
	for line in out.split('\n') {
		if i := line.index('{alpha') {
			col = i + 1
		}
	}
	assert col > 0, 'the map is gone:\n${out}'
	assert out.contains('\n' + ' '.repeat(col) + 'bravo: 200,'), 'the entries align under the first:\n${out}'
}

// Byte-adjacency is safe BY CONSTRUCTION — the parts that must stay glued
// carry no space for the layout to replace. Pinned anyway, because a
// regression here is a silently unformattable file rather than a crash.
fn test_glued_constructs_are_never_split() {
	for src in [
		'[?let [= $v [count::int 42]] [$some:very-long-callable-name $v $v $v $v $v $v]]',
		'[?let [= $r [record id::i64=9007199254740993]] [$another:long-callable $r $r $r $r]]',
		'[?let [= $q [+ 1 2]/x] [$yet:another-long-callable-name $q $q $q $q $q $q $q]]',
	] {
		out := laid(src, 24)
		assert !out.contains('::\n') && !out.contains('::  '), 'a `::` ascription was split:\n${out}'
		assert !out.contains(']/\n') && !out.contains('/\n'), 'a path step was split:\n${out}'
		// The real test: it re-parses to the same program.
		got := parse_program(out) or { panic('laid-out text does not re-parse:\n${out}\n${err}') }
		want := parse_program(src) or { panic(err) }
		assert program_node_to_source(got.body) == program_node_to_source(want.body), 'meaning changed:\n${out}'
	}
}

// A `[?def]` body is ~all of the code in a def-bearing file (94% of real CX
// source by bytes), and it reaches the layout only because the module
// directive emits into the CALLER's buffer — a nested builder would record
// offsets into a buffer that is copied elsewhere.
fn test_a_def_body_lays_out() {
	src := '[?def compute ($n) [?if [< $n 2] [then 0] [else [+ [$compute [- $n 1]] [$compute [- $n 2]]]]]]'
	out := laid(src, 50)
	assert out.contains('\n'), 'the def body must break:\n${out}'
	assert out.starts_with('[?def compute ($n)'), 'the def head stays intact: ${out}'
	got := parse_program(out) or { panic('def layout does not re-parse:\n${out}\n${err}') }
	want := parse_program(src) or { panic(err) }
	assert program_node_to_source(got.body) == program_node_to_source(want.body)
}

// A def whose clause region is verbatim source must keep it byte for byte
// (RULED 1318-A) — the layout may not reach inside it.
fn test_a_def_clause_region_is_untouched() {
	src := '[?def guarded [returns int] [effects pure] (\$n) [+ \$n \$n \$n \$n \$n \$n \$n \$n \$n]]'
	out := laid(src, 30)
	assert out.contains('[returns int] [effects pure]'), 'the clause region must be verbatim:\n${out}'
}

// §7 idempotence, at the layout level rather than through fmt_source: the
// layout is a function of the AST alone, so re-laying out its own output has
// to be a no-op.
fn test_the_layout_is_a_fixed_point() {
	for src in [
		'[?if [< $counter 2] [then "the first branch"] [else "the second branch, longer"]]',
		'[?def f ($n) [?if [< $n 2] [then 0] [else [+ [$f [- $n 1]] [$f [- $n 2]]]]]]',
		'[a [b [c [d [e [f [g [h "the innermost value, long enough to break"]]]]]]]]',
	] {
		once := laid(src, 40)
		twice := laid(once, 40)
		assert twice == once, 'not a fixed point:\n--- once ---\n${once}\n--- twice ---\n${twice}'
	}
}

// Rule 4's consequence: no line runs past the bound unless one unbreakable
// token does. A `[?str]` template is a single string literal, so it is the
// honest example of the exception.
fn test_lines_stay_within_the_bound() {
	src := '[?let [= $a 1] [?let [= $b 2] [?let [= $c 3] [$compute:something $a $b $c $a $b $c]]]]'
	out := laid(src, 40)
	for l in out.split('\n') {
		if l.trim_space().split(' ').len > 1 {
			assert l.len <= 40, 'line over the bound with more than one token:\n${l}\n(in)\n${out}'
		}
	}
}
