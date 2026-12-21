module main

import os
import testenv

// native_str_back_test.v — https://github.com/cx-home/cx-private/issues/2121
// (S2b): a def's string answer of 8 MB or more, made in a big chunk of its
// call's arena, is read back a piece at a time, and each page it has copied is
// given back as it goes (str_answer_back). Before, from_native cloned the answer
// while the arena still held it, and vgc zero-filled the clone's block first, so
// both copies were resident at once: k-nucleotide's full port peaked at 244 MB
// against 125 MB for its read alone. The program is k-nucleotide's shape
// (native_par_rec_test.v): dna's line join stays in dna's own unit next to
// main-lines' [par] map, so its 8.8 MB answer crosses back as a string. Built
// with `cx build --native --native-only`, the executable prints the trace line
// 'string answer read back in pieces', and its answer equals the answer with
// CX_NATIVE_STR_BACK=0 (the clone, the off arm, which prints no such line) and
// the walker's. On core main 1460b7178 no run printed the line.

const sb_kn = "[?lib 'cx-stdlib/strings' as=str]

[?const wanted ('GGT', 'GGTA', 'GGTATT', 'GGTATTTTAATT', 'GGTATTTTAATTTATAGT')]

[?def dna (\$lines)
  [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]]
                                      [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]
                         '']]]

[?def frequency-table (\$dna \$k)
  [?let [= \$total [+ [- [\$str:length \$dna] \$k] 1]]
        [= \$lines [?for [in \$m [\$str:windows \$dna \$k]] [group-by \$m] [order-by \$count desc \$m desc]
                    [yield [\$str:format \"{} {:.3f}\\n\" (\$m, [/ [* 100 \$count] \$total])]]]]
    [\$concat [\$str:join \$lines ''] \"\\n\"]]]

[?def occurrences (\$dna \$s)
  [?let [= \$n [\$count [?for [in \$m [\$str:windows \$dna [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
    [?str \"{\$n}\\t{\$s}\\n\"]]]

[?def main-lines scope=public (\$lines)
  [?let [= \$dna [\$dna \$lines]]
    [\$str:join [?map (1, 2, [?splice \$wanted])
                 [using [?fn (\$job) [?match \$job
                                      [case _::int [\$frequency-table \$dna \$job]]
                                      [else [\$occurrences \$dna \$job]]]]]
                 [par]]
               '']]]
"

const sb_run = "[?lib './kn.cx' as=s]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?do [\$io:write-file \"/dev/stdout\" [\$s:main-lines [\$io:line-iter [\$io:open \"/dev/stdin\" \"r\"]]]]
     [\$env:exit 0]]
"

fn sb_run_in(dir string, cmd string) os.Result {
	return os.execute("cd ${os.quoted_path(dir)} && perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${cmd}")
}

// sb_big writes the run's input: 160,000 lines of 50-60 letters under '>THREE'
// (an 8,799,985-byte answer, over the read-back's two 4 MB pieces, its line
// lengths uneven so a piece edge falls inside a line)
fn sb_big(path string) {
	pats := ['ggtattttaatttatagtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtac',
		'ttttaaaaccccggggttttaaaaccccggggttttaaaaccccggggttttaaaacccc',
		'acgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacga']
	mut sb := []string{cap: 160006}
	sb << '>ONE x'
	sb << 'acgt'
	sb << '>THREE y'
	for i in 0 .. 160000 {
		sb << pats[i % 3][..50 + i % 11]
	}
	sb << '>FOUR z'
	sb << 'ccc'
	os.write_file(path, sb.join('\n') + '\n') or { panic(err) }
}

fn test_a_big_string_answer_is_read_back_in_pieces() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-strback-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'kn.cx'), sb_kn) or { panic(err) }
	os.write_file(os.join_path(dir, 'kn.run.cx'), sb_run) or { panic(err) }
	os.write_file(os.join_path(dir, 'small.txt'), '>ONE\nAAAA\n>THREE\nggtattttaatttatagtacgt\nGGTACC\n>FOUR\nCC\n') or {
		panic(err)
	}
	sb_big(os.join_path(dir, 'in.txt'))
	b := sb_run_in(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all kn.run.cx -o out -- < small.txt')
	assert b.exit_code == 0, 'kn builds --native: ${b.output}'
	on := sb_run_in(dir, 'CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ./out < in.txt 2> on.err > on.txt')
	on_err := os.read_file(os.join_path(dir, 'on.err')) or { '' }
	assert on.exit_code == 0, 'native run: ${on_err}'
	assert !on_err.contains('fell back'), 'native run fell back: ${on_err}'
	assert on_err.contains('cx-native: string answer read back in pieces, 8799985 B'), 'dna answer not read back in pieces: ${on_err.split_into_lines().filter(it.contains('read back') || it.contains('dna')).join(' | ')}'
	off := sb_run_in(dir, 'CX_NATIVE_STR_BACK=0 CX_NATIVE_TRACE=1 ./out < in.txt 2> off.err > off.txt')
	off_err := os.read_file(os.join_path(dir, 'off.err')) or { '' }
	assert off.exit_code == 0, 'off arm: ${off_err}'
	assert !off_err.contains('read back in pieces'), 'off arm read back in pieces'
	w := sb_run_in(dir, 'CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all kn.run.cx < in.txt > w.txt')
	assert w.exit_code == 0, 'walker: ${w.output}'
	on_out := os.read_file(os.join_path(dir, 'on.txt')) or { '' }
	off_out := os.read_file(os.join_path(dir, 'off.txt')) or { '' }
	w_out := os.read_file(os.join_path(dir, 'w.txt')) or { '' }
	assert on_out.starts_with('T 29.036\nA 26.171\n'), 'native answer: ${on_out#[..200]}'
	assert on_out == off_out, 'native answer differs from the off arm: ${on_out#[..200]} vs ${off_out#[..200]}'
	assert on_out == w_out, 'native answer differs from the walker: ${on_out#[..200]} vs ${w_out#[..200]}'
}
