module main

import os
import testenv

// columnar_build_int_sum_test.v — an int column's $sum is a checked i64 left fold in row order
// (cx-core-code#169): group A's values are 0 but for 2^62 in the last row of the first chunk (row
// 65,535) and 2^62, -2^62 in the second chunk's rows 65,538 and 65,541, so its row-order prefix
// passes the i64 there (cx answers the error) while no chunk's own fold does (the first chunk's
// total is 2^62, the second's 0). The `cx build --native` executable folds int columns on the
// grouped pass's V loop, as the walker folds them, and answers the error too; per-chunk partials of
// the ints (the grouped pass's fl-gsum kernel folds decimals only) would have answered 2^62.

const int_sum_rows = 150000 // three chunks of a shaped record list

fn test_an_int_sums_row_order_overflow_answers_cxs_error_in_the_built_executable() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-k169-intprefix-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'intprefix.cx')
	csv := os.join_path(dir, 'intprefix.csv')
	out := os.join_path(dir, 'intprefix')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/env' as=env] [?lib 'cx-stdlib/json' as=json]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] \"r\"]]]
      [= \$d [?for [in \$r \$x] [yield {f: \$r.f, s: \$r.s, w: [cast \$r.w :int], p: [cast \$r.p :decimal]}]]]
      [= \$ans [?for [in \$l \$d] [where [<= \$l.s \"1998-09-02\"]] [= \$w \$l.w] [= \$p \$l.p] [group-by \$l.f] [order-by \$key] [yield {f: \$key, w: [\$sum \$group/w], p: [\$sum \$group/p]}]]]
  [?do [\$env:write-line [?else [\$json:emit \$ans] \"err\"]] [\$env:exit 0]]]") or {
		panic(err)
	}
	mut b := []string{cap: int_sum_rows + 1}
	b << 'f,s,w,p'
	flags := ['A', 'N', 'R']
	for i in 0 .. int_sum_rows {
		w := match i {
			65535, 65538 { '4611686018427387904' }
			65541 { '-4611686018427387904' }
			else { '0' }
		}
		b << '${flags[i % 3]},199${i % 9}-0${i % 9 + 1}-1${i % 9},${w},${i % 1000}.25'
	}
	os.write_file(csv, b.join('\n') + '\n') or { panic(err) }
	bo := os.execute('${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(csv)}')
	assert bo.exit_code == 0, 'cx build --native failed: ${bo.output}'
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(csv)}')
	assert direct.exit_code == 0, 'cx interpreted failed: ${direct.output}'
	assert direct.output.trim_space() == 'err', 'cx answers the int fold error: ${direct.output}'
	built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)} ${os.quoted_path(csv)}')
	assert built.exit_code == 0, 'the built executable failed: ${built.output}'
	assert built.output == direct.output, 'built ${built.output} vs cx interpreted ${direct.output}'
}
