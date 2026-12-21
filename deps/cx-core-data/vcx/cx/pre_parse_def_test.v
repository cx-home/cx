module cx

// pre_parse_def_test.v — cx-core-code#142 lever 2: parse_program_eval carries
// each top-level `[?def]`'s DefNode and body AST on ProgramDirective.pre, read
// from the program's own tokens, and that body is the tree the evaluator's own
// path answers — parse_program_at(def.body, the body's place) — node for node,
// positions included. parse_program leaves `pre` nil.

fn def_raw(d ProgramDirective) string {
	v := d.slots()[0].value
	if v is ProgramLiteral {
		return v.str_val()
	}
	panic('no raw-source slot')
}

fn test_pre_parse_def_is_the_evaluators_own_parse() {
	src := '[; two defs ]\n[?def f (\$x \$y)\n  [?let [= \$a [+ \$x 1]]\n    [?if [< \$a \$y] [then \$a] [else [\$g \$y]]]]]\n[?def g (\$n) [* \$n 2]]\n[\$f 1 2]'
	prog := parse_program_eval(src) or { panic(err) }
	body := prog.body
	assert body is ProgramLiteral
	mut seen := 0
	for it in (body as ProgramLiteral).items() {
		if it is ProgramDirective && it.name == 'def' {
			assert !isnil(it.pre())
			raw := def_raw(it)
			def := parse_def(raw) or { panic(err) }
			want := parse_program_at(def.body, position_advanced_by(it.pos(), raw[..def.body_start])) or {
				panic(err)
			}
			assert it.pre().body.body == want.body
			assert '${it.pre().body.pos}' == '${want.pos}'
			assert '${it.pre().def}' == '${def}'
			seen++
		}
	}
	assert seen == 2
	plain := parse_program(src) or { panic(err) }
	for it in (plain.body as ProgramLiteral).items() {
		if it is ProgramDirective {
			assert isnil(it.pre())
		}
	}
}

fn test_pre_parse_def_leaves_an_atom_body_to_the_evaluator() {
	prog := parse_program_eval('[?def k () 42]\n[\$k]') or { panic(err) }
	d := (prog.body as ProgramLiteral).items()[0]
	assert d is ProgramDirective
	assert isnil((d as ProgramDirective).pre())
}

fn test_pre_parse_def_leaves_a_body_that_does_not_parse_to_the_evaluator() {
	// the body's own refusal (CXER0100 '[?def] body parse: [?let] requires a
	// binding clause') stays the evaluator's, raised when the def is evaluated
	prog := parse_program_eval('[?def bad (\$x) [?let]]\n1') or { panic(err) }
	d := (prog.body as ProgramLiteral).items()[0]
	assert d is ProgramDirective
	assert isnil((d as ProgramDirective).pre())
}
