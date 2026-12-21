module main

import os
import testenv

// native_host_call_test.v — the native backend hands a pure def of a declared
// answer it cannot generate back to the evaluator (cx-private#1968, DIVERGE-1):
// regex-redux's `[$count [$re:find-all [$re:compile $v] $dna]]` was refused at
// `call_d re:find-all`, reverse-complement's `reversed` at its match argument
// (`an argument outside the native shapes`). A regex and a match travel as
// opaque values; the call goes through ctx->hcall to compiled_call_closure, the
// compiled tree's own call of the def, and its answer is read in the shape its
// declared type names; any miss (a group that did not take part, an err) leaves
// the call to the compiled tree. The answers equal the walker's
// (CX_COMPILED_DEFS=0) and the compiled tree's (CX_NATIVE=0).

const host_programs = [
	// regex-redux's count: compile + find-all as host calls, the count native
	'[?lib \x27cx-stdlib/re\x27 as=re]
[?def hits (\$v \$dna) [\$count [\$re:find-all [\$re:compile \$v] \$dna]]]
{a: [\$hits \x27agg\x27 \x27aggtaaagggtaaa\x27], b: [\$hits \x27a[ct]g\x27 \x27acgatgaggacg\x27], c: [\$hits \x27x\x27 \x27aaa\x27], d: [\$hits \x27g+\x27 \x27aggtgggtg\x27]}',
	// reverse-complement\x27s reversed: a match argument, groups, strings verbs
	'[?lib \x27cx-stdlib/re\x27 as=re]
[?lib \x27cx-stdlib/strings\x27 as=str]
[?const section [\$re:compile "(>[^\\n]*)\\n([^>]*)"]]
[?def rev (\$s) [\$concat [\$re:group \$s 1] \x27|\x27 [\$str:reverse [\$str:replace [\$re:group \$s 2] "\\n" \x27\x27]]]]
[?def all (\$text) [?for [in \$m [\$re:find-all \$section \$text]] [yield [\$rev \$m]]]]
{a: [\$all ">ONE\\nacgt\\nac\\n>TWO\\nggg\\n>THREE\\n\\n"], b: [\$all ">X\\nab\\n"], c: [\$all ">Y\\nxyz\\n>Z\\nq\\n"]}',
]

fn test_the_native_backend_hands_back_host_calls() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_host_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, prog in host_programs {
		walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
		compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert native.exit_code == 0, native.output
		lines := native.output.split_into_lines()
		refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('re:')
			|| it.contains('outside the native shapes')))
		assert refused.len == 0, 'program ${i}: the native backend refused: ${refused}'
		assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'program ${i}: no native function loaded: ${native.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'program ${i}: native ${native.output} vs walker ${walker.output}'
	}
}
