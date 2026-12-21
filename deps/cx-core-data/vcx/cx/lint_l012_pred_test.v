module cx

// lint_l012_pred_test.v — cx-core-data#54: CX-L012 asks a registered
// PREDICATE whether a [?def] name is a builtin, so the evaluator can build its
// builtin table on first use instead of at every process's start-up.

fn l012_findings(src string) []Finding {
	fs := cx_text_lint(src, LintOptions{}) or { panic('lint: ${err}') }
	return fs.filter(it.check == 'CX-L012')
}

fn test_54_a_registered_predicate_is_asked_per_def_name() {
	register_lint_builtin_pred(fn (n string) bool {
		return n == 'div'
	})
	src := '[?def div (\$p \$q) [\$div \$p \$q]]\n[?def half (\$x) [* \$x 0.5]]\n[\$half 4]'
	fs := l012_findings(src)
	assert fs.len == 1, '${fs}'
	assert fs[0].message.contains('[?def div] shadows the builtin `div`'), fs[0].message
	assert fs[0].message.contains('its own body'), fs[0].message
}

fn test_54_the_predicate_wins_over_the_name_list() {
	register_lint_builtin_names(['half'])
	register_lint_builtin_pred(fn (n string) bool {
		return false
	})
	fs := l012_findings('[?def half (\$x) [* \$x 0.5]]\n[\$half 4]')
	assert fs.len == 0, 'the predicate answers no: ${fs}'
}

// CX-L019 (cx-private#1843 gap-302) asks the same question — a parameter called
// as a head that a builtin names — so it reads the registered predicate too: it
// read the name list alone, and under the evaluator's predicate (cx-core-data#54)
// it named no builtin at all (cx-core-code corpus cx-200 red on the merged mains).
fn test_l019_asks_the_registered_predicate() {
	register_lint_builtin_names([]string{})
	register_lint_builtin_pred(fn (n string) bool {
		return n == 'max'
	})
	fs := cx_text_lint('[?def h (\$xs) [?fn (\$max) [\$max \$xs]]]', LintOptions{}) or {
		panic('lint: ${err}')
	}
	l019 := fs.filter(it.check == 'CX-L019')
	assert l019.len == 1, '${fs}'
	assert l019[0].message.contains('`max`'), l019[0].message
}
