module main

import os
import testenv

// native_record_free_string_test.v — cx-private#2009 and cx-examples#301.
// (1) A native lambda whose free name holds a record converts the record once
// per thread and def and reuses it while the name holds the same map: json-codec's
// timed emit lambda converted $parsed, the whole parsed document, on every call.
// Another record under the same name is a miss and converts again, and the
// first one again after it answers its own text (the cache keys the map's
// address and entry count).
// (2) [$string X] of an int is written by the native code itself (the [?str]
// hole's decimal): sql-roundtrips' key-of crossed to the host on each call.
// walker == native, byte for byte.

const rec_program = '[?lib \x27cx-stdlib/json\x27 as=json]
[?def timed impure (\$n \$f) [?reduce [\$range 1 \$n] [using [?fn (\$prev \$i) [\$f]]] [init null]]]
[?def emit-of impure (\$r) [\$timed 300 [?fn () [\$json:emit \$r.last]]]]
[?def key-of (\$i) [\$string [+ 1 [% [* \$i 7919] 10000]]]]
[?def neg-of (\$i) [\$string [- 0 [* \$i 1000000007]]]]
[?let [= \$r1 {ns: 1, last: {a: 1, b: \x27x\x27, c: [1, 2]}}]
      [= \$r2 {ns: 2, last: {a: 2, b: \x27y\x27, c: [3]}}]
  ([\$emit-of \$r1], [\$emit-of \$r2], [\$emit-of \$r1],
   [\$count [?for [in \$i [\$range 1 300]] [yield [\$key-of \$i]]]],
   [\$key-of 0], [\$key-of 299], [\$neg-of 0], [\$neg-of 300], [\$neg-of 9223372])]'

const rec_want = '(\'{"a":1,"b":"x","c":[1,2]}\', \'{"a":2,"b":"y","c":[3]}\', \'{"a":1,"b":"x","c":[1,2]}\', 300, \'1\', \'7782\', \'0\', \'-300000002100\', \'-9223372064563604\')'

fn rec_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(rec_program)}')
}

fn test_a_record_free_name_is_converted_once_and_a_string_of_an_int_stays_native() {
	walker := rec_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.trim_space() == rec_want, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nrfs_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := rec_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.any(it.contains('free cache first conversion')), native.output
	assert lines.filter(it.contains('free cache miss')).len == 2, native.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == rec_want, 'native ${native.output}'
}
