module main

import os
import testenv

// native_host_shapes_test.v — DIVERGE-1 forms the native backend refused,
// each now run natively with the walker's answers:
// - cx-private#1963: an argument outside the native kinds (null, a keyword, a
//   set, an empty sequence or map, a deep sequence, an int-keyed map) travels
//   opaque — "an argument outside the native shapes" is gone;
// - cx-private#1972: [$string X] of every shape is the evaluator's builtin,
//   called from native code (no `at call_b string`);
// - cx-private#1973: = / != over a record, an opaque value or a collection is
//   the evaluator's operator, called from native code (no `at op =`).
// Each value gets its own def (a def's native signature is its first call's
// shapes), called six times; walker == compiled == native.

const shape_values = ['null', ':kw', '[\$set:of (1, 2)]', '()', '{}', '((((((((((1,),),),),),),),),),)',
	'{1: \x27a\x27}']

// (a sequence of more than one item has no string value since cx-core-code#193,
// RULED: IDIOM-1 — [$string] refuses it on every path, so it is not a shape here)
const string_values = ['1', '1.5e0', '2.0e0', '-0.0e0', '\x27s\x27', '\x27\x27', 'true', '{a: 1, b: {c: 2}}',
	'[1, 2]', '[x a=1]']

const eq_pairs = [['{a: 1, b: 2}', '{b: 2, a: 1}'], ['{a: {b: 1}}', '{a: {b: 1}}'],
	['{a: {b: 1}}', '{a: {b: 2}}'], ['[x a=1]', '[x a=2]'], ['[x a=1]', '[x a=1]'],
	['[x a=1]', '1'], ['\x27s\x27', '1'], ['(1, 2)', '(1, 2)'], ['[1, 2]', '(1, 2)']]

fn shapes_program() string {
	mut p := '[?lib \x27cx-stdlib/set\x27 as=set]\n'
	mut calls := []string{}
	for i, v in shape_values {
		p += '[?def p${i} (\$x \$n) [?let [= \$c [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]] [\$concat [\$string \$x] \x27/\x27 [\$string \$c]]]]\n'
		calls << 'p${i}: [?for [in \$i [\$range 1 6]] [yield [\$p${i} ${v} \$i]]]'
	}
	for i, v in string_values {
		p += '[?def s${i} (\$x \$n) [\$concat [\$string \$x] [\$string [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]]\n'
		calls << 's${i}: [?for [in \$i [\$range 1 6]] [yield [\$s${i} ${v} \$i]]]'
	}
	for i, pr in eq_pairs {
		p += '[?def e${i} (\$a \$b \$n) [\$concat [\$string [= \$a \$b]] \x27 \x27 [\$string [!= \$a \$b]] \x27 \x27 [\$string [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]]\n'
		calls << 'e${i}: [?for [in \$i [\$range 1 6]] [yield [\$e${i} ${pr[0]} ${pr[1]} \$i]]]'
	}
	return p + '{' + calls.join(', ') + '}'
}

fn test_the_native_backend_takes_these_shapes() {
	cx := testenv.cx_bin()
	prog := shapes_program()
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, walker.output
	compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_hshapes_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('outside the native shapes')
		|| it.contains('at call_b string') || it.contains('at op =') || it.contains('at op !=')))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	// each def's unit is loaded from the cache (its library's path) or, when an
	// earlier def of this run made the same unit (the same source, the same
	// key), answered from the process's built table with no load of its own
	// (cx-core-code#400: 'built in this process (tier N)')
	loaded := lines.filter(it.starts_with('cx-native: ') && (it.contains('/cx-native/')
		|| it.contains(' built in this process (tier ')))
	assert loaded.len >= shape_values.len + string_values.len + eq_pairs.len, 'native functions loaded: ${loaded.len}\n${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

