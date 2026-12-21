module main

import os
import code
import testenv

// row_build_count_455_test.v — https://github.com/cx-home/cx-core-code/issues/455
// (found by design-connector61g for https://github.com/cx-home/cx-platform-connector/issues/61):
// interpreted cx built a small record 6.8x slower than Python builds a tuple. The page
// below is the issue's (STREAMS/state/measure/dc61g/b5.cx): 100,000 rows of
// `[row [id "o-<i>"] [at '2026-09-13T09:00:00Z']]` built in 500 pages of 200 and
// counted, nothing written, under CX_NATIVE=0 (the interpreter, not native code); the
// instructions are the process's (500 pages less 50), the bytes the collector's:
//
//   - instructions a row at most 2,600 (Python's 2.4 K for the same tuple + ~10 %;
//     16.3 K on the issue's head);
//   - bytes allocated a row at most 805 (the issue's head).
//
// And the page answers today's elements: names, children and text as the walker
// builds them.

const rb_defs =
	'[?def page (\$p) [pg [?splice [?for [in \$i [\$range [+ [* [- \$p 1] 200] 1] [* \$p 200]]] ' + '[yield [row [id [\$concat "o-" [\$string \$i]]] [at \'2026-09-13T09:00:00Z\']]]]]]] '

// rb_prog: the issue's page program (dc61g/b5.cx, raw500.cx's page): a [?fn] page of 200
// rows, PAGES pages built and counted at the top level, the collector's allocated bytes
// read around them ([$prof:mem-snapshot]; [$perf:count] arms an eval budget, under which
// the walker runs a comprehension the tree would run, so it is not the reading here)
fn rb_prog(pages int) string {
	return "[?lib 'cx-stdlib/prof' as=prof]\n" +
		'[?let [= \$page [?fn (\$p) [pg [?splice [?for [in \$i [\$range [+ [* [- \$p 1] 200] 1] [* \$p 200]]] ' + '[yield [row [id [\$concat "o-" [\$string \$i]]] [at \'2026-09-13T09:00:00Z\']]]]]]]]\n' + '      [= \$w [?to-sequence [?for [in \$p [\$range 1 20]] [yield [\$count [?to-sequence [\$page \$p]/*]]]]]]\n' + '      [= \$s0 [\$prof:mem-snapshot]]\n' + '      [= \$a [?to-sequence [?for [in \$p [\$range 1 ${pages}]] [yield [\$count [?to-sequence [\$page \$p]/*]]]]]]\n' + '      [= \$s1 [\$prof:mem-snapshot]]\n' + '  [?str "B{[- \$s1@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} N{[\$count \$a]}"]]\n'
}

