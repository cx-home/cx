module cx

import time

// program_fmt_guard_test.v — the §1 TREE GUARD and the LOUD REFUSAL surface
// (RULED: 1384-a, 1391-a).
//
// WHY THESE ARE UNIT TESTS AND NOT FIXTURES. The guard's REFUSAL cannot be
// authored from the outside: once #1384's two causes are fixed there is no
// input that trips it, and an input that DID trip it would be a second open
// defect rather than a fixture. So the comparison is fed a FORGED mismatch
// directly — a (source, candidate) pair built by hand — which is the only way
// to grade a guard whose whole purpose is that nothing reaches it.
//
// The corpus half lives in `conformance/fmt.cxd` (fmt-045…fmt-057): the two
// #1384 repros byte-pinned, and one case per row of #1391's boundary table.

// ── The guard ACCEPTS what §2 grants the formatter ───────────────────────────
//
// This is the axis #1384's proposed-ruling comment got wrong, and the reason
// the ruling names the TREE and not the canonical data TEXT. A canonical-TEXT
// oracle refuses every one of these pairs; worker A measured it making
// `cx fmt` a no-op on 70 of 152 `.cx` sources, and re-measured at 469ec08e7
// over all 189 readable sources it refuses 96 — while the RAW AST-JSON
// projection refuses 103. Neither oracle is usable as it stands, which is why
// `fmt_tree_image` is the decision's list made executable rather than
// whatever an existing emitter prints.

// accepted asserts that the guard says nothing about this pair. It is a
// helper and not `== none` on the call because an option-returning call is
// unwrapped, never compared, and the `or`-block form is the one that reads
// the message back when the assertion fires.
fn accepted(src string, out string) string {
	if msg := fmt_tree_changed(src, out) {
		return msg
	}
	return ''
}

fn test_a_quote_change_is_not_a_tree_change() {
	assert accepted('[note "s"]', "[note 's']") == ''
}

fn test_an_integer_underscore_spelling_is_not_a_tree_change() {
	assert accepted('[rec b=1_000]', '[rec b=1000]') == ''
}

fn test_whitespace_and_layout_are_not_a_tree_change() {
	assert accepted('[server   host=a\n   [db   name=m]]', '[server host=a\n  [db name=m]\n]') == ''
}

fn test_an_input_with_no_data_reading_has_no_tree_to_preserve() {
	// The guard is conditioned on the input HAVING a data reading — a
	// document that does not parse as data takes the program lane untouched.
	assert accepted('[unclosed', '[whatever]') == ''
}

// The three normalizations the corpus measurement forced, each pinned from
// both sides. Numbers are from the sweep over all 189 readable `.cx` sources
// in this checkout at 469ec08e7: the raw AST-JSON projection refuses 103 of
// them, this one refuses 14.

// The whitespace step is pinned on `fmt_ws` DIRECTLY, not through a pair of
// documents: the data parser already collapses the whitespace inside an
// ordinary element body, so a document pair would pass with or without this
// normalization and prove nothing. What the step actually reaches is the text
// INSIDE a program directive's body, which the data reading carries with its
// layout intact — and that is 64 of the 103 files.
fn test_fmt_ws_collapses_and_trims_but_keeps_word_boundaries() {
	assert fmt_ws('a\n   b ') == 'a b'
	assert fmt_ws('  \n\t ') == ''
	assert fmt_ws('ab:c ©') == 'ab:c ©'
	// #1384 defect 1 survives the collapse: the space went INSIDE the run.
	assert fmt_ws('ab:c ©') != fmt_ws('ab :c ©')
}

// The ruling's own two examples of a granted spelling, folded INSIDE a text
// value — which is where they have to be applied, because the data reading
// does not always see an attribute where the program reading does.
fn test_the_two_granted_spellings_fold_inside_a_text_value() {
	assert fmt_text_image('b=1_000') == fmt_text_image('b=1000')
	assert fmt_text_image('[$concat " [" $m]') == fmt_text_image("[\$concat ' [' \$m]")
	// and neither fold reaches either #1384 shape
	assert fmt_text_image('ab:c ©') != fmt_text_image('ab :c ©')
	assert fmt_text_image(':string[] internal db cache') != fmt_text_image(':string')
}

