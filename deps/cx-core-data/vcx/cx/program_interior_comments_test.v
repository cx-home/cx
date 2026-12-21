module cx

// #1320 wave 2 — INTERIOR comments, which 1320-B declined because a form's
// canonical text was a single line and the comment had nowhere to sit. The
// width-bounded layout (#1058 T1.2) creates the lines, so the boundary moves;
// the fail-closed guarantee does not.
//
// Every input here is deliberately NON-CANONICAL (doubled spaces), because
// comparing `fmt_source(src)` to `src` on already-canonical text cannot tell
// "formatted correctly" from "declined" — both answer `src`. That trap cost
// hours in #1318/#1320 and I reproduced it once already this campaign.

fn fmt(src string) string {
	return fmt_source(src) or { panic('fmt: ${err}') }
}

fn comment_count(s string) int {
	mut n := 0
	for line in s.split('\n') {
		t := line.trim_space()
		if t.starts_with('#') || t.contains('  #') {
			n++
		}
	}
	return n
}

// A standalone interior comment takes its own line, at the indent of the form
// it introduces.
fn test_a_standalone_interior_comment_gets_its_own_line() {
	src := "[?if [< \$counter 2]\n  # the small case\n  [then 'the first branch']\n  [else 'the second branch, which is longer']]\n"
	out := fmt(src)
	assert out.contains('# the small case'), 'the comment was DROPPED: ${out}'
	lines := out.split('\n')
	mut idx := -1
	for i, l in lines {
		if l.trim_space() == '# the small case' {
			idx = i
		}
	}
	assert idx >= 0, 'not on its own line:\n${out}'
	assert lines[idx + 1].contains('[then'), 'comment must introduce the form it preceded:\n${out}'
}

// A comment that TRAILED code stays on that code's line (1320-B's rule, which
// the layout must not quietly re-point).
fn test_a_trailing_interior_comment_stays_on_its_line() {
	src := "[?if [< \$counter 2]\n  [then 'the first branch']  # why zero\n  [else 'the second branch, which is longer']]\n"
	out := fmt(src)
	assert out.contains('# why zero'), 'the comment was DROPPED: ${out}'
	for l in out.split('\n') {
		if l.contains('# why zero') {
			assert l.contains('[then'), 'a trailing comment was promoted off its line: |${l}|'
			return
		}
	}
	assert false, 'comment not found:\n${out}'
}

// A comment occupies a line, so a form that would otherwise FIT must break —
// that is what the ruling means by "a comment forces a line break".
fn test_a_comment_forces_a_break_in_a_form_that_would_fit() {
	src := "[?if [< \$n 2]\n  # forced\n  [then 0]\n  [else 1]]\n"
	out := fmt(src)
	assert out.contains('\n'), 'must not collapse to one line:\n${out}'
	assert out.contains('# forced'), 'the comment was DROPPED: ${out}'
	// The flat form is only 32 columns, so nothing but the comment can be
	// forcing this break.
	assert program_node_to_source((parse_program(src) or { panic(err) }).body).len < 40
}

// THE GUARANTEE: a comment the layout cannot place leaves the file untouched.
// A leaf has no break site inside it, so this is the honest no-op case.
fn test_a_comment_inside_a_leaf_fails_closed() {
	src := "[?let [= \$x  [$very:long:callable:name  'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'  # inner\n  ]]  \$x]\n"
	out := fmt(src)
	assert out == src.trim_right('\n'), 'expected fail-closed, got:\n${out}'
}

// A `[?def]`'s clause region is VERBATIM source (RULED 1318-A), so the layout
// must not reach into it — a comment there fails the file closed rather than
// being relocated out of bytes whose model is the bytes.
fn test_a_comment_in_a_def_clause_region_fails_closed() {
	src := "[?def f  [returns int]  # pinned\n  (\$n)  [+ \$n 1]]\n"
	out := fmt(src)
	assert out == src.trim_right('\n'), 'expected fail-closed, got:\n${out}'
}

