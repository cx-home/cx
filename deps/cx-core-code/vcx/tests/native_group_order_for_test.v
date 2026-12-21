module main

import os
import testenv

// native_group_order_for_test.v — a [?for] over a native collection with a
// [group-by KEY] and an [order-by $count desc KEY desc] (or ascending) runs as
// native code: the groups in first-appearance order with their counts, then a
// stable sort by the order-by keys, then the yield per group (cx-private#2046:
// k-nucleotide's frequency-table, "refused at for_ with an [order-by] /
// [group-by]"). Built with `cx build --native`, the executable runs under
// CX_NATIVE_STRICT=list: no def leaves native code, and the answers equal
// CX_NATIVE=0's.

const go_program = "[?lib 'cx-stdlib/strings' as=str]
[?def table (\$xs) [?for [in \$m \$xs] [group-by \$m] [order-by \$count desc \$m desc] [yield [?str '{\$m}={\$count}']]]]
[?def asc (\$xs) [?for [in \$m \$xs] [group-by \$m] [order-by \$count \$m] [yield \$count]]]
[?def main (\$n) [?let [= \$xs ('ab', 'c', 'ab', 'd', 'c', 'ab', 'e')]
  {t: [\$str:join [\$table \$xs] ','], a: [\$sum [\$asc \$xs]], n: \$n}]]
[\$main 1]
"

fn go_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_a_grouped_ordered_for_runs_natively_in_a_built_program() {
	if !go_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_ngo_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'go.cx')
	out := os.join_path(dir, 'go')
	os.write_file(prog, go_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains("t: 'ab=3,c=2,e=1,d=1'"), off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	// the program's own output carries no newline, so a fall line can follow it on its line
	fell := run.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, 'a grouped, ordered [?for] left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
}
