module main

import os
import testenv

// native_free_cache_par_test.v — a free name's converted value is kept for the
// calls that read the same node (cx-private#2007): spectral-norm's row lambda,
// called by [par] workers with no host frame, reads its captured vector u on
// every call; the conversion is made once per thread (the thread's own pool)
// and the calls after it hit the cache. walker == native.

const native_fcache_program = '[?def times (\$u)
  [?to-array [?map [\$range 1 [\$count \$u]]
    [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [/ 1.0e0 [+ \$i \$j]] \$uj]]]]]]
    [par]]]]
[?let [= \$u [?for-array [in \$_ [\$range 1 400]] [yield 1.0e0]]]
  [\$sum [\$times [\$times \$u]]]]'

fn nfc_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_fcache_program)}')
}

fn test_a_captured_vector_is_converted_once_per_thread_under_par() {
	walker := nfc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nfc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nfc_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	// the lambda's free name u is read through a pool on every traced call
	frees := lines.filter(it.starts_with('cx-native: free 0 u '))
	assert frees.len > 0, native.output
	assert frees.filter(it.contains('pool false')).len == 0, 'a call read u with no pool: ${frees}'
	// 800 calls read u; it is converted at most once per thread per vector
	first := lines.filter(it.starts_with('cx-native: free cache first conversion')).len
	assert first > 0, native.output
	assert first <= 64, 'u converted ${first} times for 800 calls'
	// the program's two [$times] calls read two vectors (the inner's u and its
	// answer): a pooled worker that converted the first re-converts once at the
	// second — one miss per thread per vector, never more (before cx-core-code#145's
	// cold-wait the inner call ran on the compiled tree while the function built,
	// so no worker had converted the first vector and no call missed)
	missed := lines.filter(it.starts_with('cx-native: free cache miss'))
	assert missed.len <= first, 'u missed its cache more often than it was first converted (${missed.len} misses, ${first} first conversions): ${missed}'
	assert missed.filter(!it.contains('n 400 -> 400')).len == 0, 'a miss outside the vector change: ${missed}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