// The lossless-for-comments guarantee, asserted directly: no comment is lost
// and none is invented, whatever the layout did with the lines.
fn test_the_comment_inventory_is_preserved() {
	for src in [
		"[?if [< \$counter 2]\n  # one\n  [then 'the first branch']\n  # two\n  [else 'the second branch, longer']]\n",
		"[?for [in \$x (1, 2, 3)]\n  # the guard\n  [where [> \$x 1]]\n  [yield [* \$x \$x \$x \$x \$x]]]\n",
	] {
		out := fmt(src)
		assert program_comment_texts(out) == program_comment_texts(src), 'inventory moved:\n${out}'
	}
}

// §7 idempotence, through the public entry, on comment-bearing input.
fn test_interior_comment_output_is_a_fixed_point() {
	src := "[?if [< \$counter 2]\n  # note\n  [then 'the first branch']\n  [else 'the second branch, which is longer']]\n"
	once := fmt(src)
	twice := fmt(once + '\n')
	assert twice == once, 'not a fixed point:\n--- once ---\n${once}\n--- twice ---\n${twice}'
}

// #1348 — the §7 idempotence verification is a SECOND full format pass, and
// it was running on every file because the guard compared a right-trimmed
// candidate against an untrimmed source. Measured at 41% of `cx fmt`'s cost.
//
// Pinned as a predicate rather than as a timing: which path a run took is
// otherwise observable only by measuring it, and a timing assertion under the
// -j12 suite storm is a flake waiting to happen.
fn test_fmt_idempotence_check_skips_unchanged_input() {
	// THE BUG: identical content, newline-terminated. `out` is trimmed by
	// `fmt_source`, so this compared unequal and re-formatted the whole file.
	assert !fmt_needs_idempotence_check('[a 1]', '[a 1]\n')
	// …and with the trailing newlines the trim actually removes several of.
	assert !fmt_needs_idempotence_check('[a 1]', '[a 1]\n\n\n')
	// the already-trimmed case, which worked before and must keep working
	assert !fmt_needs_idempotence_check('[a 1]', '[a 1]')

	// A REAL change still gets verified — this is the half that must not be
	// lost, because #1319's oscillating shape is the reason §7 is checked at
	// all rather than assumed.
	assert fmt_needs_idempotence_check('[a 1]', '[a  1]\n')
	assert fmt_needs_idempotence_check('[a 1]', '[b 1]\n')
	// a change that is ONLY in leading whitespace is still a change
	assert fmt_needs_idempotence_check('[a 1]', '  [a 1]\n')
	// an empty candidate from non-empty source is a change
	assert fmt_needs_idempotence_check('', '[a 1]\n')
}

// ── #1058 T1.9 (RULED 1058-T1.9-a) — comments INSIDE a `[?def]` body ─────────
//
// #1320's note said a def-interior comment lives in the module directive's raw
// span and is preserved by that span being copied verbatim. Neither half was
// true: the lexer records every comment it skips, and a def body is re-parsed
// and re-emitted, not copied. What declined the file was an OFFSET mismatch —
// body spans were body-relative, the inventory file-absolute — so no comment
// could ever meet a break site. Inputs are non-canonical (doubled spaces) for
// the reason stated at the top of this file.

const def_edges_src = '[?def f (\$n)\n  # first\n  [= \$a  [+ \$n 1]]\n  # between\n  [* \$a  2]  # trailing-same\n  # trailing-own\n]\n'

// The four edge shapes the ruling names: first line of the body, between two
// statements, trailing the last statement on its line, and trailing on a line
// of its own. All four are placed, at the body's indent, and the head takes its
// own line when a comment opens the body.
fn test_def_body_edge_comments_are_placed() {
	out := fmt(def_edges_src)
	assert out != def_edges_src.trim_right('\n'), 'the def-interior class still DECLINES:\n${out}'
	assert program_comment_texts(out) == program_comment_texts(def_edges_src), 'inventory moved:\n${out}'
	lines := out.split('\n')
	assert lines[0] == '[?def f (\$n)', 'the head takes its own line when a comment opens the body: |${lines[0]}|'
	assert lines[1] == '  # first', '|${lines[1]}|'
	assert lines[2] == '  [= \$a [+ \$n 1]]', 'first statement at the body indent: |${lines[2]}|'
	assert lines[3] == '  # between', 'a between-statements comment aligns with the statements: |${lines[3]}|'
	assert lines[4] == '  [* \$a 2]  # trailing-same', 'a same-line trailing comment stays on its statement: |${lines[4]}|'
	assert lines[5] == '  # trailing-own', '|${lines[5]}|'
	assert lines[6] == ']', 'the closer stands at the def indent: |${lines[6]}|'
	// meaning unchanged
	got := parse_program(out) or { panic('def output does not re-parse:\n${out}\n${err}') }
	want := parse_program(def_edges_src) or { panic(err) }
	assert program_node_to_source(got.body) == program_node_to_source(want.body)
}

