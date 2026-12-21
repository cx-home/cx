module main

import os
import testenv

// native_rss_floor_test.v — https://github.com/cx-home/cx-private/issues/2121
// P4 native-rss-floor (design-private2121f, APPLES-CHECK M1 / M2): k-nucleotide's
// native OUT peaked 2.0 MB over the same-algorithm Go on a near-empty input and
// 3.2 MB over it at 25M. Two of the causes are the program's line join and the
// read-back of its answer:
//   M1 — the fused line join (gen_ljoin) took a zeroed 1 MB + 64 KB block at its
//        first call (vgc's malloc_noscan memsets it: every page resident), for
//        an input of a few bytes too;
//   M2 — str_answer_back copies a 4 MB piece before it gives the copied pages
//        back, so the answer is resident with 4 MB over it, and the 1 MB block
//        stays resident for the whole read.
// The floor (P4 built it behind CX_NATIVE_RSS_FLOOR=1; P5 makes it the DEFAULT,
// design-private2121h, issuecomment-7441470086: a bar read with a switch set is
// not a read of the cx a user runs) sizes the block by the bytes the file holds
// past the reader and allocates it uninitialized (CX_NATIVE_LBLK_LAZY), takes a
// 128 KB block (CX_NATIVE_LINE_BLOCK) and reads back 256 KB pieces
// (CX_NATIVE_STR_BACK_PIECE). CX_NATIVE_RSS_FLOOR=0 is the off arm (run time,
// one executable for both arms): the zeroed 1 MB block and the 4 MB piece, as
// before P4. The test builds k-nucleotide's shape (native_str_back_test.v) once
// and reads both arms' peak resident set (the least of 3 runs): on a near-empty
// input the DEFAULT arm is at least 768 KB under the off arm, and on the 8.8 MB
// answer at least 2 MB under it, with every answer equal. On core main
// f6b23beb7 (P4, the floor default off) a plain run and CX_NATIVE_RSS_FLOOR=0
// read the same peak (red).

const rf_kn = "[?lib 'cx-stdlib/strings' as=str]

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

const rf_run = "[?lib './kn.cx' as=s]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?do [\$io:write-file \"/dev/stdout\" [\$s:main-lines [\$io:line-iter [\$io:open \"/dev/stdin\" \"r\"]]]]
     [\$env:exit 0]]
"

fn rf_run_in(dir string, cmd string) os.Result {
	return os.execute("cd ${os.quoted_path(dir)} && perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${cmd}")
}

