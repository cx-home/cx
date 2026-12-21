module cx

// directive_emit_surface_test.v — RULED: 1339-A. The emitter must be the
// INVERSE of the parser for EVERY registered directive, and this asserts it
// over the whole `directive_names` registry rather than over whatever the
// corpus happens to exercise.
//
// Why the registry and not the corpus: `emit_program_directive` accumulated
// FIVE hand-written inverse maps — module directives (#1318), `let`, `modify`,
// `eval`, `match` — each added when someone noticed one more directive that
// `cx fmt` silently declined. The generic default underneath them was writing
// the REMOVED `:label V` surface the whole time (parse_directive_slot: "the
// legacy `:label V` surface was removed"), and nothing caught it because a
// corpus-driven check only proves what the corpus uses. 20 files were
// declining on it. A gate that walks the registry is what makes the next
// directive fail loudly instead of quietly.
//
// In-module (`module cx`) so it can reach `prog_shape_of` — the position-free
// AST fingerprint. That is the load-bearing comparison: the retired colon-slot
// spelling is a stable TEXT fixed point (`:on "http"` re-emits as itself), so
// a text-only round-trip check passes while the AST is wrong. Only the shape
// catches it.

// directives_with_their_own_inverse_map are the directives whose PARSER
// reshapes the surface into slots the generic `label=value` form cannot
// express, and which therefore carry a dedicated emitter lane. They are
// exercised by their own tests and by conformance/fmt.cxd; the generic
// synthetic below is not a legal instance of any of them.
//
// This list is the POINT of the gate, not an escape hatch from it: a new
// directive with a special parse and no emitter lane will not be in it, will
// take the generic synthetic, and will fail here.
const directives_with_their_own_inverse_map = [
	'def', 'lib', 'const', // module directives — raw-source span (#1318)
	'let', // [?let [= $x V] BODY]
	'modify', // action slots with heterogeneous arities
	'eval', // [context …] / [opts …] clause-children
	'match', // [case P [where G] R] clause vocabulary
	'str', // template reassembly (1339-A)
	'fn', // parameter list is a space-separated ($a $b) run
]

// test_every_registered_directive_round_trips_through_the_emitter builds a
// synthetic `[?NAME k=v BODY]` for each registered directive, emits it, and
// requires the emitted text to re-parse to the SAME shape.
fn test_every_registered_directive_round_trips_through_the_emitter() {
	mut broken := []string{}
	for name in directive_names {
		if name in directives_with_their_own_inverse_map {
			continue
		}
		src := '[?${name} k=v [ok]]'
		prog := parse_program(src) or {
			// Not every registered directive admits this arity. A directive
			// whose parser rejects the synthetic tells us nothing about the
			// emitter, so it is skipped — but only on a PARSE failure of the
			// SOURCE, never on a failure of the emitter's own output.
			continue
		}
		cf := program_node_to_source(prog.body)
		prog2 := parse_program(cf) or {
			broken << '${name}: canonical text does not re-parse: ${cf}'
			continue
		}
		if prog_shape_of(prog2) != prog_shape_of(prog) {
			broken << '${name}: canonical text re-parses to a DIFFERENT shape: ${cf}'
		}
	}
	assert broken.len == 0, 'directives whose emitted surface the parser does not accept:\n  ' +
		broken.join('\n  ')
}

// test_a_labeled_slot_never_emits_the_removed_colon_surface pins the specific
// regression directly, so a future refactor of the generic path cannot quietly
// reintroduce the retired spelling even if it happened to round-trip.
//
// This lives here rather than in conformance/fmt.cxd deliberately. That suite's
// §1 purity check compares `cx_text_canonical` before and after a format, and
// the DATA reading of a `[?directive]` is VERBATIM — measured: `on=http`,
// `on='http'` and `on=\"http\"` each canonicalize to themselves, and inner
// whitespace is preserved too. So ANY change the program lane makes inside a
// directive's attribute run fails that check, and an end-to-end fixture for
// this property cannot be written. Asserting on `program_node_to_source`
// directly is the right level anyway: the defect was in the emitter, not in
// the lane selection.
fn test_a_labeled_slot_never_emits_the_removed_colon_surface() {
	src := '[?http-service on=http port=8080]'
	prog := parse_program(src) or {
		assert false, 'the synthetic must parse'
		return
	}
	cf := program_node_to_source(prog.body)
	assert !cf.contains(':on '), 'emitted the REMOVED `:label V` surface: ${cf}'
	assert cf.contains('on='), 'expected the attribute surface: ${cf}'
	// The exact canonical spelling. Both values stay BARE, for different
	// reasons, and both are load-bearing:
	//   - `on=http` — the string value is emitted bare because
	//     `bare_run_is_lone_ident` says the parser will read it back as a
	//     bare string. Re-quoting it would change the canonical DATA form
	//     (the data reading of a directive is verbatim), which is what the
	//     conformance suite's §1 purity check compares.
	//   - `port=8080` — a number is rendered by `emit_program_node` from its
	//     own fields, never through the attribute-string path. Quoting it
	//     would make it the STRING '8080' in the data reading — the
	//     fmt-008 "scalars as written" case whose absence reddened the first
	//     gate on #1328.
	assert cf == '[?http-service on=http port=8080]', cf
}

