module main

import os
import testenv

// string_float_fast_test.v — https://github.com/cx-home/cx-core-code/issues/412 P2: `[$string X]`
// of a float (the connector row's `[$string [$map-get $r "amount"]]`) is the canonical
// renderer's text built in one block (cx-core-data cx_format_float), and the compiled string
// arm answers a float as it answers an int or a string, without the builtin's argument array.
// The text is the same on the walker, the compiled tree and native code.

// 2,000 records of a float amount (3.701e1 · i, as the connector row's page carries them)
const bytes_prog = "[?lib 'cx-stdlib/perf' as=perf]
[?let [= \$recs [?to-array [?for [in \$i [\$range 1 2000]] [yield {amount: [* \$i 3.701e1]}]]]]
      [= \$c [\$perf:count [?fn () [?do [?for [in \$r \$recs] [yield [\$string [\$map-get \$r \"amount\"]]]] null]]]]
  \$c]"

const text_prog = "[?def s (\$x) [\$string \$x]]
[?let [= \$xs (0.0e0, -0.0e0, 1.5e0, -1.5e0, 1.2345e2, 1.0e21, 1.0e-7, 5.0e-324, 1.7976931348623157e308, -2.25e0, 1.0e-1, 3.701e1, 7.4020000000000001e1)]
  [?to-array [?for [in \$x \$xs] [yield [\$s \$x]]]]]"

fn run_arm(cx string, p string, envs string) string {
	r := os.execute('${envs} ${os.quoted_path(cx)} -e ${os.quoted_path(p)}')
	return r.output.trim_space()
}

// the number: at most 250,000 bytes for the 2,000 records' loop under [$perf:count] (the walker):
// 519,905 on core main, 296,017 with the list walk's pooled item frame (#412 P1) on cx-core-data
// 17b4962 (the renderer's six to eight small strings a float), 205,534 on cx-core-data b6a598d
// (one block) — box-p, 12-11. The issue's bar on its decoded records is 400,000.
fn test_the_string_of_a_float_takes_one_block() {
	cx := testenv.cx_bin()
	out := run_arm(cx, bytes_prog, '')
	mut bytes := -1
	for f in out.split(' ') {
		if f.starts_with('bytes=') {
			bytes = f.all_after('bytes=').int()
		}
	}
	assert bytes > 0, 'no bytes= in ${out}'
	assert bytes <= 250000, 'the [\$string] loop over 2,000 float records took ${bytes} bytes (want <= 250,000): ${out}'
}

fn test_a_floats_text_is_the_same_on_every_tier() {
	cx := testenv.cx_bin()
	walker := run_arm(cx, text_prog, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.contains("'0.0e0', '-0.0e0', '1.5e0', '-1.5e0', '1.2345e2', '1.0e21', '1.0e-7', '5.0e-324', '1.7976931348623157e308', '-2.25e0', '1.0e-1', '3.701e1', '7.402e1'"), 'walker: ${walker}'
	compiled := run_arm(cx, text_prog, 'CX_NATIVE=0')
	assert compiled == walker, 'compiled ${compiled} vs walker ${walker}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_strfloat_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := run_arm(cx, text_prog, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native == walker, 'native ${native} vs walker ${walker}'
}
