module main

import os
import testenv

// walker_bare_null_test.v — a bare `null` in value position is the null scalar
// unless a binding or a callable of that name claims it (code.md §6.3b: a bare
// name reads its binding, a bare def name is the callable's reference; the
// unclaimed reserved word is the null scalar, §9.1.2.1 (2) a present value).
// The walker answers it before the dispatch chain (eval_call); this pins the
// readings on the walker, which runs every impure body, and on the compiled path.

const prog = "[?def pick impure (\$x) [?let [= \$k [?if [= \$x 0] [then 1] [else null]]] [\$kind-of \$k]]]
[?def shadowed impure (\$x) [?let [= \$null \$x] null]]
([\$kind-of null], [\$pick 0], [\$pick 1], [\$present null], [\$shadowed 7], [\$kind-of [?to-array [null, null, 3]]], [\$count (null, 1)])"

fn run_arm(cx string, envs string, src string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} -e ${os.quoted_path(src)}')
	assert r.exit_code == 0, '${envs}: ${r.output}'
	return r.output.trim_space()
}

fn test_a_bare_null_reads_the_null_scalar_unless_a_binding_or_a_def_claims_it() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', prog)
	assert walker == '(:null, :int, :null, true, 7, :array, 2)', 'walker: ${walker}'
	compiled := run_arm(cx, 'CX_NATIVE=0', prog)
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	// a def named null is the callable: bare `null` is its reference, `[$null]` calls it
	def_arm := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', '[?def null () 7] ([\$null], [\$kind-of null])')
	assert def_arm == '(7, :function)', 'def: ${def_arm}'
	// a [?const] named null is the const, in a def body as at the top
	const_arm := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', '[?const null 5] [?def g impure () null] ([\$g], null)')
	assert const_arm == '(5, 5)', 'const: ${const_arm}'
}
