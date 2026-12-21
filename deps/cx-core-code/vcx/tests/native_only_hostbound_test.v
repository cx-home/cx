module main

import os
import testenv

// native_only_hostbound_test.v — https://github.com/cx-home/cx-core-code/issues/423. The host-bound rule
// (https://github.com/cx-home/cx-core-code/issues/371) refuses a unit with more host call sites than native
// operations: a cost heuristic for the default tier. `strings:to-int` is one host call and no native
// operation, so the rule refused it, and `cx build --native --native-only` counted that refusal as code
// that ran outside native code. Every one of the ten Benchmarks Game programs (run.cx:
// `[$str:to-int [$nth [$env:argv] 2]]`) then wrote no executable (rc 3), and cx-private's native time guard
// read 0 of 10 after every merge.
//
// --native-only asks for native code or no executable, so the build trains with the rule off. Plain
// --native keeps the rule. The test names the rule on (CX_NATIVE_HOSTBOUND=1); testenv turns it off for
// the rest of the native set.

const nohb_lib = '[?def body (\$n) [?reduce [\$range 1 \$n] [using [?fn (\$a \$i) [+ \$a [* \$i \$i]]]] [init 0]]]
[?def main scope=public (\$n) [\$string [\$body \$n]]]
'

const nohb_run = "[?lib './lib.cx' as=s]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?do [\$io:write-file \"/dev/stdout\" [\$s:main [\$str:to-int [\$nth [\$env:argv] 2]]]]
     [\$env:exit 0]]
"

fn test_native_only_builds_a_run_whose_top_level_calls_to_int_with_the_host_bound_rule_on() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nohb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'lib.cx'), nohb_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), nohb_run) or { panic(err) }
	out := os.join_path(dir, 'n')
	hd := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_HOSTBOUND=1'
	walker := os.execute('${hd} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all run.cx 1000 < /dev/null')
	assert walker.exit_code == 0, walker.output
	assert walker.output == '333833500', walker.output
	b := os.execute("${hd} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o n -- 1000 < /dev/null")
	assert b.exit_code == 0, '--native-only build with the host-bound rule on (rc ${b.exit_code}): ${b.output}'
	assert !b.output.contains('fell back'), b.output
	assert os.exists(out), 'no executable: ${b.output}'
	r := os.execute('${hd} CX_NATIVE_STRICT=top ./n 1000 < /dev/null')
	assert r.exit_code == 0, 'OUT under CX_NATIVE_STRICT=top: ${r.output}'
	assert r.output == walker.output, 'native ${r.output} vs walker ${walker.output}'
}

// The built executable (OUT) generates a def whose record its training run did not keep (a `?for` over
// `re:find-all` in main: 'rec miss main/1'), and only then finds the def's unit in its image. The
// host-bound rule ran on that generation in OUT as well, so a def the training run generated with the rule
// off (main: 7 host call sites, 1 native operation) was refused before the image lookup, and the
// --native-only check (CX_NATIVE_STRICT=top, no CX_NATIVE_HOSTBOUND) read it as code that ran outside
// native code. reverse-complement wrote no executable after the first fix and the guard read 9 of 10
// (cx-private train498/ten.rc). The rule decides what the training run generates; OUT looks up what it
// generated and keeps no rule of its own, as it keeps no host-bound mark (native_unit_of's hbm).
const nohb_rc_lib = r'[?lib "cx-stdlib/re" as=re]
[?lib "cx-stdlib/strings" as=str]
[?const section [$re:compile "(>[^\n]*)\n([^>]*)"]]
[?const line [$re:compile ".{1,4}"]]
[?def reversed ($s)
  [?let [= $letters [$str:translate [$str:reverse [$str:replace [$re:group $s 2] "\n" ""]] "ACGT" "TGCA"]]
    [$concat [$re:group $s 1] "\n" [$str:join [$re:find-all-text $line $letters] "\n"] "\n"]]]
[?def main scope=public ($fasta)
  [$str:join [?for [in $s [$re:find-all $section $fasta]] [yield [$reversed $s]]] ""]]
'

const nohb_rc_run = r'[?lib "./lib.cx" as=s]
[?lib "cx-stdlib/env" as=env]
[?lib "cx-stdlib/io" as=io]
[?do [$io:write-file "/dev/stdout" [$s:main [$io:read-file "/dev/stdin"]]]
     [$env:exit 0]]
