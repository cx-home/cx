module cx

// program_run_collapse_test.v — cx-core-code#142 lever 7.
//
// parse_program_run reads the program a run evaluates from a token stream in
// which a top-level `[?def …]` keeps only its `[?def` and closing `]` tokens
// (tokenize_opts). That changes what the read holds, never what it answers:
// the same tree, the same comment inventory, the same refusal at the same
// place, for every program — the def's text is cut from its source span by
// the same bracket count either way.

const collapse_cases = [
	'[?def f (\$x \$y) [?let [= \$a [+ \$x 1]] [= \$b [* \$y 2.5e0]] [?if [< \$a \$b] [then [+ \$a \$b \$x]] [else [- \$a \$b]]]]]\n[\$f 1 2]',
	'[?def f (\$x) \$x]\n[?def g (\$x) [\$f [+ \$x 1]]]\n[out [\$g 1] [\$f 2]]',
	'[?def s (\$x) "a ] string [ with ) brackets {"]\n[\$s 1]',
	'[?def t (\$n) [?str "n is {\$n} and {[+ \$n 1]}"]]\n[\$t 3]',
	'# a comment [ with ] brackets\n[?def c (\$x) # inner ] comment\n  [+ \$x 1]]\n[\$c 1]',
	'[?def m (\$xs) [?map \$xs [?fn (\$v) [* \$v 2]]]]\n[\$m (1, 2, 3)]',
	'[?do [?def inner (\$x) [+ \$x 1]] [\$inner 1]]',
	'[?def k (\$x) [requires io] \$x]\n[doc title=\'x\' [p "body"]]\n[\$k 1]',
	'[?def f (\$x) [+ \$x 1]]\n[?const c 3]\n[?def g (\$y) [\$f \$c]]\n[\$g 0]',
	'[?def w (\$x) {a: 1, b: [+ \$x 2]}]\n[\$w 1]',
]

// shown answers the tree a read answers, with its comment count, or its refusal
fn shown(src string, run bool) string {
	r := if run {
		parse_program_run(src) or { return 'refused: ${err.msg()}' }
	} else {
		parse_program(src) or { return 'refused: ${err.msg()}' }
	}
	return program_node_to_source(r.body) + ' | comments ${r.comments.len}'
}

fn test_a_run_read_answers_the_tree_the_program_reader_answers() {
	for src in collapse_cases {
		a := shown(src, false)
		b := shown(src, true)
		assert !a.starts_with('refused'), 'case does not read: ${src}: ${a}'
		assert a == b, 'run read differs for ${src}:\n  reader ${a}\n  run    ${b}'
	}
}

fn test_a_top_level_def_keeps_only_its_opener_and_closer() {
	src := '[?def f (\$x \$y) [?let [= \$a [+ \$x 1]] [?if [< \$a \$y] [then \$a] [else \$y]]]]\n' +
		'[?def g (\$x) [\$f \$x 2]]\n[out [\$g 1]]\n'
	full, _ := tokenize_opts(src, false) or { panic(err) }
	run, _ := tokenize_opts(src, true) or { panic(err) }
	mut defs := 0
	for i, t in run {
		if t.kind == .directive_name && t.text == 'def' {
			defs++
			assert run[i + 1].kind == .rbrack, 'a collapsed def keeps [?def and ] only, got ${run[i + 1].kind}'
		}
	}
	assert defs == 2
	// [out [$g 1]] is read token for token: [ out [ $ g 1 ] ], then eof
	assert run.len == 2 * 2 + 8 + 1, 'run tokens ${run.len}'
	assert full.len > run.len
	// a [?def] that is not top-level keeps its tokens
	nested := '[?do [?def h (\$x) [+ \$x 1]] [\$h 1]]'
	a, _ := tokenize_opts(nested, false) or { panic(err) }
	b, _ := tokenize_opts(nested, true) or { panic(err) }
	assert a.len == b.len
}

// the first four are refused at the read; the last two are read and their
// def text is refused where the def is evaluated — either way, the same
fn test_a_run_read_refuses_what_the_program_reader_refuses_where_it_refuses() {
	refused := [
		'[?def f (\$x) [+ \$x 1]\n[out 1]', // unterminated def
		'[?def f (\$x) [+ \$x 1]]]\n[out 1]', // a stray ] after the def
		'[?def f (\$x) "unterminated\n[out 1]', // a lexical refusal inside the body
		"[?def f (\$x) [e name='a'b' 1]]\n[out 1]", // the glued-quote refusal inside the body
		'[out 1]\n[?def f (\$x) [ ( ] )]\n[out 2]', // kinds crossed inside the body
		'[?def f (\$x) (]\n[out 1]', // a paren the def never closes
	]
	for i, src in refused {
		a := shown(src, false)
		b := shown(src, true)
		if i < 4 {
			assert a.starts_with('refused'), 'the reader reads ${src}: ${a}'
		}
		assert a == b, 'run read differs for ${src}:\n  reader ${a}\n  run    ${b}'
	}
}