// rf_big writes the run's input: 160,000 lines of 50-60 letters under '>THREE'
// (an 8,799,985-byte answer, over the read-back's two 4 MB pieces, its line
// lengths uneven so a piece edge falls inside a line)
fn rf_big(path string) {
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

// rf_peak_kb runs OUT on IN with ENV three times and answers the least peak
// resident set in KB (macOS /usr/bin/time -l, Linux /usr/bin/time -f %M), and
// the last run's output; 0 when the box has no such timer
fn rf_peak_kb(dir string, env string, input string, tag string) (i64, string) {
	mut best := i64(0)
	for i in 0 .. 3 {
		cmd := $if macos {
			'${env} /usr/bin/time -l ./out < ${input} > ${tag}.txt 2> ${tag}.err'
		} $else {
			'${env} /usr/bin/time -f "%M maxkb" ./out < ${input} > ${tag}.txt 2> ${tag}.err'
		}
		r := rf_run_in(dir, cmd)
		e := os.read_file(os.join_path(dir, '${tag}.err')) or { '' }
		assert r.exit_code == 0, '${tag} run ${i}: ${e}'
		mut kb := i64(0)
		for l in e.split_into_lines() {
			f := l.fields()
			$if macos {
				if l.contains('maximum resident set size') && f.len > 0 {
					kb = f[0].i64() / 1024
				}
			} $else {
				if l.ends_with(' maxkb') && f.len > 0 {
					kb = f[0].i64()
				}
			}
		}
		if kb > 0 && (best == 0 || kb < best) {
			best = kb
		}
	}
	return best, os.read_file(os.join_path(dir, '${tag}.txt')) or { '' }
}

fn test_a_plain_run_takes_the_lazy_line_block_and_the_small_read_back_piece() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	if !os.exists('/usr/bin/time') {
		println('skip: no /usr/bin/time to read a peak with')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-rssfloor-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'kn.cx'), rf_kn) or { panic(err) }
	os.write_file(os.join_path(dir, 'kn.run.cx'), rf_run) or { panic(err) }
	os.write_file(os.join_path(dir, 'small.txt'), '>ONE\nAAAA\n>THREE\nggtattttaatttatagtacgt\nGGTACC\n>FOUR\nCC\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'tiny.txt'), '>THREE\nACGT\n') or { panic(err) }
	rf_big(os.join_path(dir, 'in.txt'))
	b := rf_run_in(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all kn.run.cx -o out -- < small.txt')
	assert b.exit_code == 0, 'kn builds --native: ${b.output}'
	// near-empty input (M1)
	// d = the off arm (CX_NATIVE_RSS_FLOOR=0, as before P4), f = a plain run
	d0, d0_out := rf_peak_kb(dir, 'CX_NATIVE_RSS_FLOOR=0', 'tiny.txt', 'd0')
	f0, f0_out := rf_peak_kb(dir, '', 'tiny.txt', 'f0')
	println('near-empty input: CX_NATIVE_RSS_FLOOR=0 ${d0} KB, default ${f0} KB (${d0 - f0} KB less)')
	assert d0_out.starts_with('T 25.000\n'), 'off arm answer: ${d0_out#[..120]}'
	assert f0_out == d0_out, 'default arm answer differs on the near-empty input: ${f0_out#[..120]}'
	if d0 > 0 && f0 > 0 {
		assert f0 <= d0 - 768, 'near-empty input: default arm ${f0} KB not 768 KB under the off arm ${d0} KB'
	}
	// a plain run's trace names its block: the tiny input's 12 bytes, lazy
	tr := rf_run_in(dir, 'CX_NATIVE_TRACE=1 ./out < tiny.txt 2> tr.err > tr.txt')
	tr_err := os.read_file(os.join_path(dir, 'tr.err')) or { '' }
	assert tr.exit_code == 0, 'default arm traced: ${tr_err}'
	assert tr_err.contains('cx-native: line join block 12 B, lazy'), 'default arm: no lazy 12-byte block: ${tr_err.split_into_lines().filter(it.contains('line join')).join(' | ')}'
	// the off arm's trace names no block: the 1 MB zeroed block, as before
	tr0 := rf_run_in(dir, 'CX_NATIVE_RSS_FLOOR=0 CX_NATIVE_TRACE=1 ./out < tiny.txt 2> tr0.err > tr0.txt')
	tr0_err := os.read_file(os.join_path(dir, 'tr0.err')) or { '' }
	assert tr0.exit_code == 0, 'off arm traced: ${tr0_err}'
	assert !tr0_err.contains('cx-native: line join block'), 'off arm: a block other than the 1 MB zeroed one: ${tr0_err.split_into_lines().filter(it.contains('line join block')).join(' | ')}'
	// the 8.8 MB answer (M2: the block and the read-back piece)
	d1, d1_out := rf_peak_kb(dir, 'CX_NATIVE_RSS_FLOOR=0', 'in.txt', 'd1')
	f1, f1_out := rf_peak_kb(dir, '', 'in.txt', 'f1')
	println('8.8 MB answer: CX_NATIVE_RSS_FLOOR=0 ${d1} KB, default ${f1} KB (${d1 - f1} KB less)')
	assert d1_out.starts_with('T 29.036\nA 26.171\n'), 'off arm answer: ${d1_out#[..120]}'
	assert f1_out == d1_out, 'default arm answer differs on the 8.8 MB answer: ${f1_out#[..120]}'
	if d1 > 0 && f1 > 0 {
		assert f1 <= d1 - 2048, '8.8 MB answer: default arm ${f1} KB not 2 MB under the off arm ${d1} KB'
	}
	// each switch alone keeps the answer
	for env in ['CX_NATIVE_RSS_FLOOR=1', 'CX_NATIVE_LBLK_LAZY=0', 'CX_NATIVE_LBLK_LAZY=1', 'CX_NATIVE_LINE_BLOCK=4096',
		'CX_NATIVE_LINE_BLOCK=1048576', 'CX_NATIVE_STR_BACK_PIECE=65536', 'CX_NATIVE_STR_BACK_PIECE=4194304'] {
		r := rf_run_in(dir, '${env} ./out < in.txt > one.txt 2> one.err')
		assert r.exit_code == 0, '${env}: ${os.read_file(os.join_path(dir, 'one.err')) or { '' }}'
		one := os.read_file(os.join_path(dir, 'one.txt')) or { '' }
		assert one == d1_out, '${env}: the answer differs: ${one#[..120]}'
	}
}