'

fn test_native_only_out_finds_a_host_bound_def_the_training_run_generated() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nohb_rc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'lib.cx'), nohb_rc_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), nohb_rc_run) or { panic(err) }
	os.write_file(os.join_path(dir, 'in.txt'), '>one\nACGTAC\nGG\n>two\nTTAG\n') or { panic(err) }
	out := os.join_path(dir, 'n')
	hd := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_HOSTBOUND=1'
	walker := os.execute('${hd} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all run.cx < in.txt')
	assert walker.exit_code == 0, walker.output
	assert walker.output == '>one\nCCGT\nACGT\n>two\nCTAA\n', walker.output
	b := os.execute("${hd} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o n < in.txt")
	assert b.exit_code == 0, '--native-only build of a host-bound main (rc ${b.exit_code}): ${b.output}'
	assert !b.output.contains('fell back'), b.output
	assert os.exists(out), 'no executable: ${b.output}'
	for mode in ['top', 'list'] {
		r := os.execute('${hd} CX_NATIVE_STRICT=${mode} ./n < in.txt')
		assert r.exit_code == 0, 'OUT under CX_NATIVE_STRICT=${mode}: ${r.output}'
		assert r.output == walker.output, 'native ${r.output} vs walker ${walker.output}'
	}
}

// A plain --native build trains with the rule on: its training run refuses a host-bound unit and keeps
// no unit of it in the image. OUT generates a unit whose record it misses (here the top-level form,
// 'rec miss /0') and, keeping no rule of its own (1773c61aa), generated past the rule a host-bound unit
// its image does not hold; a pure one would then be built at run time, the cost the rule exists to keep
// off (cx-core-code#371; the core judge's case 3, issuecomment-7667962443). In OUT the rule refuses
// exactly the units its image does not hold: after 'cx-native: gen /0 ' the next 'cx-native: refused'
// line reads ' at host-bound (by design, cx-core-code#371): ', no unit is built at run time, and the answer is the walker's.
const nohb_held_lib = r'[?lib "cx-stdlib/strings" as=str]
[?def hb scope=public ($n) [$str:to-int [$str:trim [$string $n]]]]
[?def twice scope=public ($x) [* [+ $x $x] 1]]
'

const nohb_held_run = r'[?lib "./lib.cx" as=s]
[?lib "cx-stdlib/env" as=env]
[?lib "cx-stdlib/io" as=io]
[?do [$io:write-file "/dev/stdout" [$string [$s:twice [$s:hb 21]]]]
     [$env:exit 0]]
'

fn test_native_out_refuses_a_host_bound_unit_its_image_does_not_hold() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nohb_held_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'lib.cx'), nohb_held_lib) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), nohb_held_run) or { panic(err) }
	out := os.join_path(dir, 'n')
	hd := 'cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE_HOSTBOUND=1'
	walker := os.execute('${hd} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all run.cx < /dev/null')
	assert walker.exit_code == 0, walker.output
	assert walker.output == '42', walker.output
	b := os.execute("${hd} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --allow-all run.cx -o n < /dev/null")
	assert b.exit_code == 0, 'plain --native build (rc ${b.exit_code}): ${b.output}'
	assert os.exists(out), 'no executable: ${b.output}'
	r := os.execute('${hd} CX_NATIVE_TRACE=1 ./n < /dev/null 2> trace.txt')
	tr := os.read_file(os.join_path(dir, 'trace.txt')) or { '' }
	assert r.exit_code == 0, 'OUT (rc ${r.exit_code}): ${r.output} ${tr}'
	assert r.output == walker.output, 'native ${r.output} vs walker ${walker.output}'
	lines := tr.split_into_lines()
	mut at := -1
	for i, l in lines {
		if l.starts_with('cx-native: gen /0 ') {
			at = i
			break
		}
	}
	assert at >= 0, 'OUT generated no top-level unit: ${tr}'
	refused := lines[at..].filter(it.starts_with('cx-native: refused '))
	assert refused.len > 0 && refused[0].contains(' at host-bound (by design, cx-core-code#371): '), 'OUT trace: ${tr}'
	for w in ['tcc built', 'cc builds', 'cc later', 'build failed'] {
		assert !tr.contains(w), 'OUT built a unit at run time (${w}): ${tr}'
	}
}
