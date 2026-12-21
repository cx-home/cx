module main

import os
import testenv

// native_arg_over_cap_test.v — a def converts an argument over the item cap
// in at most sixteen times (cx-private#1934, lever 7; performance_budget.md
// §6 "Arguments over the item cap"): binary-trees' `[$check $long-lived]`
// over the 2^17-node tree was declined on native_arg_items_cap at every call
// and walked the tree's walker nodes. Here check (recursive, its self calls
// native) is called with a 16,383-node tree (over the 4,096-item cap): the
// first sixteen such calls convert the tree and walk it natively — walker ==
// native, no argument declined, the def built — and the seventeenth is
// declined as before (exactly one `argument 0 declined` line: the trace
// prints the first bail only).

const native_over_defs = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]
[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]'

// three calls under the cap (the def signs on them), then two over it
const native_over_once = '${native_over_defs}
[?let [= \$big [\$tree 13]] ([\$check [\$tree 2]], [\$check [\$tree 2]], [\$check [\$tree 2]], [\$check \$big], [\$check \$big])]'

// the same, then twenty more over-cap calls: the seventeenth over-cap call
// (the fifteenth of the loop) is declined
const native_over_many = '${native_over_defs}
[?let [= \$big [\$tree 13]] [?do ([\$check [\$tree 2]], [\$check [\$tree 2]], [\$check [\$tree 2]], [\$check \$big], [\$check \$big]) [?for [in \$_ [\$range 1 20]] [yield [\$check \$big]]]]]'

fn nover_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn test_an_argument_over_the_item_cap_is_converted_sixteen_times() {
	walker1 := nover_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_over_once)
	assert walker1.exit_code == 0, walker1.output
	assert walker1.output.contains('16383'), walker1.output
	walker2 := nover_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_over_many)
	assert walker2.exit_code == 0, walker2.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nover_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
	// two over-cap calls: converted and walked natively, nothing declined
	once := nover_run(env, native_over_once)
	assert once.exit_code == 0, once.output
	olines := once.output.split_into_lines()
	assert olines.filter(it.starts_with('cx-native: ') && it.contains('cx-native/')).len > 0, 'check built nothing: ${once.output}'
	assert olines.filter(it.starts_with('cx-native: ran ')).len > 0, 'no native function answered: ${once.output}'
	declined := olines.filter(it.starts_with('cx-native: argument') && it.contains('declined'))
	assert declined.len == 0, 'an over-cap call within the sixteen was declined: ${declined}'
	assert olines.filter(!it.starts_with('cx-')).join('\n') == walker1.output.trim_space(), 'native ${once.output} vs walker ${walker1.output}'
	// twenty-two over-cap calls: the seventeenth is declined (one trace line,
	// the first bail's), the answers are the walker's throughout
	many := nover_run(env, native_over_many)
	assert many.exit_code == 0, many.output
	mlines := many.output.split_into_lines()
	mdeclined := mlines.filter(it.starts_with('cx-native: argument 0 declined'))
	assert mdeclined.len == 1, 'the seventeenth over-cap call: ${mdeclined.len} declined lines in ${many.output}'
	assert mlines.filter(!it.starts_with('cx-')).join('\n') == walker2.output.trim_space(), 'native ${many.output} vs walker ${walker2.output}'
}