// cx-examples#249 (mandelbrot): [$bytes:pack F V] over a sequence of ints the
// native code built — mandelbrot's row, eight pixels to a byte — went through
// the evaluator item by item: the sequence read back as one int node per item
// (2,000 a row at 16,000), the pack over those nodes, the nodes garbage. A
// format of integer fields (and pad bytes) packs straight from the native
// sequence (bytes.md §3.7, the pack's own field and range rules); any other
// format, a value out of its field's range or a count that does not match
// takes the evaluator's path, whose answer or err is the walker's.
const pack_rows_program = '[?lib \x27cx-stdlib/bytes\x27 as=bytes]
[?def inside (\$cr \$ci) [?loop [= \$step 0] [= \$zr 0.0e0] [= \$zi 0.0e0] [?if [= \$step 50] [then [break true]] [else [?let [= \$r [+ [- [* \$zr \$zr] [* \$zi \$zi]] \$cr]] [= \$i [+ [* 2.0e0 \$zr \$zi] \$ci]] [?if [>= [+ [* \$r \$r] [* \$i \$i]] 4.0e0] [then [break false]] [else [continue [+ \$step 1] \$r \$i]]]]]]]]
[?def row (\$size \$y) [?let [= \$n [cast \$size :float]] [= \$ci [- [/ [* 2.0e0 \$y] \$n] 1.0e0]] [= \$packed [?for [in \$j [\$range 0 [- [\$idiv [+ \$size 7] 8] 1]]] [yield [\$sum [?for [in \$k [\$range 0 7]] [yield [?let [= \$x [+ [* 8 \$j] \$k]] [?if [and [< \$x \$size] [\$inside [- [/ [* 2.0e0 \$x] \$n] 1.5e0] \$ci]] [then [\$pow 2 [- 7 \$k]]] [else 0]]]]]]]]] [\$bytes:pack [?str "{[\$count \$packed]}B"] \$packed]]]
[?def wide (\$n) [?let [= \$v [?for [in \$k [\$range 1 \$n]] [yield [* \$k 4099]]]] [\$bytes:pack [?str ">{[\$count \$v]}Hx"] \$v]]]
[?def signed (\$n) [?let [= \$v [?for [in \$k [\$range 1 \$n]] [yield [- 0 [* \$k 1000003]]]]] [\$bytes:pack [?str "<{[\$count \$v]}q"] \$v]]]
[?def mixed (\$n) [?let [= \$v [?for [in \$k [\$range 1 \$n]] [yield \$k]]] [\$bytes:pack [?str "<{[\$count \$v]}d"] \$v]]]
{rows: [?for [in \$y [\$range 0 19]] [yield [\$bytes:to-hex [\$row 20 \$y]]]], wide: [?for [in \$n [\$range 1 6]] [yield [\$bytes:to-hex [\$wide \$n]]]], signed: [?for [in \$n [\$range 1 6]] [yield [\$bytes:to-hex [\$signed \$n]]]], mixed: [?for [in \$n [\$range 1 6]] [yield [\$bytes:to-hex [\$mixed \$n]]]]}'

// a value past its field (256 into a `B`): the pack's err, as the walker raises it
const pack_range_program = '[?lib \x27cx-stdlib/bytes\x27 as=bytes]
[?def over (\$n) [?let [= \$v [?for [in \$k [\$range 1 \$n]] [yield [* \$k 64]]]] [\$bytes:pack [?str "{[\$count \$v]}B"] \$v]]]
[?for [in \$n [\$range 1 6]] [yield [\$bytes:to-hex [\$over \$n]]]]'

fn test_bytes_pack_over_native_ints_packs_natively() {
	cx := testenv.cx_bin()
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(pack_rows_program)}')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('ffffc0'), walker.output
	wrange := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(pack_range_program)}')
	assert wrange.exit_code != 0, wrange.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_hpack_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(pack_rows_program)}')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	ran := lines.filter(it.starts_with('cx-native: ran '))
	assert ran.len >= 4, 'row, wide, signed and mixed run natively: ${native.output}'
	packed := lines.filter(it.starts_with('cx-native: bytes-pack natively'))
	// row's calls, wide's and signed's, past those that run on the compiled
	// tree while each def learns its shape (17 + 3 + 3 by hand)
	assert packed.len >= 20, 'bytes:pack over native ints packs natively: ${native.output}'
	assert packed.all(!it.contains('d (')), 'a float field takes the evaluator path: ${packed}'
	assert !lines.any(it.starts_with('cx-native: bail ')), 'no native call bails: ${native.output}'
	nrange := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync ${os.quoted_path(cx)} -e ${os.quoted_path(pack_range_program)}')
	assert nrange.exit_code == wrange.exit_code, 'native ${nrange.output} vs walker ${wrange.output}'
	assert nrange.output == wrange.output, 'native ${nrange.output} vs walker ${wrange.output}'
}
