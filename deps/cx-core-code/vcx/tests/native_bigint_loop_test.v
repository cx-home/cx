module main

import os
import testenv

// native_bigint_loop_test.v — a def whose loop carries [cast … :bigint] values
// runs natively (cx-private#2046 item I: pi-digits' `digits`, Gibbons' spigot
// over exact integers, was refused at `cast`). A bigint is an opaque number in
// native code: [cast N :bigint] and every + - * comparison and $idiv / $string
// over it are the evaluator's own (host sites), so each answer keeps its kind
// (an int beside a bigint stays an int: [$kind-of] reads as in the walker),
// and the answers equal CX_NATIVE=0's.

const bi_program = '[?def digits (\$n)
  [?loop [= \$q 0] [= \$k 0] [= \$acc [cast 0 :bigint]] [= \$den [cast 1 :bigint]] [= \$num [cast 1 :bigint]] [= \$out \'\']
    [?if [= \$q \$n]
      [then [break \$out]]
      [else [?let [= \$k [+ \$k 1]]
                  [= \$odd [+ [* 2 \$k] 1]]
                  [= \$acc [* [+ \$acc [* 2 \$num]] \$odd]]
                  [= \$den [* \$den \$odd]]
                  [= \$num [* \$num \$k]]
                  [= \$d [?if [> \$num \$acc] [then -1] [else [\$idiv [+ [* 3 \$num] \$acc] \$den]]]]
              [?if [or [< \$d 0] [!= \$d [\$idiv [+ [* 4 \$num] \$acc] \$den]]]
                [then [continue \$q \$k \$acc \$den \$num \$out]]
                [else [continue [+ \$q 1] \$k [* [- \$acc [* \$den \$d]] 10] \$den [* \$num 10] [\$concat \$out [\$string \$d]]]]]]]]]]
[?def fact (\$n) [?loop [= \$k 1] [= \$acc [cast 1 :bigint]] [?if [> \$k \$n] [then [break \$acc]] [else [continue [+ \$k 1] [* \$acc \$k]]]]]]
[?def dsign (\$n) [?if [> \$n 0] [then -1] [else [cast 2 :bigint]]]]
[?def big (\$n) [> [\$fact \$n] 1000000]]
{d: [\$digits 40], k: [\$kind-of [\$dsign 3]], f: [\$fact 25], c: [\$big 20], s: [\$string [\$fact 22]]}'

fn bi_run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nbi_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	return off.output, on.output
}

fn test_a_bigint_loop_runs_natively() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := bi_run_pair(bi_program)
	lines := on.split_into_lines()
	fell := lines.filter(it.starts_with('cx-native:') && (it.contains('refused') || it.contains('crun bail')
		|| it.contains('through the evaluator')))
	assert fell.len == 0, 'a bigint loop left native code: ${fell}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains("d: '3141592653589793238462643383279502884197'"), on
	assert on.contains('f: 15511210043330985984000000'), on
	assert on.contains('c: true'), on
	assert on.contains("s: '1124000727777607680000'"), on
	assert on.contains('k: :int'), on
}
