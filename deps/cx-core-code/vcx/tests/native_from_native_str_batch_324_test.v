module main

import os
import testenv

// native_from_native_str_batch_324_test.v — cx-core-code#324: a `cx build
// --native` program answers as the walker does and is never the slower. The
// store's bulk-write bench (w26.cx) hands put-docs 10,000 aliases a call, each
// an interpolated string the native loop built in its arena; the call read
// each back with a probe of the given nodes and a clone of its own, inside the
// timed window, where the walker's call takes the strings its loop built.
// NIn.strs_from_native reads such an array with one probe per string and
// copies the bytes into shared noscan blocks (one allocation per block of at
// most native_str_block bytes, a longer string its own). This reads that the
// answers are the walker's for every kind of item such an array holds: a
// fresh interpolated string, a given one (a host call's answer), the empty
// string, and one longer than a block, fresh and given — 1,000 a call, so many blocks a call,
// and enough calls that collections run between and inside them.

fn nsb_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const nsb_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?const per 1000]
[?def big-of (\$i) [?str "{[\$str:join [?to-sequence [?for [in \$j [\$range 1 1500]] [yield [\$string \$j]]]] \'-\']}/{\$i}"]]
[?def names-of (\$from \$to) [?to-sequence [?for [in \$i [\$range \$from \$to]]
  [yield [?if [= [% \$i 7] 0] [then \'\'] [else [?if [= [% \$i 5] 0] [then [\$string \$i]] [else [?if [= [% \$i 997] 0] [then [\$big-of \$i]] [else [?if [= [% \$i 991] 0] [then [\$str:join [?to-sequence [?for [in \$j [\$range \$i [+ \$i 1500]]] [yield [\$string \$j]]]] \'+\']] [else [?str "orders/{\$i}"]]]]]]]]]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$k [?loop [= \$from 1] [= \$sum 0] [= \$last \'\']
              [?if [> \$from \$n] [then [break [?str "{\$sum} {\$last}"]]]
                [else [?let [= \$to [\$min \$n [+ \$from [- \$per 1]]]]
                            [= \$as [\$names-of \$from \$to]]
                            [= \$j [\$str:join \$as \',\']]
                        [continue [+ \$to 1] [+ \$sum [\$str:length \$j]] [\$nth \$as 997]]]]]]]
  [?do [\$env:write-line \$k] [\$env:exit 0]]]
'

fn test_an_array_of_native_strings_reads_back_as_the_walker_reads_it() {
	if !nsb_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nsb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nsb_prog) or { panic(err) }
	out := os.join_path(dir, 'n')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	b :=
		os.execute("cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 3000")
	assert b.exit_code == 0, 'build --native: ${b.output}'
	for n in [3000, 30000] {
		w :=
			os.execute("perl -e 'alarm 300; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n}")
		assert w.exit_code == 0, 'walker ${n}: ${w.output}'
		r := os.execute("perl -e 'alarm 300; exec @ARGV' ${os.quoted_path(out)} ${n}")
		assert r.exit_code == 0, 'native OUT ${n}: ${r.output}'
		assert r.output.trim_space() == w.output.trim_space(), 'native OUT ${n} answers ${r.output.trim_space()}, the walker ${w.output.trim_space()}'
		assert w.output.trim_space().ends_with(' orders/${n - 3}'), 'walker ${n}: ${w.output}'
	}
}
