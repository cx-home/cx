module main

import os
import testenv

// native_effects_top_t45_test.v — cx-private#2046 family D, shapes T4 and T5 (the
// top-level forms of k-nucleotide's and mandelbrot's run.cx; native_effects_top_test.v holds
// the mechanism and T1). Each program is built --native --native-only and its executable run
// under CX_NATIVE_STRICT=top (and =list): it exits 0, names no fall, and writes the walker's
// output byte for byte.
//
//   t4 — k-nucleotide's top: [?do [$io:write-file "/dev/stdout" [$ml [$io:line-iter [$io:open
//        "/dev/stdin" "r"]]]] [$env:exit 0]], over k-nucleotide's own defs (dna's lazy chain,
//        frequency-table as FT, occurrences as OC) and ML main-lines' body: a [par] map over
//        the sequence literal (1, 2, [?splice $wanted]) whose [?fn] matches on the item's type.
//        The literal mixes ints and strings: native code read it opaque and refused the map's
//        loop ('for_ over o'), so the map ran at a compiled-tree site — a fall of ML's own —
//        and, inlined into the top's unit beside its effect calls, cx-private#2055 refused the
//        top whole ('an effect call beside a compiled-tree node (iter_ map_par) that may leave
//        the run'). FT's grouping is called through the evaluator from the top's unit, so the
//        top's second try (cx-private#2055: such a call read opaque) yields opaque items for
//        the int jobs and native strings for the others
//   t5 — mandelbrot's top: [?let] binding N from argv and a header written as bytes, then a
//        [?for] over a stepped [$range] whose [yield] appends each block's bytes to stdout

struct Run {
	code int
	out  string
	err  string
}

fn sh(cmd string, dir string) Run {
	so := os.join_path(dir, 'out.${os.getpid()}.txt')
	se := os.join_path(dir, 'err.${os.getpid()}.txt')
	r := os.execute('${cmd} > ${os.quoted_path(so)} 2> ${os.quoted_path(se)}')
	out := os.read_file(so) or { '' }
	err := os.read_file(se) or { '' }
	os.rm(so) or {}
	os.rm(se) or {}
	return Run{
		code: r.exit_code
		out:  out
		err:  err
	}
}

fn kit_ok() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

struct Built {
	dir string
	src string
	exe string
	inp string
}

// build writes SRC as NAME.cx (and INPUT as the standard input file) in a fresh directory
// and builds it --native --native-only with the training run's argument ARG on that input
fn build(name string, src string, arg string, input string) Built {
	dir := os.join_path(os.temp_dir(), 'cx-native-top45-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, src) or { panic(err) }
	inp := os.join_path(dir, 'input.txt')
	os.write_file(inp, input) or { panic(err) }
	exe := os.join_path(dir, name)
	cx := testenv.cx_bin()
	b := sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(exe)} -- ${arg} < ${os.quoted_path(inp)}',
		dir)
	assert b.code == 0, '${name}: the --native-only build exits ${b.code}: ${b.err}'
	assert os.exists(exe), '${name}: the executable is written'
	return Built{
		dir: dir
		src: p
		exe: exe
		inp: inp
	}
}

fn native_top(name string, b Built, arg string) {
	cx := testenv.cx_bin()
	w := sh('env HOME=${os.quoted_path(b.dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(b.src)} ${arg} < ${os.quoted_path(b.inp)}',
		b.dir)
	assert w.code == 0, '${name}: the walker exits ${w.code}: ${w.err}'
	assert w.out.len > 0, '${name}: the walker writes the output'
	for strict in ['top', 'list'] {
		n := sh('env HOME=${os.quoted_path(b.dir)} CX_NATIVE_STRICT=${strict} ${os.quoted_path(b.exe)} ${arg} < ${os.quoted_path(b.inp)}',
			b.dir)
		assert n.code == 0, '${name} ${arg} (CX_NATIVE_STRICT=${strict}): exits ${n.code}: ${n.err}'
		assert !n.err.contains('cx-native: fell back'), '${name} ${arg}: ${n.err}'
		assert n.out == w.out, '${name} ${arg}: native ${n.out} the walker ${w.out}'
	}
}

const t4_src = "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?const wanted ('GGT', 'GGTA')]
[?def dna (\$lines)
  [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]]
                                      [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]
                         '']]]
[?def ft (\$d \$k)
  [?let [= \$total [+ [- [\$str:length \$d] \$k] 1]]
        [= \$lines [?for [in \$m [\$str:windows \$d \$k]] [group-by \$m] [order-by \$count desc \$m desc]
                    [yield [\$str:format \"{} {:.3f}\\n\" (\$m, [/ [* 100 \$count] \$total])]]]]
    [\$concat [\$str:join \$lines ''] \"\\n\"]]]
[?def oc (\$d \$s)
  [?let [= \$n [\$count [?for [in \$m [\$str:windows \$d [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
    [?str \"{\$n}\\t{\$s}\\n\"]]]
[?def ml (\$lines)
  [?let [= \$d [\$dna \$lines]]
    [\$str:join [?map (1, 2, [?splice \$wanted])
                 [using [?fn (\$job) [?match \$job [case _::int [\$ft \$d \$job]] [else [\$oc \$d \$job]]]]]
                 [par]]
               '']]]
[?do [\$io:write-file \"/dev/stdout\" [\$ml [\$io:line-iter [\$io:open \"/dev/stdin\" \"r\"]]]]
     [\$env:exit 0]]
"

const t4_input = '>ONE one\nacgtacgt\n>TWO two\nggtaggta\n>THREE three\nggtattttaatt\nacgtggta\nttgg\n'

fn test_t4_top_form_over_an_opaque_line_iterator_runs_native() {
	if !kit_ok() {
		return
	}
	b := build('t4', t4_src, '0', t4_input)
	native_top('t4', b, '0')
	os.rmdir_all(b.dir) or {}
}

const t5_src = "[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?def rows (\$n \$from \$to) [\$bytes:from-string-utf8 [?str \"rows {\$from}..{\$to} of {\$n}\\n\"]]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$header [\$io:write-file-bytes \"/dev/stdout\" [\$bytes:from-string-utf8 [?str \"P4\\n{\$n} {\$n}\\n\"]]]]
       [?for [in \$from [\$range 0 [- \$n 1] 64]]
         [yield [\$io:append-file-bytes \"/dev/stdout\" [\$rows \$n \$from [\$min ([+ \$from 64], \$n)]]]]]]
     [\$env:exit 0]]
"

fn test_t5_top_form_with_a_stepped_for_writing_bytes_runs_native() {
	if !kit_ok() {
		return
	}
	b := build('t5', t5_src, '200', '')
	native_top('t5', b, '200')
	native_top('t5', b, '130')
	os.rmdir_all(b.dir) or {}
}