// A def whose only body statement fits on the head line keeps hanging there
// (Rule 2 is unchanged) — a comment INSIDE that statement is placed by the
// statement's own break sites, which the def now reaches because a pending
// comment before its end forces the break.
fn test_a_comment_inside_a_def_body_form_forces_the_def_to_break() {
	src := '[?def g (\$n)  [?if [< \$n 2]\n    # the small case\n    [then 0]\n    [else 1]]]\n'
	out := fmt(src)
	assert out.contains('# the small case'), 'DROPPED or declined:\n${out}'
	assert out.starts_with('[?def g (\$n) [?if [< \$n 2]'), 'the single statement hangs on the head line:\n${out}'
	assert program_comment_texts(out) == program_comment_texts(src)
}

// Rebasing composes: a def inside a def body carries its own absolute offset
// through the enclosing body's base.
fn test_a_comment_inside_a_nested_def_is_placed() {
	src := '[?def outer (\$n)\n  # outer first\n  [?def inner (\$m)\n    # inner first\n    [+ \$m  1]]\n  [inner  \$n]]\n'
	out := fmt(src)
	assert out.contains('# outer first') && out.contains('# inner first'), 'a nested def comment was lost:\n${out}'
	assert program_comment_texts(out) == program_comment_texts(src), 'inventory moved:\n${out}'
	got := parse_program(out) or { panic('nested def output does not re-parse:\n${out}\n${err}') }
	want := parse_program(src) or { panic(err) }
	assert program_node_to_source(got.body) == program_node_to_source(want.body)
}

// §7 on the new class: the formatted def is its own fixed point.
fn test_def_body_comment_output_is_a_fixed_point() {
	once := fmt(def_edges_src)
	twice := fmt(once + '\n')
	assert twice == once, 'not a fixed point:\n--- once ---\n${once}\n--- twice ---\n${twice}'
}

// THE GUARANTEE, inside a def: a comment the layout cannot place leaves the
// whole file untouched — never a file with the comment gone. RULED: FMT-2
// gave the map literal its break site after an entry's comma, so the shape
// that used to prove this (a comment between two map entries) now FORMATS
// (fmt-037); the one a map still cannot place is a comment before its FIRST
// entry, since an entry never breaks inside itself.
fn test_an_unplaceable_def_body_comment_fails_closed() {
	src := '[?def h (\$x)  {  # lead\n    a: 1, b: 2}]\n'
	out := fmt(src)
	assert out == src.trim_right('\n'), 'expected fail-closed, got:\n${out}'
	placed := fmt('[?def h (\$x)  {a: 1,  # inner\n    b: 2}]\n')
	assert placed == '[?def h (\$x) {a: 1,  # inner\n              b: 2}]', 'FMT-2: the entry break site takes the comment:\n${placed}'
}

// #1436 (residue 3, RULED: FMT-2's page) — the CXER0301 refusal names the
// comment the layout could NOT place and why, not merely the file's first
// interior comment. Here the first interior comment (`# placed`) is one the
// layout places; the one before a map's first entry is not, since an entry
// never breaks inside itself.
fn test_the_decline_names_the_comment_it_could_not_place() {
	src := "[?let [= \$a [\$f 1  # placed\n  ]] [= \$m {  # lead\n  a: 1, b: 2}] \$m]\n"
	o := fmt_source_outcome(src) or { panic('fmt: ${err}') }
	assert o.text.trim_right('\n') == src.trim_right('\n'), 'expected the source unchanged, got:\n${o.text}'
	mut msg := ''
	if r := o.refusal {
		msg = r.message
	}
	assert msg.contains('CXER0301'), 'expected a CXER0301 decline, got: "${msg}"'
	assert msg.contains('comment `# lead` at line 2'), 'the refusal must name the unplaced comment: "${msg}"'
	assert msg.contains('before the first entry of the map literal'), 'the refusal must say why: "${msg}"'
}