fn test_an_underscore_that_is_not_between_digits_is_kept() {
	assert fmt_text_image('a_b') == 'a_b'
	assert fmt_text_image('_1') == '_1'
	assert fmt_text_image('1_') == '1_'
}

// The document `program_emit_head_ascription_test.v` formats, end to end: its
// `[note::string b=1_000 "s"]` reads as an element with dataType `string` and
// the TEXT children `b=1_000` and `s`, so the program lane's canonical
// `b=1000` is a change to a text VALUE and not to an attribute.
fn test_an_ascribed_head_with_an_underscored_attribute_is_not_a_tree_change() {
	src := '[?let [= \$x  [note::string  b=1_000  "s"]]  \$x]  # note'
	out := "[?let [= \$x [note::string b=1000 's']] \$x]  # note"
	assert accepted(src, out) == ''
}

fn test_a_whitespace_only_text_node_is_dropped_from_the_comparison() {
	items := [mk_text_node(TextNode{ value: ' \n  ' }), mk_text_node(TextNode{ value: 'x' })]
	assert fmt_tree_items(items).len == 1
}

fn test_a_quoted_text_run_is_the_same_node_as_the_bare_one() {
	// Bare-versus-quoted is the quoting axis the ruling grants outright, and
	// the same axis as `'` versus `"`. What is NOT granted is the node COUNT,
	// which is the case below this one.
	assert accepted('[p a b [em x] c d]', "[p 'a b ' [em x] ' c d']") == ''
}

fn test_one_text_node_becoming_two_is_still_refused_after_that() {
	// The narrowing above must not swallow #1384 defect 2: the same value
	// spread over two nodes with the separating space gone.
	if msg := fmt_tree_changed('[p abc. &#169;]', "[p 'abc.' &#169;]") {
		assert msg.contains('CXER0300')
	} else {
		assert false, 'the node COUNT change was swallowed by the quoting narrowing'
	}
}

// ── The guard REFUSES the two #1384 shapes ──────────────────────────────────

fn test_a_space_inserted_into_a_text_run_is_refused() {
	msg := fmt_tree_changed('[p ab:c &#169;]', '[p ab :c &#169;]') or {
		assert false, 'the guard accepted a text run that gained a space'
		return
	}
	assert msg.contains('CXER0300')
	assert msg.contains('formatting.md §1')
	assert msg.contains('/p[1]')
	assert msg.contains('ab:c')
	assert msg.contains('ab :c')
	assert !msg.contains('\n')
}

fn test_a_text_run_split_into_two_nodes_is_refused() {
	msg := fmt_tree_changed('[p abc. &#169;]', "[p 'abc.' &#169;]") or {
		assert false, 'the guard accepted a text run that became two nodes'
		return
	}
	assert msg.contains('CXER0300')
	assert msg.contains('/p[1]')
	assert !msg.contains('\n')
}

// ── The third shape the corpus carries, which the CAUSES do not reach ───────

fn test_a_space_at_a_bracket_boundary_is_refused() {
	// Measured at 469ec08e7 on `fixtures/bench/bench_{small,medium,large}.cx`:
	// `[tags :string[] internal db cache]` shipped as
	// `[tags :string [] internal db cache]` at exit 0, so the data reading's
	// one Text node `":string[] internal db cache"` became `":string"` plus
	// an empty array plus the rest. It is #1384 defect 1's class — a space
	// inserted INTO a text run — in a shape the glued-run rule cannot reach,
	// because `[` is a structural byte the run refuses to cross. The CAUSE is
	// not fixed here (it needs the emitter to know the atom and the `[]` were
	// glued, which is an AST change and outside 1384-a); the guard is what
	// makes it loud, which is 1384-a's stated purpose for everything the two
	// cause-fixes do not cover.
	msg := fmt_tree_changed('[tags :string[] internal db cache]', '[tags :string [] internal db cache]') or {
		assert false, 'the guard accepted a space inserted at a bracket boundary'
		return
	}
	assert msg.contains('CXER0300')
	assert msg.contains(':string[] internal db cache')
	assert !msg.contains('\n')
}

