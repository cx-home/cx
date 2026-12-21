module main

import os
import testenv

// native_arena_cap_test.v — a native call's working memory is capped at a
// quarter of the box's memory, never under 256 MB (cx-private#2081:
// reverse-complement's OUT bailed at the game's 254 MB input, where its main
// holds the input and its answer in one call, at the fixed 256 MB the
// training never reached; the whole call then ran again on the compiled
// tree — 1,801 ms and 1,930 MB against Go's 139 ms and 162 MB). Here grow
// doubles a 1 MB string eight times in a [?loop] whose values are too large
// to compact at a [continue] (native_compact_words_max), so its call's arena
// holds every copy: 511 MB, past the old fixed cap. It runs native to the
// end with no bail, its answer the walker's. The box must hold 2 GB or more
// (every suite box does); under that the floor stands and the run bails.

const native_arena_cap_program = "[?lib 'cx-stdlib/strings' as=str]
[?def grow (\$s \$k) [?loop [= \$i 0] [= \$t \$s] [?if [= \$i \$k] [then [break [\$str:length \$t]]] [else [continue [+ \$i 1] [\$concat \$t \$t]]]]]]
[?for [in \$k (1, 2, 3, 8)] [yield [\$grow [\$str:repeat 'abcdefgh' 131072] \$k]]]
"

fn nac_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_call_past_256_mb_runs_native_under_the_boxs_cap() {
	dir := os.join_path(os.temp_dir(), 'cx_nac_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'grow.cx')
	os.write_file(file, native_arena_cap_program) or { panic(err) }
	walker := nac_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	// 1 MB doubled once, twice, three times and eight times
	assert walker.output.trim_space() == '2097152\n4194304\n8388608\n268435456', walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := nac_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1', file)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'grow never answered natively: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert !native.output.contains('cx-native: bail'), 'the call outgrew the fixed cap and bailed: ${native.output}'
}
