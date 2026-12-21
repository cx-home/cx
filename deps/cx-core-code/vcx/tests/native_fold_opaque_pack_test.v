module main

import os
import testenv

// native_fold_opaque_pack_test.v — a native fold or comprehension gives back each
// round's opaque answers (cx-private#2052, the memory half of the native-vs-Go bar).
// An effect's answer is an opaque value: a node the native run keeps in its opaque
// list, which only a [?loop]'s [continue] packed (cx-private#2046 item I). A fold
// whose accumulator is such an answer (fasta's write: io:write-string's null, the
// line's host answers beside it) kept every round's nodes to the def's end — fasta
// 25,000,000's 4.17 million lines, three nodes each, 749 MB against Go's 4.6 — and
// a comprehension yielding one (mandelbrot's top: io:append-file-bytes per 64-row
// block) kept every block's rows, 1,163 MB against Go's 4.5. Now each round packs
// the list back to the entry length with the accumulator's (the yields') opaque
// values put again, and a comprehension's round gives its arena garbage back as a
// loop's [continue] does.
//
// Each case builds its program with `cx build --native --native-only` (every def
// native, the top included), runs OUT under CX_NATIVE_STRICT=top at a small and a
// large count, and reads the peak resident size of each (/usr/bin/time): the large
// run's peak is at most fold_peak_slack_mb above the small run's. Before the pack
// the large fold run sat about 100 MB above the small one (box-2, core f3925a40).
// The outputs equal the walker's byte for byte.

const fold_small = 2000
const fold_large = 400000
const fold_peak_slack_mb = 12.0

// write: fasta's write's shape — a fold over the lines whose step writes each
// one; the accumulator is the write's answer (opaque), the line a host answer
const fold_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def write scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io:write-string \$out [\$concat [\$str:slice "abcdefghij" 1 [+ 1 [% \$i 9]]] "\\n"]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$write "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

// write2: fasta\'s random-lines\' shape — the accumulator a record carrying the
// write\'s answer beside a number the rounds thread along
const fold_record_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def write2 scope=public impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
        [= \$end [?reduce [\$range 1 \$n] [using [?fn (\$st \$i)
                   [?let [= \$seed [% [+ [* \$st.seed 3877] 29573] 139968]]
                     {acc: [\$io:write-string \$out [\$concat [\$str:slice "abcdefghij" 1 [+ 1 [% \$seed 9]]] "\\n"]], seed: \$seed}]]]
                 [init {acc: null, seed: 42}]]]
    [?do [\$io:write-string \$out [\$concat "seed " [\$string \$end.seed] "\\n"]]
         [\$io:close \$out]]]]
[?do [\$write2 "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]]
     [\$env:exit 0]]
'

// blocks: mandelbrot\'s top\'s shape — a comprehension over blocks whose yield is
// an effect\'s answer and whose round builds a block of rows (native arrays and
// a host answer) that is garbage once appended
const for_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def row (\$w \$y) [?for [in \$x [\$range 1 \$w]] [yield [% [+ \$x \$y] 10]]]]
[?def block (\$w \$from \$to) [\$str:join [?for [in \$y [\$range \$from \$to]] [yield [\$str:join [?for [in \$d [\$row \$w \$y]] [yield [\$string \$d]]] ""]]] "\\n"]]
[?do [?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
           [= \$header [\$io:write-file "/dev/stdout" [\$concat "P1 " [\$string \$n] "\\n"]]]
       [?for [in \$from [\$range 1 \$n 64]]
         [yield [\$io:append-file "/dev/stdout" [\$concat [\$block 64 \$from [\$min ([+ \$from 63], \$n)]] "\\n"]]]]]
     [\$env:exit 0]]
'

const for_small = 256
const for_large = 65536

// grow: pi-digits\' digits loop\'s shape — a [?loop] whose names are a bigint
// (a host answer a round) and a string the round grows; every round\'s old
// string and bigint are garbage once the next is made
const loop_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def grow (\$n)
  [?loop [= \$k 0] [= \$acc [cast 1 :bigint]] [= \$out \'\']
    [?if [= \$k \$n]
      [then [break [?str "{[\$str:length \$out]} {[\$str:length [\$string \$acc]]}"]]]
      [else [continue [+ \$k 1] [* \$acc 3] [\$concat \$out "x"]]]]]]
