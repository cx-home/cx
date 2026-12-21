module main

import os
import testenv

// native_purity_carry_test.v — cx-home/cx-core-code#268: a program built with
// `cx build --native` carries the builtin purity rows its start-up reads. A
// built program compiles its defs where they load and asks builtin_is_impure
// of each builtin a def calls; the first question built the whole closed
// table (376 rows and the fold of every capability-gated primitive) for the
// few builtins the program names. The training run records each name it asks
// with the table's answer; OUT answers them from the carried rows (one
// CX_START_TRACE line `purity carried <n>`) and builds no table (no `purity
// table <rows>` line). CX_PURITY_CARRY=0 builds the table at the first name.
// The output is the source run's under each arm.

const pc_module = "[?lib 'cx-stdlib/math' as=math]
[?lib 'cx-stdlib/strings' as=str]
[?def sq (\$x) [* \$x \$x]]
[?def norm (\$a \$b) [\$math:sqrt [+ [\$sq \$a] [\$sq \$b]]]]
[?def label (\$n) [\$str:upper \$n]]
[?def main scope=public () [?to-array ([\$norm 3.0e0 4.0e0], [\$label 'n'], [?for-array [in \$i [0, 1, 2]] [yield [\$sq \$i]]])]]
"

const pc_run = "[?lib './m.cx' as=s]
[?lib 'cx-stdlib/json' as=j]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?do [\$io:write-file \"/dev/stdout\" [\$j:encode [\$s:main]]] [\$io:write-file \"/dev/stdout\" \"\\n\"] [\$env:exit 0]]
"

fn pc_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// phase answers the name field of each CX_START_TRACE line of PHASE.
fn phase(out string, ph string) []string {
	mut names := []string{}
	for line in out.split_into_lines() {
		if line.starts_with('cx-start: ${ph} ') {
			names << line.all_after('cx-start: ${ph} ').all_before(' ')
		}
	}
	return names
}

fn test_a_built_native_program_carries_its_builtin_purity_rows() {
	if !pc_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-purity-carry-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), pc_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), pc_run) or { panic(err) }
	q := os.quoted_path(dir)
	src := os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} --allow-all run.cx')
	assert src.exit_code == 0, 'the source run: ${src.output}'
	b := os.execute('cd ${q} && env HOME=${q} ${os.quoted_path(cx)} build --native --allow-all run.cx -o p')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	r := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 ./p 2>err.txt')
	err := os.read_file(os.join_path(dir, 'err.txt')) or { '' }
	assert r.exit_code == 0, 'OUT runs: ${r.output} ${err}'
	assert r.output == src.output, 'OUT answers the source run: ${r.output} vs ${src.output}'
	carried := phase(err, 'purity carried')
	table := phase(err, 'purity table')
	println('native_purity_carry: carried ${carried} table ${table}')
	assert carried.len == 1 && carried[0].int() > 0, 'OUT installs the carried purity rows (a `cx-start: purity carried <n>` line): ${carried}'
	assert table.len == 0, 'OUT builds no builtin purity table: ${table}'
	off := os.execute('cd ${q} && env HOME=${q} CX_START_TRACE=1 CX_PURITY_CARRY=0 ./p 2>err0.txt')
	err0 := os.read_file(os.join_path(dir, 'err0.txt')) or { '' }
	assert off.exit_code == 0, 'OUT runs under CX_PURITY_CARRY=0: ${off.output} ${err0}'
	assert off.output == src.output, 'OUT under CX_PURITY_CARRY=0 answers the source run: ${off.output}'
	assert phase(err0, 'purity carried').len == 0, 'CX_PURITY_CARRY=0 carries no rows'
	t0 := phase(err0, 'purity table')
	assert t0.len == 1 && t0[0].int() > 300, 'CX_PURITY_CARRY=0 builds the table at the first name: ${t0}'
}
