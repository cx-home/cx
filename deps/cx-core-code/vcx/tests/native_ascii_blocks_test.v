module main

import os
import testenv

// native_ascii_blocks_test.v — the generated str-length and str-slice read an
// ASCII text 64 bytes a step (https://github.com/cx-home/cx-private/issues/2052,
// reverse-complement's time row). A native unit counted a text's characters a
// byte a step (one per UTF-8 lead byte) and, before a slice, tested the bytes
// up to the slice's end for ASCII a word a step with a leave in the loop —
// neither is a loop the C compiler makes wide. reverse-complement's `letters`
// asks the length of every 1 MiB chunk it reads and cuts the last 127
// characters off it: its unit spent ~27 % of the program's user time in those
// two loops. A C harness of them over 254 texts of 1 MiB (the row's input;
// STREAMS/state/measure/bin/native-fable-y/h1/h.c, box-2 arm64, cc -O2, best of
// 20): the length 34.7 ms -> 3.6 ms, the slice's test 8.3 ms -> 3.6 ms.
// cxn_asc answers how many bytes at a text's start are ASCII, 64 at a step
// with no leave inside a step; the length is that many characters plus the
// lead bytes after them, and a slice whose end lies inside them cuts bytes.
// CX_NATIVE_ASCII_BLOCKS=0 at generation: the loops before.
//
// Here texts with an ASCII start of every length 0..149 (the first non-ASCII
// character at every offset of a 64-byte step and of a word), with and
// without a non-ASCII character after it, answer the walker's lengths and
// slices in both arms, and the units carry the marks.

const nab_program = '[?lib \'cx-stdlib/strings\' as=str]
[?def cut (\$text \$a \$b) [\$concat [\$str:slice \$text \$a \$b] \';\']]
[?def run (\$n)
  [?loop [= \$k 0] [= \$sum 0] [= \$acc \'\']
    [?if [= \$k \$n]
      [then [break {sum: \$sum, cuts: \$acc}]]
      [else [?let [= \$pre [\$str:repeat \'a\' \$k]]
                  [= \$t [\$concat \$pre \'é✓\' [\$str:repeat \'b\' [% [* \$k 7] 70]]]]
                  [= \$u [\$concat \$pre [\$str:repeat \'c\' 70]]]
              [continue [+ \$k 1]
                        [% [+ [* \$sum 3] [\$str:length \$t] [* 5 [\$str:length \$u]] [\$str:length \$pre]] 1000003]
                        [\$concat \$acc [\$cut \$t [- \$k 2] [+ \$k 3]] [\$cut \$u [- \$k 2] [+ \$k 3]]
                                 [\$cut \$t 1 \$k] [\$cut \$u [+ \$k 60] [+ \$k 200]] [\$cut \$t [+ \$k 2] [+ \$k 9]] "\\n"]]]]]]]
[\$run 150]
'

fn nab_all_units(emit string) string {
	mut all := ''
	for f in os.ls(emit) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(emit, f)) or { '' }
		}
	}
	return all
}

fn test_lengths_and_slices_of_ascii_starts_answer_the_walker_in_blocks() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nab-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'ab.cx')
	os.write_file(prog, nab_program) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, walker.output
	assert walker.output.starts_with('{sum: 352884, cuts: \'é✓;ccc;;ccccccccccc;✓;\\naé✓b;accc;a;ccccccccccc;✓bbbbbbb;\\n'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['1', '0'] {
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		emit := os.join_path(dir, 'emit${arm}')
		r := os.execute('env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_ASCII_BLOCKS=${arm} CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, r.output
		lines := r.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'the run never answered natively (switch ${arm}): ${r.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native (switch ${arm}) differs from the walker'
		units := nab_all_units(emit)
		lengths := units.count('/* cxn str-length blocks */')
		slices := units.count('/* cxn str-slice blocks */')
		bytewise := units.count('& 0xC0) != 0x80) t')
		if arm == '1' {
			// run's three lengths and cut's slice, in every unit that holds them
			assert lengths >= 3, 'the lengths are not read in blocks (${lengths} marks)'
			assert slices >= 1, 'the slices are not tested in blocks (${slices} marks)'
		} else {
			assert lengths == 0 && slices == 0, 'the switch off still marks ${lengths} lengths, ${slices} slices'
			assert bytewise >= 3, 'the switch off: ${bytewise} byte-a-step lengths (want run\'s three)'
		}
	}
}
