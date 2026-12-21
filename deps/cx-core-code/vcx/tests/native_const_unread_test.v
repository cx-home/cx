module main

import os
import testenv

// native_const_unread_test.v — cx-home/cx-core-code#268: a program built with
// `cx build --native` does not evaluate a const nothing reads. A carried
// module's every [?const] was evaluated when its scope was built: a module
// that holds a compiled pattern for an entry its program never calls compiled
// it at every start (reverse-complement: two patterns, re2 in every run of a
// program that streams).
//
// The module: `lower-pat` (a compiled pattern) and `first-lower` (a call of a
// sibling def over it) are read only by `regexy`, which run.cx names in a
// comment and never calls — OUT neither evaluates them (each a CX_START_TRACE
// line `const unread <module>:<name>`) nor compiles the pattern. `digit-pat`
// is read by `digits`, which run.cx calls; `argv-now` (the run's arguments),
// `argv-second` (a const over it) and `noisy` (it writes a line) are read by
// nothing and are evaluated all the same: their evaluation is not without
// effect. The output — `noisy`'s line too — is the source run's. A build
// under CX_CONST_UNREAD=0 evaluates every const.

const cu_module = "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/strings' as=str]
[?const lower-pat [\$re:compile \"[a-z]+\"]]
[?def pick scope=private pure (\$xs) [\$nth \$xs 1]]
[?const first-lower [\$pick [\$re:find-all-text \$lower-pat 'ab cd']]]
[?const digit-pat [\$re:compile \"[0-9]+\"]]
[?const argv-now [\$env:argv]]
[?const argv-second [\$nth \$argv-now 2]]
[?const noisy [\$io:write-file \"/dev/stdout\" \"the module loads\\n\"]]
[?def regexy scope=public (\$t) [\$concat \$first-lower [\$str:join [\$re:find-all-text \$lower-pat \$t] ',']]]
[?def digits scope=public (\$t) [\$str:join [\$re:find-all-text \$digit-pat \$t] ',']]
"

const cu_run = "[; run.cx — the digits of a text; regexy is the module's other entry ]
[?lib './m.cx' as=s]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?do [\$io:write-file \"/dev/stdout\" [\$concat [\$s:digits 'a1b22c333'] \"\\n\"]] [\$env:exit 0]]
"

fn cu_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// cu_marks answers the `<name>` of each CX_START_TRACE line of PHASE whose
// module is m.cx.
fn cu_marks(out string, phase string) []string {
	mut names := []string{}
	for line in out.split_into_lines() {
		if !line.starts_with('cx-start: ${phase} ') {
			continue
		}
		f := line.all_after('cx-start: ${phase} ').all_before(' ')
		if f.contains('m.cx:') {
			names << f.all_after('m.cx:')
		}
	}
	return names
}

fn test_a_built_native_program_does_not_evaluate_a_const_nothing_reads() {
	if !cu_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-const-unread-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), cu_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), cu_run) or { panic(err) }
	q := os.quoted_path(dir)
	src := os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} --allow-all run.cx out')
	assert src.exit_code == 0, 'the source run: ${src.output}'
	assert src.output == 'the module loads\n1,22,333\n', 'the source run: ${src.output}'
	b :=
		os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} build --native --allow-all run.cx -o p -- train')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	r := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 ./p out 2>err.txt')
	err := os.read_file(os.join_path(dir, 'err.txt')) or { '' }
	assert r.exit_code == 0, 'OUT runs: ${r.output} ${err}'
	assert r.output == src.output, 'OUT answers the source run: ${r.output} vs ${src.output}'
	unread := cu_marks(err, 'const unread')
	evaluated := cu_marks(err, 'scope const')
	println('native_const_unread: unread ${unread} evaluated ${evaluated}')
	for n in ['lower-pat', 'first-lower'] {
		assert n !in evaluated, 'const ${n} is read by nothing and is not evaluated: unread ${unread}, evaluated ${evaluated}'
		assert n in unread, 'const ${n} is unread: ${unread}'
	}
	for n in ['digit-pat', 'argv-now', 'argv-second', 'noisy'] {
		assert n in evaluated, 'const ${n} is evaluated where it loads: unread ${unread}, evaluated ${evaluated}'
		assert n !in unread, 'const ${n} is not unread: ${unread}'
	}
	// the A/B arm: a build under CX_CONST_UNREAD=0 carries no list
	b0 :=
		os.execute('cd ${q} && env HOME=${q} CX_CONST_UNREAD=0 ${os.quoted_path(cx)} build --native --allow-all run.cx -o p0 -- train')
	assert b0.exit_code == 0, 'the program builds --native under CX_CONST_UNREAD=0: ${b0.output}'
	off := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 ./p0 out 2>err0.txt')
	err0 := os.read_file(os.join_path(dir, 'err0.txt')) or { '' }
	assert off.exit_code == 0, 'that OUT runs: ${off.output} ${err0}'
	assert off.output == src.output, 'that OUT answers the source run: ${off.output}'
	assert cu_marks(err0, 'const unread').len == 0, 'CX_CONST_UNREAD=0 leaves no const unread: ${cu_marks(err0,
		'const unread')}'
	for n in ['lower-pat', 'first-lower', 'digit-pat', 'argv-now', 'argv-second', 'noisy'] {
		assert n in cu_marks(err0, 'scope const'), 'CX_CONST_UNREAD=0 evaluates const ${n}'
	}
}