fn rb_eval(src string) string {
	out := code.eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

struct RbRun {
	instr i64 // the process's instructions retired (macOS /usr/bin/time -l), -1 none
	bytes i64 // the pages' allocated bytes
}

// rb_cx: the release cx (vcx/target/cx, built `make build-vcx`), the build the issue's
// row read, and whether it is the optimized build. testenv.cx_bin() answers the
// unoptimized cx-dev first wherever both are built, and the row costs ~7.4 K
// instructions there against ~2.5 K on the release build
// (https://github.com/cx-home/cx-private/issues/2188: red alone in the whole-suite read
// of landed head 7f57c4c3c, whose door holds both)
fn rb_cx() (string, bool) {
	rel := os.join_path(@VMODROOT, 'target', 'cx')
	if os.is_file(rel) {
		v := os.execute('${os.quoted_path(rel)} version')
		if v.exit_code == 0 && v.output.contains('build    optimized') {
			return rel, true
		}
	}
	return testenv.cx_bin(), false
}

// rb_count runs rb_prog(pages) on CX under CX_NATIVE=0 (the interpreter)
fn rb_count(cx string, pages int) RbRun {
	dir := os.join_path(os.vtmp_dir(), 'rb455-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'rows.cx')
	os.write_file(prog, rb_prog(pages)) or { panic(err) }
	tl := os.join_path(dir, 'time.txt')
	timer := if os.user_os() == 'macos' { '/usr/bin/time -l ' } else { '' }
	cmd := 'env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir, 'cache'))} CX_NATIVE=0 VGC_NEXT_GC_MB=32 ${timer}${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 2>${os.quoted_path(tl)}'
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	assert r.exit_code == 0, r.output + (os.read_file(tl) or { '' })
	out := r.output.trim_space()
	assert out.contains(' N{${pages}}') || out.contains('N${pages}'), out
	mut instr := i64(-1)
	for l in (os.read_file(tl) or { '' }).split_into_lines() {
		if l.contains('instructions retired') {
			instr = l.trim_space().all_before(' ').i64()
		}
	}
	return RbRun{
		instr: instr
		bytes: out.all_after('B').all_before(' ').i64()
	}
}

fn test_455_a_row_of_two_text_children_costs_at_most_2600_instructions_and_805_bytes() {
	cx, optimized := rb_cx()
	big := rb_count(cx, 500)
	small := rb_count(cx, 50)
	pb := f64(big.bytes) / 100000.0
	if !optimized {
		println('row_build_455: a row ${pb:.0f} B (bar 805); no optimized vcx/target/cx, so no instruction bar (${cx})')
	} else if big.instr > 0 && small.instr > 0 {
		pi := f64(big.instr - small.instr) / 90000.0
		println('row_build_455: a row ${pi:.0f} instructions, ${pb:.0f} B (bars 2,600 / 805)')
		assert pi <= 2600.0, 'a row costs ${pi:.0f} instructions to build; the bar is 2,600 (Python 2.4 K + 10 %)'
	} else {
		println('row_build_455: a row ${pb:.0f} B (bar 805; no instruction count on this system)')
	}
	assert pb <= 805.0, 'a row allocates ${pb:.0f} B; the bar is 805 B'
}

fn test_455_the_page_answers_the_walkers_rows() {
	one := rb_eval(rb_defs + '[\$nth [?to-sequence [\$page 1]/*] 3]')
	assert one == "[row [id o-3] [at '2026-09-13T09:00:00Z']]", one
	n := rb_eval(rb_defs + '[\$count [?to-sequence [\$page 2]/*]]')
	assert n == '200', n
	last := rb_eval(rb_defs + '[\$nth [?to-sequence [\$page 2]/*] 200]')
	assert last == "[row [id o-400] [at '2026-09-13T09:00:00Z']]", last
}

// rb_run runs SRC on the door's cx under ENV and answers its output (stdout and
// stderr, the exit code first)
fn rb_run(src string, env string) string {
	dir := os.join_path(os.vtmp_dir(), 'rb455s-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'shapes.cx')
	os.write_file(prog, src) or { panic(err) }
	cmd := 'env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir, 'cache'))} ${env} ${os.quoted_path(testenv.cx_bin())} --allow-all ${os.quoted_path(prog)} 2>&1'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	return 'rc=${r.exit_code}\n${r.output.trim_space()}'
}

// a plain element literal the tree builds by its plan answers what the walker
// answers (CX_PEL=0: every such literal by eval_literal, as before), for each
// item shape and content rule: a typed array body, a bare prose run, a quoted
// list, nested children, a map and an array child, an absent (empty) child, a
// computed sequence child (R-A1 refusal), an err child (#853 propagation), an
// err in an adopted collection (cx-core-code#36), and the same literal in a
// [?fn] page, a def page and a top-level comprehension
fn test_455_a_planned_literal_answers_the_walkers_value() {
	shapes := [
		'[?def f (\$i) [r [n \$i [+ \$i 1] 3]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [p hello world.] [q "a" \$i] [s \'x\' :y \$i]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a [b [c \$i]]] [d {k: \$i}] [e [1, \$i]]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a [?if [> \$i 1] [then \$i] [else ()]]] [b \$i]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a [\$range 1 \$i]]]] [?to-sequence [?for [in \$j [\$range 2 60]] [yield [\$f \$j]]]]',
		'[?def f (\$i) [r [a [/ 1 [- \$i 2]]]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a {k: [/ 1 [- \$i 2]]}]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?let [= \$page [?fn (\$p) [pg [?splice [?for [in \$i [\$range 1 \$p]] [yield [row [id [\$concat "o-" [\$string \$i]]] [at \'2026-09-13T09:00:00Z\']]]]]]]] [?to-sequence [?for [in \$j [\$range 1 40]] [yield [\$page \$j]]]]]',
		'[?to-sequence [?for [in \$i [\$range 1 100]] [yield [row [id \$i] [x [\$string \$i] [\$string \$i]]]]]]',
		'[?def f (\$i) [r [a \$i] [b \$i] [c \$i] [d \$i]]] [?to-sequence [?for [in \$j [\$range 1 100]] [yield [\$f \$j]]]]',
		// laid out in one block: nested levels, a constant child beside a computed one, an
		// item that is a scalar in one row and an element, a sequence or absent in the next
		"[?def f (\$i) [r [a [b [c \$i] [d 'k']]] [e [+ \$i 1]] [g 'x' \$i 2]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]",
		"[?def f (\$i) [r [a \$i] [b [?if [> \$i 50] [then [z \$i]] [else \$i]]] [c 'k']]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]",
		'[?def f (\$i) [r [a \$i] [b [?if [> \$i 50] [then ()] [else \$i]]] [c \$i]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a hello \$i] [b \$i]]] [?to-sequence [?for [in \$i [\$range 1 100]] [yield [\$f \$i]]]]',
		// the same item yielded straight from the last clause: an element holding an err, a
		// [take], a nested comprehension, a [?splice] of attribute nodes beside content
		'[?to-sequence [?for [in \$i [\$range 1 60]] [yield [r [a \$i] [b [?if [> \$i 50] [then [z [/ 1 0]]] [else \$i]]]]]]]',
		'[?to-sequence [?for [in \$i [\$range 1 60]] [take 7] [yield [r [a \$i] [b [+ \$i 1]]]]]]',
		'[?to-sequence [?for [in \$i [\$range 1 20]] [yield [r [a \$i] [b [?splice [?for [in \$j [\$range 1 \$i]] [yield [c \$j]]]]]]]]]',
		'[?let [= \$e [e k=1 m="x" [c 1] [d 2]]] [?to-sequence [?for [in \$i [\$range 1 20]] [yield [r [?splice [\$attrs \$e]] [?splice \$e/*] [n \$i]]]]]]',
		// a comprehension's block is used again after its splice: the earlier body keeps its
		// members, at each block size, beside a nested splice and an err member
		'[?def pg (\$n \$k) [pg [?splice [?for [in \$i [\$range 1 \$n]] [yield [r \$k [\$concat "v" \$i]]]]]]] [?let [= \$a [\$pg 3 "a"]] [= \$b [\$pg 4 "b"]] [= \$c [\$pg 200 "c"]] [= \$d [\$pg 130 "d"]] [?to-sequence (\$a, \$b, \$c, \$d, \$a, [\$count \$c/*])]]',
		'[?def pg (\$n) [pg [?splice [?for [in \$i [\$range 1 \$n]] [yield [r [?splice [?for [in \$j [\$range 1 \$i]] [yield [c \$i \$j]]]]]]]] [z [?splice [?for [in \$i [\$range 1 \$n]] [yield \$i]]]]]] [?let [= \$a [\$pg 5]] [= \$b [\$pg 6]] [?to-sequence (\$a, \$b, \$a)]]',
		'[?def pg (\$n) [pg [?splice [?for [in \$i [\$range 1 \$n]] [yield [/ 6 [- \$i 3]]]]]]] [?let [= \$a [\$pg 2]] [= \$b [\$pg 4]] [?to-sequence (\$a, \$b, \$a)]]',
		'[?let [= \$e [e [c 1] text 2 (3, 4) [5, 6] {k: 7}]] (\$e/*, [\$count \$e/*])]',
		// the same def's rows hold their own values and their own constant children
		"[?def f (\$i) [r [a \$i] [b 'k']]] [?let [= \$x [\$f 1]] [= \$y [\$f 2]] [?to-sequence (\$x, \$y, \$x/a, \$y/a, [r [?splice \$x/*] [b 'm']], \$y, \$x)]]",
		// a concat's texts written straight into one buffer: signs, digit counts, the ends of
		// i64, a bigint, a float, a bool, an empty text, a $string of each, one and four operands
		'[?def f (\$i) [r [\$concat "a" \$i [\$string [- 0 \$i]] ""]]] [?to-sequence [?for [in \$i (0, 1, 9, 10, 99, 100, 101, 12345678901, 9223372036854775807, -9223372036854775807, 9223372036854775808)] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [\$concat [\$string \$i] "|" [\$string [\$string \$i]]]]] [?to-sequence [?for [in \$i (1.5, true, "", "é", 7, 2026-09-13, :k)] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [\$concat [\$string \$i]]]] [?to-sequence [?for [in \$i [\$range 1 60]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [\$concat "o-" [\$string [/ 1 [- \$i 2]]]]] [?to-sequence [?for [in \$i [\$range 1 60]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [\$concat "o-" [\$string [e [x \$i] [y "z"]]]]] [?to-sequence [?for [in \$i [\$range 1 60]] [yield [\$f \$i]]]]',
		'[?def string (\$x) "mine"] [?def f (\$i) [\$concat "o-" [\$string \$i]]] [?to-sequence [?for [in \$i [\$range 1 60]] [yield [\$f \$i]]]]',
		'[?def f (\$i) [r [a \$i \$i \$i \$i \$i]]] [?to-sequence [?for [in \$j [\$range 1 100]] [yield [\$f \$j]]]]',
	]
	for s in shapes {
		want := rb_run(s, 'CX_NATIVE=0 CX_PEL=0')
		got := rb_run(s, 'CX_NATIVE=0')
		cut1 := rb_run(s, 'CX_NATIVE=0 CX_PEL_KIDS=0')
		level := rb_run(s, 'CX_NATIVE=0 CX_PEL_FLAT=0 CX_CONCAT_FUSE=0 CX_FOR_LEAF=0')
		assert level == want, 'planned literal (a level at a time) differs from the walker for ${s}:\nwant ${want}\ngot  ${level}'
		assert got == want, 'planned literal differs from the walker for ${s}:\nwant ${want}\ngot  ${got}'
		assert cut1 == want, 'planned literal (bound names) differs from the walker for ${s}:\nwant ${want}\ngot  ${cut1}'
	}
}