[?do [\$io:write-file "/dev/stdout" [\$grow [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
'

const loop_small = 200
const loop_large = 20000

// subst: regex-redux\'s substitutions\' shape — a fold whose accumulator is a
// whole string a host answers each round (every round\'s old copy is garbage)
const subst_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/strings\' as=str]
[?def subst (\$n)
  [?let [= \$text [\$str:join [?for [in \$i [\$range 1 131072]] [yield "abcdefgh"]] \'\']]
    [?reduce [\$range 1 \$n] [using [?fn (\$s \$i) [\$str:replace \$s [?if [= [% \$i 2] 0] [then "a"] [else "b"]] [?if [= [% \$i 2] 0] [then "b"] [else "a"]]]]] [init \$text]]]]
[?do [\$io:write-file "/dev/stdout" [?str "{[\$str:length [\$subst [\$str:to-int [\$nth [\$env:argv] 2]]]]}\\n"]]
     [\$env:exit 0]]
'

const subst_small = 2
const subst_large = 120

// chunks: reverse-complement's streaming read's shape (https://github.com/cx-home/cx-private/issues/2052) —
// a [?loop] whose names are all scalars and whose round reads a 1 MiB chunk of its standard input as
// a bytes value (an effect's answer: opaque) and makes it a string. No loop name is opaque, so the
// [continue] packed nothing and every round's chunk stayed in the opaque list to the def's end:
// box-2, core 80b50db4c, 254 MB read peaked 497 MB (Go's whole reverse-complement 162 MB).
const chunk_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/strings\' as=str]
[?def total impure (\$path \$size)
  [?let [= \$in [\$io:open \$path "r"]]
    [?loop [= \$t 0] [= \$k 0]
      [?let [= \$s [\$bytes:to-string-utf8 [\$io:read-bytes \$in \$size]]] [= \$n [\$str:length \$s]]
        [?if [= \$n 0] [then [break [?str "{\$t} {\$k}"]]] [else [continue [+ \$t \$n] [+ \$k 1]]]]]]]]
[?do [\$io:write-file "/dev/stdout" [\$concat [\$total "/dev/stdin" 1048576] "\\n"]]
     [\$env:exit 0]]
'

const chunk_small_mb = 1
const chunk_large_mb = 64

// rchunks: reverse-complement's `letters` shape — a recursion whose every level reads a 1 MiB chunk as a
// bytes value, makes it a string and recurses; the bytes value (opaque) is garbage once the string is made,
// but native calls share the caller's opaque list, so every level's chunk stayed until the outermost call
// returned (3 MiB a level: the bytes image and its string). Now a [?let] binding whose value nests an effect
// call and holds no opaque value packs the list back after it.
const rchunk_program = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/strings\' as=str]
[?def depth impure (\$in \$size \$t \$k)
  [?let [= \$s [\$bytes:to-string-utf8 [\$io:read-bytes \$in \$size]]] [= \$n [\$str:length \$s]]
    [?if [= \$n 0] [then [?str "{\$t} {\$k}"]] [else [\$concat [\$depth \$in \$size [+ \$t \$n] [+ \$k 1]] \'\']]]]]
[?do [\$io:write-file "/dev/stdout" [\$concat [\$depth [\$io:open "/dev/stdin" "r"] 1048576 0 0] "\\n"]]
     [\$env:exit 0]]
'

// rchunk_mb_slack: what a level may keep — its string (1 MiB) and some (the image is 2 MiB)
const rchunk_mb_slack = 1.6

fn fop_cc() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no C compiler, the native backend is off')
		return false
	}
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make build-vcx-kit)')
		return false
	}
	return true
}

fn fop_sh(cmd string) os.Result {
	return os.execute(cmd)
}

// fop_build writes PROG to DIR/NAME.cx and builds it native-only with ARG; answers
// the executable's path
fn fop_build(dir string, name string, prog string, arg int) string {
	cx := testenv.cx_bin()
	p := os.join_path(dir, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	out := os.join_path(dir, name)
	b := fop_sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} -- ${arg} > /dev/null')
	assert b.exit_code == 0, '${name}: the --native-only build exits ${b.exit_code}: ${b.output}'
	assert os.exists(out), '${name}: the executable is written'
	return out
}

// fop_run runs OUT (strict top) with ARG, its standard output to a file; answers
// the output's bytes and the run's peak resident size in MB (-1 where the system
// does not say)
fn fop_run(dir string, out string, arg int) (string, f64) {
	so := os.join_path(dir, 'out-${arg}.txt')
	se := os.join_path(dir, 'err-${arg}.txt')
	flag := if os.user_os() == 'macos' { '-l' } else { '-v' }
	r := fop_sh('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top /usr/bin/time ${flag} ${os.quoted_path(out)} ${arg} > ${os.quoted_path(so)} 2> ${os.quoted_path(se)}')
	err := os.read_file(se) or { '' }
	assert r.exit_code == 0, 'OUT ${arg}: exits ${r.exit_code}: ${err}'
	assert !err.contains('cx-native: fell back'), 'OUT ${arg}: ${err}'
	mut mb := f64(-1)
	for l in err.split_into_lines() {
		if l.contains('maximum resident set size') {
			mb = l.trim_space().all_before(' ').f64() / 1048576.0
		} else if l.contains('Maximum resident set size') {
			mb = l.all_after_last(' ').f64() / 1024.0
		}
	}
	text := os.read_file(so) or { '' }
	return text, mb
}

// fop_walker runs the program on the walker with ARG; answers its output
fn fop_walker(dir string, name string, arg int) string {
	cx := testenv.cx_bin()
	p := os.join_path(dir, '${name}.cx')
	so := os.join_path(dir, 'walker-${arg}.txt')
	r := fop_sh('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} ${arg} > ${os.quoted_path(so)}')
	assert r.exit_code == 0, 'walker ${name} ${arg}: exits ${r.exit_code}: ${r.output}'
	return os.read_file(so) or { '' }
}

fn fop_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-native-fop-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// fop_case builds NAME from PROG and grades it: the walker's output at both
// counts, and the large run's peak at most SLACK MB above the small run's
fn fop_case(name string, prog string, small int, large int, slack f64) {
	dir := fop_dir(name)
	defer {
		os.rmdir_all(dir) or {}
	}
	out := fop_build(dir, name, prog, small)
	ws := fop_walker(dir, name, small)
	ns, ms := fop_run(dir, out, small)
	assert ns == ws, '${name} ${small}: the native output differs from the walker\'s (${ns.len} vs ${ws.len} bytes)'
	wl := fop_walker(dir, name, large)
	nl, ml := fop_run(dir, out, large)
	assert nl.len == wl.len, '${name} ${large}: ${nl.len} bytes native, ${wl.len} the walker'
	assert nl == wl, '${name} ${large}: the native output differs from the walker\'s'
	if ms < 0 || ml < 0 {
		println('skip: no peak resident size on this system')
		return
	}
	assert ml - ms <= slack, '${name}: the large run peaks ${ml:.1f} MB, the small ${ms:.1f} MB — ${ml - ms:.1f} MB apart, over the ${slack} MB slack: the rounds\' opaque answers are kept'
}

fn test_a_fold_whose_accumulator_is_an_effects_answer_gives_each_rounds_answers_back() {
	if !fop_cc() {
		return
	}
	fop_case('write', fold_program, fold_small, fold_large, fold_peak_slack_mb)
}

fn test_a_fold_whose_record_accumulator_carries_an_effects_answer_gives_each_rounds_answers_back() {
	if !fop_cc() {
		return
	}
	fop_case('write2', fold_record_program, fold_small, fold_large, fold_peak_slack_mb)
}

fn test_a_comprehension_yielding_an_effects_answer_gives_each_rounds_garbage_back() {
	if !fop_cc() {
		return
	}
	fop_case('blocks', for_program, for_small, for_large, fold_peak_slack_mb)
}

fn test_a_loop_growing_a_string_beside_a_host_answer_gives_each_rounds_back() {
	if !fop_cc() {
		return
	}
	fop_case('grow', loop_program, loop_small, loop_large, fold_peak_slack_mb)
}

fn test_a_fold_whose_string_accumulator_is_a_host_answer_gives_each_rounds_copy_back() {
	if !fop_cc() {
		return
	}
	fop_case('subst', subst_program, subst_small, subst_large, fold_peak_slack_mb)
}

// fop_input writes MB MiB of fasta-like text (ASCII lines) to DIR/in-MB.txt; answers its path
fn fop_input(dir string, mb int) string {
	p := os.join_path(dir, 'in-${mb}.txt')
	line := 'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGGGAGGCCGAGGCGGGCGGA\n'
	mut f := os.create(p) or { panic(err) }
	block := line.repeat(1048576 / line.len + 1)[..1048576]
	for _ in 0 .. mb {
		f.write_string(block) or { panic(err) }
	}
	f.close()
	return p
}

// fop_run_in is fop_run with standard input from IN; answers the output and the peak in MB
fn fop_run_in(dir string, out string, input string, tag string) (string, f64) {
	so := os.join_path(dir, 'out-${tag}.txt')
	se := os.join_path(dir, 'err-${tag}.txt')
	flag := if os.user_os() == 'macos' { '-l' } else { '-v' }
	r := fop_sh('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=top /usr/bin/time ${flag} ${os.quoted_path(out)} < ${os.quoted_path(input)} > ${os.quoted_path(so)} 2> ${os.quoted_path(se)}')
	err := os.read_file(se) or { '' }
	assert r.exit_code == 0, 'OUT ${tag}: exits ${r.exit_code}: ${err}'
	assert !err.contains('cx-native: fell back'), 'OUT ${tag}: ${err}'
	mut mb := f64(-1)
	for l in err.split_into_lines() {
		if l.contains('maximum resident set size') {
			mb = l.trim_space().all_before(' ').f64() / 1048576.0
		} else if l.contains('Maximum resident set size') {
			mb = l.all_after_last(' ').f64() / 1024.0
		}
	}
	return os.read_file(so) or { '' }, mb
}

fn test_a_recursion_reading_chunks_gives_each_levels_bytes_back() {
	if !fop_cc() {
		return
	}
	dir := fop_dir('rchunks')
	defer {
		os.rmdir_all(dir) or {}
	}
	small := fop_input(dir, chunk_small_mb)
	large := fop_input(dir, chunk_large_mb)
	cx := testenv.cx_bin()
	p := os.join_path(dir, 'rchunks.cx')
	os.write_file(p, rchunk_program) or { panic(err) }
	out := os.join_path(dir, 'rchunks')
	b := fop_sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} < ${os.quoted_path(small)} > /dev/null')
	assert b.exit_code == 0, 'rchunks: the --native-only build exits ${b.exit_code}: ${b.output}'
	w := fop_sh('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} < ${os.quoted_path(small)}')
	assert w.exit_code == 0 && w.output == '${chunk_small_mb * 1048576} ${chunk_small_mb}\n', 'walker: ${w.output}'
	ns, ms := fop_run_in(dir, out, small, 'small')
	assert ns == w.output, 'native ${chunk_small_mb} MiB: ${ns}'
	nl, ml := fop_run_in(dir, out, large, 'large')
	assert nl == '${chunk_large_mb * 1048576} ${chunk_large_mb}\n', 'native ${chunk_large_mb} MiB: ${nl}'
	if ms < 0 || ml < 0 {
		println('skip: no peak resident size on this system')
		return
	}
	bar := rchunk_mb_slack * f64(chunk_large_mb)
	assert ml - ms <= bar, 'rchunks: ${chunk_large_mb} levels peak ${ml:.1f} MB, 1 level ${ms:.1f} MB — ${ml - ms:.1f} MB apart, over ${bar:.1f} (${rchunk_mb_slack} MB a level): each level\'s bytes chunk is kept'
}

fn test_a_loop_of_scalar_names_reading_chunks_gives_each_rounds_chunk_back() {
	if !fop_cc() {
		return
	}
	dir := fop_dir('chunks')
	defer {
		os.rmdir_all(dir) or {}
	}
	small := fop_input(dir, chunk_small_mb)
	large := fop_input(dir, chunk_large_mb)
	cx := testenv.cx_bin()
	p := os.join_path(dir, 'chunks.cx')
	os.write_file(p, chunk_program) or { panic(err) }
	out := os.join_path(dir, 'chunks')
	b := fop_sh('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(p)} -o ${os.quoted_path(out)} < ${os.quoted_path(small)} > /dev/null')
	assert b.exit_code == 0, 'chunks: the --native-only build exits ${b.exit_code}: ${b.output}'
	for mb in [chunk_small_mb, chunk_large_mb] {
		w := fop_sh('env HOME=${os.quoted_path(dir)} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(p)} < ${os.quoted_path(os.join_path(dir, 'in-${mb}.txt'))}')
		assert w.exit_code == 0, 'walker ${mb} MiB: exits ${w.exit_code}: ${w.output}'
		assert w.output == '${mb * 1048576} ${mb}\n', 'walker ${mb} MiB: ${w.output}'
	}
	ns, ms := fop_run_in(dir, out, small, 'small')
	assert ns == '${chunk_small_mb * 1048576} ${chunk_small_mb}\n', 'native ${chunk_small_mb} MiB: ${ns}'
	nl, ml := fop_run_in(dir, out, large, 'large')
	assert nl == '${chunk_large_mb * 1048576} ${chunk_large_mb}\n', 'native ${chunk_large_mb} MiB: ${nl}'
	if ms < 0 || ml < 0 {
		println('skip: no peak resident size on this system')
		return
	}
	assert ml - ms <= fold_peak_slack_mb, 'chunks: ${chunk_large_mb} MiB read peaks ${ml:.1f} MB, ${chunk_small_mb} MiB ${ms:.1f} MB — ${ml - ms:.1f} MB apart, over the ${fold_peak_slack_mb} MB slack: the rounds\' chunks are kept'
}