// ── The guard names the node, not the document ──────────────────────────────

fn test_an_attribute_value_change_is_named_by_attribute() {
	msg := fmt_tree_changed('[x a=1 b=2]', '[x a=1 b=3]') or {
		assert false, 'the guard accepted a changed attribute value'
		return
	}
	assert msg.contains('/x[1]/@b')
	assert msg.contains('"value":2')
	assert msg.contains('"value":3')
}

fn test_a_nested_element_change_is_named_at_its_depth() {
	msg := fmt_tree_changed('[a [b [c 1]]]', '[a [b [c 2]]]') or {
		assert false, 'the guard accepted a changed grandchild'
		return
	}
	assert msg.contains('/a[1]/b[1]/c[1]')
}

fn test_a_dropped_child_is_named_by_its_slot() {
	msg := fmt_tree_changed('[a [b] [c]]', '[a [b]]') or {
		assert false, 'the guard accepted a dropped child'
		return
	}
	assert msg.contains('(absent)')
}

fn test_an_output_that_stops_parsing_as_data_is_refused() {
	msg := fmt_tree_changed('[a 1]', '[a 1') or {
		assert false, 'the guard accepted an output with no data reading'
		return
	}
	assert msg.contains('CXER0300')
	assert !msg.contains('\n')
}

// ── The refusal reaches the caller ──────────────────────────────────────────

fn test_a_formatted_file_carries_no_refusal() {
	out := fmt_source_outcome('[a   x=1]') or {
		assert false, 'fmt_source_outcome errored on a well-formed file'
		return
	}
	assert out.text == '[a x=1]'
	if r := out.refusal {
		assert false, 'a formatted file carried a refusal: ${r.message}'
	}
}

fn test_a_decline_carries_its_code_and_its_locus() {
	// RULED 1058-T1.9-a's shape: a comment the layout has no line for, so the
	// whole file fails closed. Since FMT-2 a comment BETWEEN map entries has a
	// break site (fmt-037); one before a map's FIRST entry still has none.
	src := '[?def h (\$x)  {  # lead\n    a: 1, b: 2}]'
	out := fmt_source_outcome(src) or {
		assert false, 'fmt_source_outcome errored on the declining file'
		return
	}
	assert out.text == src
	refusal := out.refusal or {
		assert false, 'the decline was silent — no refusal reached the caller'
		return
	}
	assert refusal.code == 'cx-err:CXER0301'
	assert refusal.message.contains('cx fmt: declined')
	assert refusal.message.contains('CXER0301')
	assert refusal.message.contains('the source is unchanged')
	assert !refusal.message.contains('\n')
	// #1436 residue 3 — it names the comment it could not place, and why.
	assert refusal.message.contains('comment `# lead` at line 1'), refusal.message
	assert refusal.message.contains('before the first entry of the map literal'), refusal.message
}

// ── The #1391 lane fix, at the unit level ───────────────────────────────────

fn test_a_document_with_no_data_reading_still_formats() {
	// The acceptance test below the data candidate used to compare the input
	// with ITSELF whenever the data parse failed, blessing the source as "the
	// data format preserved meaning" — #1391's silent hole. A bracketed value
	// in ATTRIBUTE position is exactly that document.
	out := fmt_source_outcome('[x  total=[*  2  3]]') or {
		assert false, 'fmt_source_outcome errored'
		return
	}
	assert out.text == '[x total=[* 2 3]]'
	if r := out.refusal {
		assert false, 'the #1391 shape still declines: ${r.message}'
	}
}

// ── The one-line contract ───────────────────────────────────────────────────

fn test_fmt_clip_keeps_one_line_and_a_bound() {
	assert fmt_one_line('a\nb\tc') == 'a b c'
	long := 'x'.repeat(400)
	assert fmt_clip(long).len <= 164
	assert !fmt_clip('a\nb').contains('\n')
}

