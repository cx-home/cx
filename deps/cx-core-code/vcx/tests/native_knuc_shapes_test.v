module main

import os
import testenv

// native_knuc_shapes_test.v — k-nucleotide's shapes run as native code in a
// built program (cx-private#2046, family A: on merge 155's head c1fadec7b,
// box-p-nt155, main-lines "refused at call_d dna" — dna is
// [$str:upper [$str:join [?take-while [?drop 1 [?drop-while LINES [using
// [?fn …]]]] [using [?fn …]]] '']] — and then [$str:windows DNA K] bails in
// frequency-table's and occurrences' [?for]). Built with `cx build --native`,
// the executable runs under CX_NATIVE_STRICT=list: no def leaves native code,
// and the answers equal CX_NATIVE=0's.

const kn_program = "[?lib 'cx-stdlib/strings' as=str]
[?def dna (\$lines)
  [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]]
                                      [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]
                         '']]]
[?def table (\$d \$k)
  [?let [= \$total [+ [- [\$str:length \$d] \$k] 1]]
        [= \$lines [?for [in \$m [\$str:windows \$d \$k]] [group-by \$m] [order-by \$count desc \$m desc]
                    [yield [\$str:format \"{} {:.3f};\" (\$m, [/ [* 100 \$count] \$total])]]]]
    [\$str:join \$lines '']]]
[?def occ (\$d \$s)
  [?let [= \$n [\$count [?for [in \$m [\$str:windows \$d [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
    [?str \"{\$n}:{\$s};\"]]]
[?def main (\$text)
  [?let [= \$d [\$dna [\$str:split-lines \$text]]]
    {d: \$d, t1: [\$table \$d 1], t2: [\$table \$d 2], o: [\$occ \$d 'GGT']}]]
[\$main \">ONE x\\nacgt\\n>THREE y\\nggtac\\nggtgg\\n>FOUR z\\nttt\"]
"

fn kn_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_k_nucleotide_shapes_run_natively_in_a_built_program() {
	if !kn_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nkn_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'kn.cx')
	out := os.join_path(dir, 'kn')
	os.write_file(prog, kn_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains('d: GGTACGGTGG,'), off.output
	assert off.output.contains("o: '2:GGT;'"), off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	fell := run.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, "k-nucleotide's shapes left native code: ${fell}"
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
}
