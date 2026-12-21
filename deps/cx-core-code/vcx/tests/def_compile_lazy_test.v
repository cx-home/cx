module main

import os
import testenv

// def_compile_lazy_test.v — cx-core-code#142 lever 5.
//
// A program `[?def]`'s compiled form is built at the def's first call, not
// where the def loads: a defs-only file of 50,000 one-line defs held ~10 KB
// of compiled tree per def for defs it never called (1,358 MB marked at its
// last collection; 854 MB with CX_COMPILED_DEFS=0). The def's checks — its
// purity (CXER0233) and its shape (code.md §11) — still run where it loads;
// only the compile waits. CX_LAZY_TRACE=1 names each compile on stderr.

fn lazy_run(path string, env_prefix string) (string, []string) {
	r := os.execute('${env_prefix} ${testenv.cx_bin()} ${path}')
	assert r.exit_code == 0, r.output
	mut out := []string{}
	mut compiles := []string{}
	for line in r.output.split_into_lines() {
		if line.starts_with('cx-lazy: compile ') {
			compiles << line.all_after('cx-lazy: compile ')
		} else if !line.starts_with('cx-lazy: ') {
			out << line
		}
	}
	return out.join('\n'), compiles
}

fn lazy_file(name string, src string) string {
	path := os.join_path(os.temp_dir(), 'cx_def_lazy_${name}_${os.getpid()}.cx')
	os.write_file(path, src) or { panic(err) }
	return path
}

fn test_a_def_compiles_at_its_first_call_and_only_then() {
	// f1 calls f3, declared after it; f2 is never called
	path := lazy_file('first', '[?def f1 (\$x \$y) [?let [= \$a [+ \$x 1]] [\$f3 \$a \$y]]]\n' +
		'[?def f2 (\$x) [* \$x 2]]\n' + '[?def f3 (\$a \$b) [?if [< \$a \$b] [then [+ \$a \$b]] [else [- \$a \$b]]]]\n' +
		'[out [\$f1 1 5] [\$f1 9 2] [\$f1 1 5]]\n')
	defer {
		os.rm(path) or {}
	}
	out, compiles := lazy_run(path, 'CX_LAZY_TRACE=1')
	walker, wc := lazy_run(path, 'CX_COMPILED_DEFS=0 CX_LAZY_TRACE=1')
	assert out == walker, 'compiled ${out} vs walker ${walker}'
	assert out.contains('[out 7 8 7]'), out
	assert compiles.filter(it == 'f1').len == 1, 'f1 compiled ${compiles}'
	assert compiles.filter(it == 'f3').len <= 1, 'f3 compiled ${compiles}'
	assert 'f2' !in compiles, 'f2 was never called but compiled: ${compiles}'
	assert wc.len == 0, 'CX_COMPILED_DEFS=0 compiled ${wc}'
}

fn test_a_def_load_still_refuses_its_purity_and_shape_faults() {
	impure := lazy_file('impure', '[?def g (\$x) [\$now]]\n[out 1]\n')
	shape := lazy_file('shape', '[?def h (\$x) [?let [= \$a 1] \$a \$x]]\n[out 1]\n')
	defer {
		os.rm(impure) or {}
		os.rm(shape) or {}
	}
	for p in [impure, shape] {
		r := os.execute('${testenv.cx_bin()} ${p}')
		assert r.exit_code != 0, 'a def that cannot load loaded: ${r.output}'
		assert !r.output.contains('[out 1]'), r.output
	}
}

fn test_first_calls_from_many_async_bodies_compile_a_def_once() {
	path := lazy_file('async', '[?def f (\$i \$k) [?let [= \$a [* \$i \$k]] [+ \$a 1]]]\n' +
		'[out [?splice [?await-all [?for [in \$i [\$range 1 64]] [yield [?async [\$f \$i 2]]]]]]]\n')
	defer {
		os.rm(path) or {}
	}
	want := '[out ' + []string{len: 64, init: '${(index + 1) * 2 + 1}'}.join(' ') + ']'
	for _ in 0 .. 20 {
		out, compiles := lazy_run(path, 'CX_LAZY_TRACE=1')
		assert out.contains(want), out
		assert compiles.filter(it == 'f').len <= 1, 'f compiled ${compiles.len} times'
	}
}