fn test_fmt_clip_never_cuts_a_rune_in_half() {
	// 300 copies of a 2-byte rune: a byte slice at 160 would land mid-rune.
	clipped := fmt_clip('é'.repeat(300))
	assert clipped.contains('…')
	assert clipped.runes().len <= 161
}

// ── The §7 certificate (RULED: 1433-a, 1433-b, 1433-c) ──────────────────────
//
// #1433 replaced the second FULL format — a whole extra lane over bytes the
// first lane had just produced, 45% of `cx fmt` on the 8k-record bench
// document — with a certificate the lane issues from verifications it has
// already made, redeemed by one data emit over the parse the §1 guard makes
// anyway. What is under test is the property #1330 shipped and the
// certificate now establishes, plus the one way a shortcut like this can be
// wrong: claiming a fixed point the full re-run would deny.

// fmt_settles is §7's `fmt(fmt(x)) == fmt(x)` for one document, through the
// public entry — the certificate included.
fn fmt_settles(src string) string {
	first := fmt_source(src) or { return 'ERR ${err.msg()}' }
	second := fmt_source(first) or { return 'ERR on the second pass: ${err.msg()}' }
	if first != second {
		return 'not a fixed point: ${fmt_clip(first)} → ${fmt_clip(second)}'
	}
	return ''
}

// fmt_certificate_agrees is the SOUNDNESS property: the certificate may only
// ever prove what the full re-run would also find. It runs both.
fn fmt_certificate_agrees(src string) string {
	lane := fmt_source_lane_verdict(src) or { return '' } // a lane error is not a verdict
	out := lane.text.trim_right('\n')
	if !fmt_needs_idempotence_check(out, src) {
		return ''
	}
	certified := fmt_certificate_holds(lane, fmt_data_reading(out))
	settled := fmt_source_lane(out) or { return '' }
	if certified && settled.trim_right('\n') != out {
		return 'the certificate claimed a fixed point the full re-run denies'
	}
	return ''
}

const fmt_fixed_point_corpus = [
	'[rec  id=1   name="a b"  total=7.50]', // the data lane
	'[records\n  [rec id=1 name="Customer 1" email="u1@example.com" total=7.50 status=on-time [note "Line one of the note for record 1"] [tags [tag a] [tag b] [tag c]]]\n  [rec id=2 name="Customer 2" email="u2@example.com" total=14.50 status=on-time [note "Line one of the note for record 2"] [tags [tag a] [tag b] [tag c]]]\n]', // the bench document's shape — the faithful program lane
	'[?let [= \$n 1] \$n]  # note', // the comment lane: no certificate
	'[x  total=[*  2  3]]', // #1391's shape: program surface the data grammar cannot read
	'[a]', // already canonical: neither guard runs
	'[p ab:c &#169;]',
	'[tags :string[] internal db cache]',
	'[note::string  1_000]',
]

fn test_every_lane_answer_is_its_own_fixed_point() {
	for src in fmt_fixed_point_corpus {
		assert fmt_settles(src) == '', 'on ${fmt_clip(src)}: ${fmt_settles(src)}'
	}
}

fn test_the_certificate_never_claims_what_the_re_run_denies() {
	for src in fmt_fixed_point_corpus {
		assert fmt_certificate_agrees(src) == '', 'on ${fmt_clip(src)}: ${fmt_certificate_agrees(src)}'
	}
}

fn test_the_bench_document_shape_is_certified_not_re_run() {
	// The fold is only a fold if it is TAKEN on the document #1433 is about.
	// This is the one assertion that would go quiet on a regression that
	// merely made the certificate unissuable — the timing would move and
	// nothing else would fail.
	src := fmt_fixed_point_corpus[1]
	lane := fmt_source_lane_verdict(src) or {
		assert false, 'the bench shape errored in the lane'
		return
	}
	out := lane.text.trim_right('\n')
	assert fmt_needs_idempotence_check(out, src)
	assert fmt_certificate_holds(lane, fmt_data_reading(out)), 'the bench shape fell back to the full §7 re-run'
}

