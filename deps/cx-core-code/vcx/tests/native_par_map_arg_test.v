module main

import os
import testenv

// native_par_map_arg_test.v — a def given the answer of a [?map … [par]]
// takes it natively (cx-private#2046: fannkuch-redux's `combine` over main's
// `[?map … [par]]` ran through the evaluator, `for_ over o`). The compiled
// tree answers a [par] map as an eager iterator (every item computed, read
// any number of times); a native function runs the map on the compiled tree
// as before and reads its answer as a sequence of the map's loop shape, and
// the answer handed back unchanged is that very iterator ([$kind-of] reads
// :iterator, in the walker and in native code alike). The answers equal
// CX_NATIVE=0's.

const pm_program = '[?def combine (\$tallies) {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]], most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]
[?def one (\$b) {checksum: [* \$b 3], most: [% \$b 5]}]
[?def idx (\$xs) \$xs]
[?def total (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 2]]]]]
[?def viapar (\$n) [\$combine [?map [\$range 0 \$n] [using [?fn (\$b) [\$one \$b]]] [par]]]]
[?def ints (\$n) [\$total [?map [\$range 1 \$n] [using [?fn (\$b) [* \$b \$b]]] [par]]]]
[?def back (\$n) [\$idx [?map [\$range 1 \$n] [using [?fn (\$b) [* \$b 10]]] [par]]]]
[?def kb (\$n) [\$kind-of [\$back \$n]]]
[?def warm (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$viapar \$i].checksum [\$viapar \$i].most [\$ints \$i] [\$count [\$back [% \$i 4]]]]]] [init 0]]]
{w: [\$warm 60], p: [\$viapar 6], i: [\$ints 5], b: [\$back 3], k: [\$kind-of [\$back 3]], kb: [\$kb 3]}'

fn pm_run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_npm_${os.getpid()}')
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

fn test_a_def_takes_a_par_maps_answer_natively() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := pm_run_pair(pm_program)
	lines := on.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native:') && it.contains('for_ over o'))
	assert refused.len == 0, 'a [par] map\'s answer reached a def opaque: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('w: 2420804'), on
	assert on.contains('p: {checksum: 63, most: 4}'), on
	assert on.contains('i: 110'), on
	assert on.contains('b: (10, 20, 30)'), on
	assert on.contains('k: :iterator, kb: :iterator'), on
	// the map's answer read as a sequence at the native call site: the
	// compiled tree's iterator read natively, or (family C, cx-private#2046)
	// the map run as its loop in native code, answered back as the iterator
	assert lines.any(it.starts_with('cx-native: [par] map answer read as a sequence')
		|| it.starts_with('cx-native: [par] map value as a loop')), on
}
