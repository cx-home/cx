module cx

// parse_def_head_test.v — cx-private#1977: parse_def_head reads a [?def]'s
// head (grammar [152a]: the name, scope=, pure/impure/memo, the clause
// children, the parameter list) exactly as parse_def does, refuses exactly
// what parse_def refuses, and leaves only the body out — body_start/body_end
// still mark it in the def's own text.

const head_cases = [
	'[?def f (\$x) [+ \$x 1]]',
	'[?def g scope=public pure [returns int] (\$a \$b::int) [* \$a \$b]]',
	'[?def h scope=private impure [effects [write]] [idempotent] (\$k) [\$put \$k]]',
	'[?def m memo (\$n) [?if [< \$n 2] [then \$n] [else [+ [\$m [- \$n 1]] [\$m [- \$n 2]]]]]]',
	'[?def v (\$x *\$xs)  [; a comment with [nested] brackets ] [\$count \$xs]  ]',
	"[?def q () 'a ] in a string']",
	'[?def c [effects [net]] [compensates undo-c] () [\$send 1]]',
]

fn test_parse_def_head_answers_parse_defs_head_without_the_body() {
	for src in head_cases {
		full := parse_def(src) or { panic('${src}: ${err}') }
		head := parse_def_head(src) or { panic('${src}: ${err}') }
		assert head.body == '', src
		assert full.body.len > 0, src
		// the body is still marked in the text: the same bytes parse_def kept
		assert src[head.body_start..head.body_end].trim_space() == full.body, src
		assert head.body_start == full.body_start && head.body_end == full.body_end, src
		assert head.name == full.name && head.name_end == full.name_end, src
		assert head.params_start == full.params_start && head.params_end == full.params_end, src
		assert (head.scope or { '' }) == (full.scope or { '' }), src
		assert head.purity == full.purity && head.purity_explicit == full.purity_explicit, src
		assert head.is_memo == full.is_memo, src
		assert head.has_effects == full.has_effects && head.effects.len == full.effects.len, src
		assert head.is_idempotent == full.is_idempotent && head.compensates == full.compensates, src
		assert (head.returns_type_source or { '' }) == (full.returns_type_source or { '' }), src
		assert head.params.len == full.params.len, src
		for i, p in full.params {
			assert head.params[i].name == p.name, src
		}
		hs := head.source or { '' }
		assert hs == src, src
	}
}

fn test_parse_def_head_refuses_what_parse_def_refuses() {
	for src in [
		'',
		'[?defx f () 1]',
		'[?def () 1]',
		'[?def f 1]',
		'[?def f ()]',
		'[?def f () ]',
		'[?def f () [+ 1 2]',
		'[?def f () 1] trailing',
		'[?def f pure impure () 1]',
		'[?def f :scope public () 1]',
		"[?def f () 'open]",
		'[?def f () [; never closed ]',
	] {
		mut full_err := ''
		parse_def(src) or { full_err = err.msg() }
		mut head_err := ''
		parse_def_head(src) or { head_err = err.msg() }
		assert full_err != '', 'parse_def admitted ${src}'
		assert head_err == full_err, src
	}
}
