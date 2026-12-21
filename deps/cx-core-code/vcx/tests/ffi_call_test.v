module main

import os
import testenv

// ffi_call_test.v — cx-core-code#185 (ffi.md §3, §7): a C library built here
// with the system compiler, called through cx-stdlib/ffi. Idiom 190's
// `void scale(double *a, int n)` doubles an array in place and the call
// answers (null, the array as C left it); an int64 array summer; a mixed
// signature (doubles and ints interleaved, their banks filled in order);
// and the same program without --allow-ffi refuses CXER0271 naming ffi.

const c_src = '#include <stdint.h>
void scale(double *a, int n) { for (int i = 0; i < n; i++) a[i] *= 2.0; }
int64_t sum(int64_t *a, int64_t n) { int64_t s = 0; for (int64_t i = 0; i < n; i++) s += a[i]; return s; }
double mix(double x, int64_t k, double y, int64_t j) { return x * (double)k + y * (double)j; }
'

fn test_ffi_calls_a_c_library_built_here() {
	cc := os.find_abs_path_of_executable('cc') or { '' }
	if cc == '' {
		return // no C compiler: nothing to build the library with
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_ffi_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'lib190.c')
	os.write_file(src, c_src) or { panic(err) }
	ext := $if macos { 'dylib' } $else { 'so' }
	lib := os.join_path(dir, 'lib190.${ext}')
	b := os.execute('${os.quoted_path(cc)} -shared -fPIC -o ${os.quoted_path(lib)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	prog := "[?lib 'cx-stdlib/ffi' as=ffi]
[?let [= \$l [\$ffi:open '${lib}']]
      [= \$scale [\$ffi:fn \$l 'scale' (:void, :f64-array)]]
      [= \$sum [\$ffi:fn \$l 'sum' (:i64, :i64-array)]]
      [= \$mix [\$ffi:fn \$l 'mix' (:f64, :f64, :i64, :f64, :i64)]]
  ([\$ffi:call \$scale [1.0e0, 2.5e0, -3.0e0]], [\$ffi:call \$sum [1, 2, 3, 40]], [\$ffi:call \$mix 1.5e0 2 0.25e0 4])]"
	r := os.execute('${os.quoted_path(cx)} --allow-ffi -e ${os.quoted_path(prog)}')
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '((null, [2.0e0, 5.0e0, -6.0e0]), (46, [1, 2, 3, 40]), 4.0e0)', r.output
	denied := os.execute('${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert denied.output.contains('CXER0271') && denied.output.contains('ffi'), denied.output
}
