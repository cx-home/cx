module main

import os
import testenv

// native_while_lazy_test.v — cx-private#2046 (k-nucleotide's dna): a def whose
// body chains [?drop-while S [using F]], [?drop 1 …] and [?take-while …
// [using F]] over a single-use line iterator ([$io:line-iter], as run.cx hands
// main-lines stdin's lines) or over a sequence runs in native code. On 2850b6a8
// the compiled tree refused the directive forms ('refused (lines) at
// cx.ProgramDirective take-while'), so dna fell back ('ran on the walker (no
// compiled tree)'), and a compiled [?drop N S] over a lazy iterator bailed (a
// def joining [?drop 1 $lines] read 'its unit is not in the image'). Each stays
// lazy — the walker's own filter / drop iterators, no item collected. Built
// with `cx build --native --native-only` the program writes an executable (no
// 'fell back' line), the executable answers the walker's answer under
// CX_NATIVE_STRICT=list, and CX_NATIVE=0 answers the same.

const ntw_defs = "[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/io' as=io]
[?def dna (\$lines) [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]]
  [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]] '']]]
[?def body (\$lines) [\$str:join [?drop 1 \$lines] '']]
"

fn ntw_input() string {
	p := os.join_path(os.temp_dir(), 'cx-ntw-in-${os.getpid()}.txt')
	os.write_file(p, '>ONE\nx\n>THREE x\nacg\ntTa\n>FOUR\nggg\n') or { panic(err) }
	return p
}

fn ntw_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn ntw_check(name string, src string, want string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.trim_space() == want, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == want, '${name} CX_NATIVE=0 ${interp.output}'
	if !ntw_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-ntw-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)}")
	assert !run.output.contains('fell back'), '${name} strict run fell back: ${run.output}'
	assert run.exit_code == 0, '${name} strict run: ${run.output}'
	assert run.output.trim_space() == want, '${name} native ${run.output} vs walker ${want}'
}

// k-nucleotide.cx:19 — dna over the input's lines, a single-use iterator
fn test_dna_over_a_line_iterator_runs_native() {
	p := ntw_input()
	defer {
		os.rm(p) or {}
	}
	ntw_check('lines', ntw_defs + "[\$dna [\$io:line-iter [\$io:open '${p}' 'r']]]", 'ACGTTA')
}

// the same chain over a sequence of strings
fn test_dna_over_a_sequence_runs_native() {
	ntw_check('seq', ntw_defs + "[\$dna ('>ONE', 'x', '>THREE x', 'acg', 'tTa', '>FOUR', 'ggg')]", 'ACGTTA')
}

// [?drop 1 S] over the line iterator, joined
fn test_a_drop_over_a_line_iterator_runs_native() {
	p := ntw_input()
	defer {
		os.rm(p) or {}
	}
	ntw_check('drop', ntw_defs + "[\$body [\$io:line-iter [\$io:open '${p}' 'r']]]", "'x>THREE xacgtTa>FOURggg'")
}

// https://github.com/cx-home/cx-private/issues/2121 (S2): dna's chain under the
// join is ONE native loop — the lines read in blocks off the handle's own
// read-ahead, the two predicates inlined — not one walker iterator pull and one
// closure call a line. The trace counts the lines the loop pulled and the
// blocks it read them in: 20,003 lines in at most 3 blocks (about 1 MB a
// block). On 68d6f3443 dna was called through the evaluator ('an opaque
// answer') and no 'line join' line was printed. CX_NATIVE_LINE_JOIN=0 is the
// off arm in the same executable (the walker's chain at a host site) and
// answers the same. After the loop the handle stands where the walker's pulls
// leave it: past the line the take-while refused.
fn ntw_big_input() (string, string) {
	p := os.join_path(os.temp_dir(), 'cx-ntw-big-${os.getpid()}.txt')
	mut sb := []string{}
	sb << '>ONE x'
	sb << 'acgtacgt'
	sb << '>THREE y'
	mut want := []string{}
	for i in 0 .. 20000 {
		l := if i % 2 == 0 { 'ggtattttaatttatagtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtac' } else { 'tttt' }
		sb << l
		want << l.to_upper()
	}
	sb << '>FOUR z'
	sb << 'ccc'
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p, want.join('')
}

fn ntw_build(name string, src string, stdin string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-ntw-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 0${if stdin != '' { ' < ' + os.quoted_path(stdin) } else { ' < /dev/null' }}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	return dir, out
}

