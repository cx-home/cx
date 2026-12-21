module main

import os
import testenv

// strict_fallback_test.v — CX_STRICT_FALLBACK=1 (vcx/code/fused_strict.v): a comprehension over a
// shaped record list that no cx pivots kernel takes refuses with status 3 and one named line,
// 'cx: fell back: <shape> at <line>:<col>', instead of running on the walker 17–65x slower; a
// comprehension a kernel takes answers as without the flag; a list under the kernels' minimum
// rows is the walker's by design and answers; CX_FUSED=0 turns the check off with the kernels.
// The interpreted bar runs CX_NATIVE=0, so only the kernels' fall-back is graded here.

const sf_csv_rows = 300

fn sf_dir(name string, n int) string {
	dir := os.join_path(os.temp_dir(), 'cx-strict-fallback-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	mut b := []string{cap: n + 1}
	b << 'k,v,s'
	for i in 1 .. n + 1 {
		b << 'g${i % 5},${i},abc special x requests ${i}'
	}
	os.write_file(os.join_path(dir, 't.csv'), b.join('\n') + '\n') or { panic(err) }
	return dir
}

fn sf_run(dir string, env string, body string) os.Result {
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?let [= \$rows [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?to-array [?for [in \$r \$rows] [yield \$r]]]]
  [?do [\$env:write-line [\$string ${body}]] [\$env:exit 0]]]
") or { panic(err) }
	return os.execute('env CX_NATIVE=0 ${env} ${os.quoted_path(testenv.cx_bin())} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(os.join_path(dir, 't.csv'))} 2>&1')
}

// q13's shape: a text [where] over the rows (no kernel reads a contains)
const sf_walker_body = '[\$count [?for [in \$r \$d] [where [\$str:contains \$r.s "special"]] [yield \$r.k]]]'

// a grouped sum: the fused grouped pass takes it
const sf_fused_body = '[\$count [?for [in \$r \$d] [= \$v [cast \$r.v :int]] [group-by \$r.k] [yield {k: \$key, s: [\$sum \$group/v]}]]]'

fn test_a_comprehension_no_kernel_takes_refuses_under_the_flag_naming_its_shape() {
	dir := sf_dir('walk', sf_csv_rows)
	defer {
		os.rmdir_all(dir) or {}
	}
	r := sf_run(dir, 'CX_STRICT_FALLBACK=1', sf_walker_body)
	assert r.exit_code == 3, 'a walker comprehension over the rows exits 3 under the flag: ${r.exit_code} ${r.output}'
	assert r.output.contains('cx: fell back: [?for generator filter]'), 'names the shape: ${r.output}'
	assert r.output.contains('rows=${sf_csv_rows}'), 'names the rows: ${r.output}'
	assert r.output.contains(' at 7:'), 'names the site: ${r.output}'
	assert !r.output.contains('${sf_csv_rows}\n'), 'refuses before answering: ${r.output}'
}

fn test_the_same_comprehension_answers_without_the_flag() {
	dir := sf_dir('noflag', sf_csv_rows)
	defer {
		os.rmdir_all(dir) or {}
	}
	r := sf_run(dir, '', sf_walker_body)
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '${sf_csv_rows}', r.output
}

fn test_a_comprehension_a_kernel_takes_answers_under_the_flag() {
	dir := sf_dir('fused', sf_csv_rows)
	defer {
		os.rmdir_all(dir) or {}
	}
	r := sf_run(dir, 'CX_STRICT_FALLBACK=1', sf_fused_body)
	assert r.exit_code == 0, 'the fused grouped pass takes it: ${r.exit_code} ${r.output}'
	assert r.output.trim_space() == '5', r.output
}

fn test_a_short_list_is_the_walkers_by_design_and_answers_under_the_flag() {
	dir := sf_dir('short', 20)
	defer {
		os.rmdir_all(dir) or {}
	}
	r := sf_run(dir, 'CX_STRICT_FALLBACK=1', sf_walker_body)
	assert r.exit_code == 0, 'a list under the kernels minimum is not a fall-back: ${r.exit_code} ${r.output}'
	assert r.output.trim_space() == '20', r.output
}

fn test_cx_fused_0_turns_the_check_off_with_the_kernels() {
	dir := sf_dir('off', sf_csv_rows)
	defer {
		os.rmdir_all(dir) or {}
	}
	r := sf_run(dir, 'CX_STRICT_FALLBACK=1 CX_FUSED=0', sf_walker_body)
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '${sf_csv_rows}', r.output
}

// cx-core-code#285: a comprehension that performs an effect for each row — TPC-H q11's output loop,
// [?for [in $a $ans] [yield [$env:write-line …]]] over a shaped result — is the walker's by design
// (the effects run once per row, in order; no kernel performs one) and answers under the flag, as
// a short list does; a pure comprehension no kernel takes still refuses (the first test above).
fn test_an_effect_per_row_is_the_walkers_by_design_and_answers_under_the_flag() {
	dir := sf_dir('effect', sf_csv_rows)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'e.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
[?lib 'cx-stdlib/env' as=env]
[?let [= \$rows [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?to-array [?for [in \$r \$rows] [yield \$r]]]]
  [?do [?to-array [?for [in \$a \$d] [yield [\$env:write-line \$a.v]]]] [\$env:exit 0]]]
") or { panic(err) }
	r := os.execute('env CX_NATIVE=0 CX_STRICT_FALLBACK=1 ${os.quoted_path(testenv.cx_bin())} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(os.join_path(dir, 't.csv'))} 2>&1')
	assert r.exit_code == 0, 'an effect per row is not a fall-back: ${r.exit_code} ${r.output}'
	lines := r.output.trim_space().split_into_lines()
	assert lines.len == sf_csv_rows, 'writes every row: ${r.output}'
	assert lines[0] == '1' && lines[sf_csv_rows - 1] == '${sf_csv_rows}', 'in order: ${r.output}'
}