fn test_the_comment_lane_issues_no_certificate() {
	// It cannot: its answer comes from `program_source_with_comments`, whose
	// re-run premises this file does not establish. The full re-run is what
	// settles §7 there, and the corpus test above proves it still does.
	lane := fmt_source_lane_verdict('[?let [= \$n 1] \$n]  # note') or {
		assert false, 'the comment lane errored'
		return
	}
	assert !lane.fp.ok
}

// ── #1648: the formatter's work is LINEAR in the record count ────────────────
//
// `cx fmt` on the perf ratchet's 8,000-record document (tooling.fmt_8k_ms,
// scripts/run_bench_json.cx's `fmt-bench-doc`) read 7.2 s against a 1.3 s
// floor, and the time was the PROGRAM reading: the element-body loop asked
// "is there a top-level comma before my `]`?" (§9 [L25c]) before EVERY item,
// and each answer re-scanned every token to the element's close — for the
// document's one 8,000-child element, O(n) per child, O(n²) per parse, and the
// faithful lane parses four times. Measured on the head (d7bb4b3ba) with this
// very shape: 1,000 records 36 ms, 8,000 records 1,450 ms per parse — 40× for
// 8× the records.
//
// The bound counts the WORK, not the wall time (#1648 refix, the red head
// 87699b217): a wall-time ratio read inside the post-merge `make -k -j28` run
// breached 10x on a load spike (18.1x, 1,323 ms vs 73 ms) with the reader
// linear. The work is the tokens the §9 [L25c] scan reads — the meter
// program_lookahead_tokens (program_parser.v) counts them in a `v test`
// build only. Every record has the same tokens whatever its number, so a
// linear reading of 8,000 records reads at most 8x the tokens of 1,000 plus
// the document's constant frame; the quadratic reading read ~64x (measured on
// the pre-fix reader, _gate_evidence/pipeline_fix87699 in cx-private). Both
// the program reading alone and the whole formatter are held; one wall-time
// reading is PRINTED for the perf ratchet's eyes and judges nothing.
fn fmt_bench_records(n int) string {
	mut sb := []string{cap: n + 2}
	sb << '[records'
	// every record is the same BYTES whatever its number (five-digit numerals,
	// 10001 …), so a scan metered in source bytes reads 8x for 8x the records
	// too (cx-core-data#34: the meter counts the byte scans as well)
	for j in 1 .. n + 1 {
		i := j + 10000
		sb << '  [rec id=${i} name="Customer ${i}" email="user${i}@example.com" total=${i}.50 status=on-time [note "Line one of the note for record ${i}"] [tags [tag a] [tag b] [tag c]]]'
	}
	sb << ']'
	return sb.join('\n') + '\n'
}

// comma_scan_tokens_of answers the tokens the §9 [L25c] scan read while `f`
// ran, and that `f` answered true.
fn comma_scan_tokens_of(f fn () bool) u64 {
	program_lookahead_tokens = 0
	assert f()
	return program_lookahead_tokens
}

// assert_scan_work_linear holds 8x the records to at most 8x the scan's tokens
// plus a constant frame (the slack is 64 tokens, far under one record's share
// of the quadratic excess), and that the meter counted at all.
fn assert_scan_work_linear(what string, small u64, large u64) {
	assert small > 0, '${what}: the lookahead meter read 0 tokens over 1,000 records — the meter is not counting (a `v test` build defines _VTEST), so this fixture would judge nothing'
	assert large <= 8 * small + 64, '${what}: 8,000 records read ${large} lookahead tokens, 1,000 read ${small} — ${f64(large) / f64(small):.1f}x for 8x the records; the reading is not linear in the record count (#1648)'
}