fn ntw_run(dir string, out string, envs string) os.Result {
	return os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} ${envs} ${os.quoted_path(out)}")
}

fn test_dna_line_join_reads_blocks_not_lines() {
	if !ntw_kit() {
		return
	}
	p, want := ntw_big_input()
	defer {
		os.rm(p) or {}
	}
	src := ntw_defs + "[?def main-lines (\$lines) [?let [= \$d [\$dna \$lines]] [?str \"{[\$str:length \$d]}:{[\$str:slice \$d 0 30]}\"]]]\n[?lib 'cx-stdlib/env' as=env]\n[?do [\$io:write-file \"/dev/stdout\" [\$main-lines [\$io:line-iter [\$io:open '${p}' 'r']]]] [\$env:exit 0]]"
	w := '${want.len}:${want[..30]}'
	cx := testenv.cx_bin()
	walker := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, 'walker: ${walker.output}'
	assert walker.output.contains(w), 'walker ${walker.output} vs ${w}'
	dir, out := ntw_build('big', src, p)
	defer {
		os.rmdir_all(dir) or {}
	}
	on := ntw_run(dir, out, 'CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1')
	assert on.exit_code == 0, 'native: ${on.output}'
	assert on.output.contains(w), 'native answer: ${on.output}'
	// the default block is 128 KB since cx-private#2121 P5: the 640 KB input in
	// 4 blocks; CX_NATIVE_RSS_FLOOR=0 (the 1 MB block, as before) reads it in 1
	assert on.output.contains('cx-native: line join, 20004 line(s) in 4 block(s) of the handle'), 'no block read of the lines: ${on.output}'
	mb := ntw_run(dir, out, 'CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 CX_NATIVE_RSS_FLOOR=0')
	assert mb.exit_code == 0, 'floor-off arm: ${mb.output}'
	assert mb.output.contains(w), 'floor-off arm answer: ${mb.output}'
	assert mb.output.contains('cx-native: line join, 20004 line(s) in 1 block(s) of the handle'), 'floor-off arm blocks: ${mb.output}'
	off := ntw_run(dir, out, 'CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 CX_NATIVE_LINE_JOIN=0')
	assert off.exit_code == 0, 'off arm: ${off.output}'
	assert off.output.contains(w), 'off arm answer: ${off.output}'
	assert off.output.contains('line join off'), 'off arm trace: ${off.output}'
	assert !off.output.contains('block(s) of the handle'), 'off arm read blocks: ${off.output}'
}

// the handle after the join: the next read-line answers the line after the one
// the take-while refused ('>FOUR' pulled, 'ggg' next), as on the walker
fn test_dna_line_join_leaves_the_handle_where_the_walker_does() {
	p := ntw_input()
	defer {
		os.rm(p) or {}
	}
	ntw_check('rest', ntw_defs + "[?def rest impure (\$h) [?let [= \$d [\$dna [\$io:line-iter \$h]]] [?str \"{\$d}|{[\$io:read-line \$h]}\"]]]\n[\$rest [\$io:open '${p}' 'r']]", "'ACGTTA|ggg'")
}

// the same dna over /dev/stdin as a pipe: no file size to size the answer by,
// so the loop grows its buffer — the lines still read in blocks, the answer the
// walker's (design-private2121d, 20:28 ET 12-04)
fn test_dna_line_join_over_a_pipe() {
	if !ntw_kit() {
		return
	}
	p, want := ntw_big_input()
	defer {
		os.rm(p) or {}
	}
	src := ntw_defs + "[?def main-lines (\$lines) [?let [= \$d [\$dna \$lines]] [?str \"{[\$str:length \$d]}:{[\$str:slice \$d 0 30]}\"]]]\n[?lib 'cx-stdlib/env' as=env]\n[?do [\$io:write-file \"/dev/stdout\" [\$main-lines [\$io:line-iter [\$io:open '/dev/stdin' 'r']]]] [\$env:exit 0]]"
	w := '${want.len}:${want[..30]}'
	dir, out := ntw_build('pipe', src, p)
	defer {
		os.rmdir_all(dir) or {}
	}
	on := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c 'cat ${p} | env HOME=${dir} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${out}'")
	assert on.exit_code == 0, 'pipe: ${on.output}'
	assert on.output.contains(w), 'pipe answer: ${on.output}'
	// a pipe's block is the full default block (128 KB since cx-private#2121 P5)
	assert on.output.contains('cx-native: line join, 20004 line(s) in 4 block(s) of the handle'), 'pipe blocks: ${on.output}'
}
