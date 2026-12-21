module main

import os
import testenv

// native_const_fold_test.v — cx-home/cx-core-code#268: a program built with
// `cx build --native` carries its modules' pure consts as values. The training
// run evaluates every const as OUT will and records each one it may fold; OUT
// binds a carried value in place of the const's parse and evaluation (each
// CX_START_TRACE line `const carried <module>:<name>`), and evaluates every
// other const where its module loads (`scope const <module>:<name>`).
//
// The module: `scale` (a literal), `planets` (three calls of a sibling def
// that reads `scale`) and `pairs` (a [?for-array] over `planets`) fold; `args`
// (another module's member, the run's arguments), `second` (a const of the
// module that does not fold: the training run's arguments are not OUT's) and
// `half` (a function) do not. CX_CONST_FOLD=0 evaluates every const. The
// output is the source run's under each arm.

const cf_module = "[?lib 'cx-stdlib/env' as=env]
[?const scale 3.0e0]
[?def body (\$x) {x: \$x, m: [* \$x \$scale], tag: 'b'}]
[?const planets [[\$body 1.0e0], [\$body 2.5e0], [\$body 0.1e0]]]
[?const pairs [?for-array [in (\$i, \$a) [?enumerate \$planets]] [yield {i: \$i, m: \$a.m}]]]
[?const args [\$env:argv]]
[?const second [\$nth \$args 2]]
[?const half [?fn (\$x) [/ \$x 2.0e0]]]
[?def main scope=public () [?to-array (\$planets, \$pairs, \$second, [\$half 3.0e0])]]
"

const cf_run = "[?lib './m.cx' as=s]
[?lib 'cx-stdlib/json' as=j]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?do [\$io:write-file \"/dev/stdout\" [\$j:encode [\$s:main]]] [\$io:write-file \"/dev/stdout\" \"\\n\"] [\$env:exit 0]]
"

fn cf_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// marks answers the `<module>:<name>` of each CX_START_TRACE line of PHASE
// whose module is m.cx.
fn marks(out string, phase string) []string {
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

fn test_a_built_native_program_carries_its_pure_consts() {
	if !cf_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-const-fold-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), cf_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), cf_run) or { panic(err) }
	q := os.quoted_path(dir)
	src := os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} --allow-all run.cx out')
	assert src.exit_code == 0, 'the source run: ${src.output}'
	assert src.output.contains("'out'"), 'the source run reads its argument: ${src.output}'
	b :=
		os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} build --native --allow-all run.cx -o p -- train')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	r := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 ./p out 2>err.txt')
	err := os.read_file(os.join_path(dir, 'err.txt')) or { '' }
	assert r.exit_code == 0, 'OUT runs: ${r.output} ${err}'
	assert r.output == src.output, 'OUT answers the source run: ${r.output} vs ${src.output}'
	carried := marks(err, 'const carried')
	evaluated := marks(err, 'scope const')
	println('native_const_fold: carried ${carried} evaluated ${evaluated}')
	for n in ['scale', 'planets', 'pairs'] {
		assert n in carried, 'const ${n} is carried, not evaluated: carried ${carried}, evaluated ${evaluated}'
		assert n !in evaluated, 'const ${n} is not evaluated: ${evaluated}'
	}
	for n in ['args', 'second', 'half'] {
		assert n in evaluated, 'const ${n} is evaluated where it loads: carried ${carried}, evaluated ${evaluated}'
		assert n !in carried, 'const ${n} is not carried: ${carried}'
	}
	off := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 CX_CONST_FOLD=0 ./p out 2>err0.txt')
	err0 := os.read_file(os.join_path(dir, 'err0.txt')) or { '' }
	assert off.exit_code == 0, 'OUT runs under CX_CONST_FOLD=0: ${off.output} ${err0}'
	assert off.output == src.output, 'OUT under CX_CONST_FOLD=0 answers the source run: ${off.output}'
	assert marks(err0, 'const carried').len == 0, 'CX_CONST_FOLD=0 carries no const: ${marks(err0,
		'const carried')}'
	for n in ['scale', 'planets', 'pairs', 'args', 'second', 'half'] {
		assert n in marks(err0, 'scope const'), 'CX_CONST_FOLD=0 evaluates const ${n}'
	}
}