fn test_1648_the_program_reading_is_linear_in_the_record_count() {
	small := fmt_bench_records(1000)
	large := fmt_bench_records(8000)
	w_small := comma_scan_tokens_of(fn [small] () bool {
		parse_program(small) or { return false }
		return true
	})
	sw := time.new_stopwatch()
	w_large := comma_scan_tokens_of(fn [large] () bool {
		parse_program(large) or { return false }
		return true
	})
	println('#1648 parse_program, 8,000 records: ${sw.elapsed().milliseconds()} ms wall (printed for the perf ratchet; judges nothing); lookahead tokens ${w_large} vs ${w_small} at 1,000')
	assert_scan_work_linear('parse_program', w_small, w_large)
}

fn test_1648_cx_fmt_is_linear_in_the_record_count() {
	small := fmt_bench_records(1000)
	large := fmt_bench_records(8000)
	w_small := comma_scan_tokens_of(fn [small] () bool {
		fmt_source_outcome(small) or { return false }
		return true
	})
	w_large := comma_scan_tokens_of(fn [large] () bool {
		fmt_source_outcome(large) or { return false }
		return true
	})
	assert_scan_work_linear('cx fmt', w_small, w_large)
}

// cx-core-data#34 — THE METER IS EVERY FORWARD LOOKAHEAD, not the one §9 [L25c]
// scan #1648 was about. The reader's planted diff (one
// `if is_slice_literal_body_here(p) {}` per item of the element-body loop) took
// parse_program at 8,000 records from 849 ms to 8,950 ms while the comma-scan
// meter read the same count, so the fixture passed. Each lookahead the reader
// can ask while it reads a body is called here once, from the cursor of a body
// holding a comma, an attribute and a child, and must read through the meter:
// a per-item call of any of them then scales the linearity fixture's count.
fn test_34_every_forward_lookahead_is_metered() {
	src := '[x a b c d, e [y] k=v (1, 2)]'
	tokens, _ := tokenize_with_comments(src) or { panic(err) }
	p := ProgramParser{
		tokens: tokens
		source: src
		pos:    2 // past `[` and the head `x`
	}
	// the two scans that start AT a bracket (a slice or predicate body) are asked
	// from the cursor on the child `[y]`
	mut at_child := 0
	for i := 1; i < tokens.len; i++ {
		if tokens[i].kind == .lbrack {
			at_child = i
			break
		}
	}
	q := ProgramParser{
		tokens: tokens
		source: src
		pos:    at_child
	}
	checks := {
		'is_slice_literal_body_here':                fn [q] () { _ = is_slice_literal_body_here(q) }
		'bracket_body_references_pred_ctx':          fn [q] () { _ = bracket_body_references_pred_ctx(q) }
		'contains_top_level_comma_before_rbrack':    fn [p] () { _ = p.contains_top_level_comma_before_rbrack() }
		'top_level_comma_in_bracket':                fn [p] () { _ = p.top_level_comma_in_bracket() }
		'comma_slot_token_span':                     fn [p] () { _, _ = p.comma_slot_token_span() }
		'sequence_slot_token_span':                  fn [p] () { _ = p.sequence_slot_token_span() }
		'paren_has_top_level_comma':                 fn [p] () { _ = p.paren_has_top_level_comma() }
		'prose_body_precheck':                       fn [p] () { _ = p.prose_body_precheck() }
		'headless_prose_run_span':                   fn [p] () { _ = p.headless_prose_run_span() }
		'body_has_own_level_eq':                     fn [p] () { _ = p.body_has_own_level_eq() }
		'body_carries_dollar_value':                 fn [p] () { _ = p.body_carries_dollar_value() }
		'flat_comma_array_body_at (the data scan)':  fn [src] () { _ = flat_comma_array_body_at(src.bytes(), 3) }
		'typed_list_body_at (the data scan)':        fn [src] () { _ = typed_list_body_at(src.bytes(), 3, false) }
	}
	mut unmetered := []string{}
	for name, f in checks {
		program_lookahead_tokens = 0
		f()
		if program_lookahead_tokens == 0 {
			unmetered << name
		}
	}
	assert unmetered.len == 0, 'cx-core-data#34: these forward lookaheads read the body without the work meter, so a per-item call of one is a quadratic the #1648 fixture cannot see: ${unmetered}'
}