// test_a_bare_unsafe_attribute_value_is_quoted is the other half of the
// bare/quoted decision, and it is a MEASURED case rather than a hypothetical:
// reusing `cx_quote_attr_if_needed` (the DATA emitter's attribute rule) here
// returned `http://host` bare, and the PROGRAM lexer then read `:` followed by
// `//` and raised "expected identifier after ':' in atom literal" on
// examples/code-tour.cx. The two tokenizers do not share a bare-safety rule.
fn test_a_bare_unsafe_attribute_value_is_quoted() {
	src := "[?http-service origin='http://host' port=8080]"
	prog := parse_program(src) or {
		assert false, 'the synthetic must parse'
		return
	}
	cf := program_node_to_source(prog.body)
	prog2 := parse_program(cf) or {
		assert false, 'canonical text does not re-parse: ${cf}'
		return
	}
	assert prog_shape_of(prog2) == prog_shape_of(prog), cf
}

// test_str_directive_reassembles_its_template covers 1339-A's second half:
// the [?str] parser requires a single string-literal argument, so the emitter
// has to rebuild the template rather than emit the lit/hole slot stream.
fn test_str_directive_reassembles_its_template() {
	for src in ['[?str \'a{$x}b\']', '[?str \'{$x}\']', '[?str \'plain\']',
		'[?str \'a{{literal-brace}}b\']'] {
		prog := parse_program(src) or {
			assert false, 'must parse: ${src}'
			return
		}
		cf := program_node_to_source(prog.body)
		prog2 := parse_program(cf) or {
			assert false, '[?str] canonical text does not re-parse: ${src} -> ${cf}'
			return
		}
		assert prog_shape_of(prog2) == prog_shape_of(prog), '${src} -> ${cf}'
	}
}

// test_emitter_escapes_string_content covers 1338-A: the emitter used to write
// the body verbatim, so a value holding a backslash before an escape initial
// re-parsed as a DIFFERENT value.
fn test_emitter_escapes_string_content() {
	// `'''…'''` is VERBATIM (lexicon.ebnf [L31]), so this value is four bytes:
	// `a`, backslash, `n`, `b`. Emitting it unescaped yields `"a\nb"`, which
	// re-parses as THREE bytes.
	src := "[?let [= \$x '''a\\nb'''] \$x]"
	prog := parse_program(src) or {
		assert false, 'must parse'
		return
	}
	cf := program_node_to_source(prog.body)
	prog2 := parse_program(cf) or {
		assert false, 'canonical text does not re-parse: ${cf}'
		return
	}
	assert prog_shape_of(prog2) == prog_shape_of(prog), 'value changed: ${cf}'
	// And the canonical form never uses the triquote spelling
	// (lexicon.ebnf [L31a] / canonical.md §2.3, L15+L17).
	assert !cf.contains("'''") && !cf.contains('"""'), 'emitted triquote: ${cf}'
}

// test_a_keyword_shaped_string_attribute_stays_quoted is #1328's lesson applied
// one layer over, and it is a MEASURED regression rather than a hypothetical:
// with only the `bare_run_is_lone_ident` half of the rule, the string 'null'
// was emitted BARE as `null`. The PROGRAM reading is genuinely unchanged there
// — a bare `null` in attribute position parses back to the string, so
// `prog_shape_of` matched and the shape check could not catch it — while the
// DATA reading silently became the null LITERAL. `true` / `false` escaped only
// by accident, tokenizing as bool rather than ident.
fn test_a_keyword_shaped_string_attribute_stays_quoted() {
	src := "[?http-service flag='true' n='null' k='false' d='2024-01-15' h='0x1f']"
	prog := parse_program(src) or {
		assert false, 'the synthetic must parse'
		return
	}
	cf := program_node_to_source(prog.body)
	// Every value here is auto-typing-shaped, so every one keeps its quotes.
	assert cf == src, 'an auto-typing-shaped string lost its quotes: ${cf}'
	// And the bare-safe case still goes bare, so the guard did not just
	// disable the attribute lane wholesale.
	src2 := "[?worker name='w1' on='http']"
	prog2 := parse_program(src2) or {
		assert false, 'must parse'
		return
	}
	assert program_node_to_source(prog2.body) == '[?worker name=w1 on=http]',
		program_node_to_source(prog2.body)
}
