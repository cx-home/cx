module main

import os
import testenv

// compiled_map_get_arity_test.v — cx-core-code#388: a def's walker body and
// its compiled form must answer `[$map-get …]` alike for every arity. map.md
// §3 gives `get` two arguments ($m, $k); a default is `[?else [$map:get $m $k]
// D]` (§4). The walker refuses any other arity (CXER0100, map_native_operand);
// the compiled form reached the env-free stdlib chain instead, whose re-module
// `map-get` took two or more arguments and ignored the rest — so
// `[+ $x [$map-get $m "n" 0]]` answered 6 compiled and CXER0100 walked (a miss
// bailed to the walker and was refused there). Each row runs 70 times, past a
// module def's compile-on-heat (cx-core-code#368 P1, read 64), in the program
// and through a [?lib] module, compiled on and off; the two answers are equal
// and every arity but two is refused.

const mga_module = '[?def g scope=public pure (\$x \$m) [+ \$x [\$map-get \$m "n" 0]]]
[?def g2 scope=public pure (\$x \$m) [+ \$x [?else [\$map-get \$m "n"] 0]]]'

const mga_program = '[?lib \x27./m.cx\x27 as=m]
[?def h3 (\$x \$m) [+ \$x [\$map-get \$m "n" 0]]]
[?def miss3 (\$x \$m) [+ \$x [\$map-get \$m "z" 0]]]
[?def h5 (\$x \$m) [+ \$x [\$map-get \$m "n" 0 9 9]]]
[?def bare3 (\$m) [\$map-get \$m "n" 0]]
[?def h1 (\$x \$m) [+ \$x [\$map-get \$m]]]
[?def h2 (\$x \$m) [+ \$x [\$map-get \$m "n"]]]
[?def miss2 (\$x \$m) [+ \$x [?else [\$map-get \$m "z"] 0]]]
[?for [in \$i [\$range 1 70]] [yield ([?match [\$m:g \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$m:g2 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$h3 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$miss3 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$h5 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$bare3 {n: \$i}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$h1 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$h2 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]], [?match [\$miss2 \$i {n: 5}] [case _::err \x27refused\x27] [case \$v \$v]])]]'

fn mga_run(dir string, env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('cd ${os.quoted_path(dir)} && ${env} ${os.quoted_path(cx)} --allow-all p.cx')
}

fn test_map_get_answers_alike_walked_and_compiled() {
	dir := os.join_path(os.temp_dir(), 'cx_map_get_arity_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), mga_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'p.cx'), mga_program) or { panic(err) }
	walker := mga_run(dir, 'CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := mga_run(dir, 'CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output == walker.output, 'compiled ${compiled.output}\nvs walker ${walker.output}'
	// every arity but two refuses; two answers the member, a miss through [?else]
	rows := walker.output.trim_space().split_into_lines()
	assert rows.len == 70, walker.output
	for i, row in rows {
		x := i + 1
		assert row == '(refused, ${x + 5}, refused, refused, refused, refused, refused, ${x + 5}, ${x})', 'row ${x}: ${row}'
	}
}
