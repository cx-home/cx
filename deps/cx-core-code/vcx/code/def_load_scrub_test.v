module code

import strings

// def_load_scrub_test.v — https://github.com/cx-home/cx-core-code/issues/142 (a defs-only
// file loads behind Python 3.12's twin). The top-level loop zeroed the dead stack before
// EVERY form (cx-core-code#278: a form's frames are pushed on the previous form's dead
// stack, and a slot they never write kept naming what that form built and dropped), and
// each of those scrubs asked mincore for the touched pages: one system call and a memset
// a [?def]. On box-2 (interpreted, core 59eb84d0) the scrub was 29 % of the evaluating
// thread's samples over 200,000 one-line defs (765 of 3,307 in mincore, 189 in the memset).
// A declaration builds little; its frames' stale slots name at most what it allocated. So a
// declaration form scrubs only when this thread allocated decl_scrub_min_alloc since the
// last top-level scrub; every other form scrubs as before.

fn def_load_scrub_prog(n int) string {
	mut sb := strings.new_builder(n * 128)
	for i in 1 .. n + 1 {
		sb.write_string('[?def f${i} (\$x \$y) [?let [= \$a [+ \$x ${i}]] [= \$b [* \$y 2.5e0]] [?if [< \$a \$b] [then [+ \$a \$b \$x]] [else [- \$a \$b]]]]]\n')
	}
	sb.write_string('[\$f1 1 2]\n')
	return sb.str()
}

fn test_a_defs_only_file_does_not_scrub_the_stack_once_a_def() {
	n := 2000
	prog := def_load_scrub_prog(n)
	before := u64(C.cx_stack_scrub_calls())
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	after := u64(C.cx_stack_scrub_calls())
	assert got.trim_space() == '8.0e0', got
	// at least one def a megabyte of this thread's allocation: n / 20 is far above what
	// the allocation gate brings due, and far below the one scrub a def it replaced
	assert after - before <= u64(n / 20), 'loading ${n} one-line defs scrubbed the dead stack ${after - before} times (at most ${n / 20}: a declaration scrubs only after a megabyte of its thread\'s allocation)'
}

fn test_a_non_declaration_form_still_scrubs_before_it_runs() {
	prog := '[?def g (\$x) [+ \$x 1]] [\$g 1] [\$g 2] [\$g 3]'
	before := u64(C.cx_stack_scrub_calls())
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	after := u64(C.cx_stack_scrub_calls())
	assert got.contains('4'), got
	assert after - before >= 3, 'three top-level calls scrubbed the dead stack ${after - before} times (cx-core-code#278: one scrub a non-declaration form)'
}
