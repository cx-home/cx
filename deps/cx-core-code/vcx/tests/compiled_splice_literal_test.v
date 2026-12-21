module main

import os
import testenv

// compiled_splice_literal_test.v — the compiled tree takes a `(…)` / `[…]`
// literal with a [?splice E] item (cx-private#1966, DIVERGE-1): binary-trees'
// main, `[$str:join ([?str …], [?splice [?map …]], [?str …], '') "\n"]`, was
// refused at the sequence_lit. A spliced value is adopted as the walker adopts
// it (splice_value_into, one helper for both): a sequence's members in order,
// an empty sequence none, a scalar itself. The answers equal the walker's
// (CX_COMPILED_DEFS=0), with no sequence_lit / array_lit refusal; the native
// backend leaves a spliced literal to the compiled tree.

const splice_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def lines (\$n) [\$str:join ([?str "first {\$n}"], [?splice [?for [in \$i [\$range 1 \$n]] [yield [?str "line {\$i}"]]]], [?str "last {\$n}"], \x27\x27) "\\n"]]
[?def mix (\$xs \$s) (0, [?splice \$xs], [?splice ()], [?splice \$s], [?splice [\$range 7 9]], 10)]
[?def arr (\$xs) [-1, [?splice \$xs], [?splice ()], 99]]
[?def nest (\$xs) ((1, 2), [?splice \$xs], (3,))]
{l0: [\$lines 0], l3: [\$lines 3], mix: [\$mix (1, 2, 3) 5], mix1: [\$mix (4,) \x27s\x27], arr: [\$arr (5, 6)], arr0: [\$arr ()], nest: [\$nest ((8, 9), 10)]}'

fn splice_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(splice_program)}')
}

fn test_the_compiled_tree_takes_a_spliced_literal() {
	walker := splice_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := splice_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && (it.contains('sequence_lit')
		|| it.contains('array_lit')))
	assert refused.len == 0, 'a spliced literal was refused by the compiled tree: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert walker.output.contains('mix: (0, 1, 2, 3, 5, 7, 8, 9, 10)'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_splice_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		cx := testenv.cx_bin()
		native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync ${os.quoted_path(cx)} -e ${os.quoted_path(splice_program)}')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
