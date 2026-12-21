module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// def_body_lazy_test.v — cx-core-code#142 lever 6.
//
// A program `[?def]`'s body AST is parsed again at the def's first call and
// held from then on; where the def loads it is parsed and checked (its shape,
// its purity, every parse refusal) and dropped. The AST was ~7 KB a def of the
// issue's one-line body (~22 nodes), held for defs a program never calls:
// 10,000 such defs and one call marked ~106 MB live after lever 5. Lever 2's
// pre-parse is not used for a run: the program is held for the whole run, and a
// pre-parsed body would be held with it. CX_LAZY_TRACE=1 names each body parse
// ("cx-lazy: body NAME") on stderr.

fn body_run(path string, env_prefix string) (string, []string) {
	r := os.execute('${env_prefix} ${testenv.cx_bin()} ${path}')
	assert r.exit_code == 0, r.output
	mut out := []string{}
	mut bodies := []string{}
	for line in r.output.split_into_lines() {
		if line.starts_with('cx-lazy: body ') {
			bodies << line.all_after('cx-lazy: body ')
		} else if !line.starts_with('cx-lazy: ') {
			out << line
		}
	}
	return out.join('\n'), bodies
}

// BUDGET_NOTE: the 20,000-def run peaked at 517 MiB with lever 5 (bodies held
// whole) and 383 MiB with lever 6, x3 each on the release dev build (macOS
// arm64, -gc e); the budget sits between, 17 % over lever 6's peak, so a
// change that holds every uncalled body again fails it.
const many_defs_budget_bytes = i64(450) * 1024 * 1024

fn body_file(name string, src string) string {
	path := os.join_path(os.temp_dir(), 'cx_def_body_${name}_${os.getpid()}.cx')
	os.write_file(path, src) or { panic(err) }
	return path
}

fn test_a_def_body_is_parsed_at_its_first_call_and_only_then() {
	// f1 calls f3 (declared after it) and itself; f2 is never called
	path := body_file('first', '[?def f1 (\$x \$y) [?if [> \$x 3] [then [\$f1 [- \$x 1] \$y]] [else [\$f3 \$x \$y]]]]\n' +
		'[?def f2 (\$x) [* \$x 2]]\n' + '[?def f3 (\$a \$b) [?if [< \$a \$b] [then [+ \$a \$b]] [else [- \$a \$b]]]]\n' +
		'[out [\$f1 1 5] [\$f1 9 2] [\$f1 1 5]]\n')
	defer {
		os.rm(path) or {}
	}
	out, bodies := body_run(path, 'CX_LAZY_TRACE=1')
	walker, _ := body_run(path, 'CX_COMPILED_DEFS=0')
	assert out == walker, 'lazy ${out} vs eager ${walker}'
	assert out.contains('[out 6 1 6]'), out
	assert bodies.filter(it == 'f1').len == 1, 'f1 parsed ${bodies}'
	assert bodies.filter(it == 'f3').len == 1, 'f3 parsed ${bodies}'
	assert 'f2' !in bodies, 'f2 was never called but its body was parsed: ${bodies}'
}

fn test_a_def_load_still_refuses_what_its_body_parse_refuses() {
	shape := body_file('shape', '[?def h (\$x) [?let [= \$a 1] \$a \$x]]\n[out 1]\n')
	impure := body_file('impure', '[?def g (\$x) [\$now]]\n[out 1]\n')
	redecl := body_file('redecl', '[?def k (\$x) \$x]\n[?def k (\$x) [+ \$x 1]]\n[out 1]\n')
	defer {
		os.rm(shape) or {}
		os.rm(impure) or {}
		os.rm(redecl) or {}
	}
	for p in [shape, impure, redecl] {
		r := os.execute('${testenv.cx_bin()} ${p}')
		assert r.exit_code != 0, 'a def that cannot load loaded: ${r.output}'
		assert !r.output.contains('[out 1]'), r.output
	}
	r := os.execute('${testenv.cx_bin()} ${redecl}')
	assert r.output.contains('CXER0205'), r.output
}

fn test_first_calls_from_many_async_bodies_parse_a_body_once() {
	path := body_file('async', '[?def f (\$i \$k) [?let [= \$a [* \$i \$k]] [+ \$a 1]]]\n' +
		'[out [?splice [?await-all [?for [in \$i [\$range 1 64]] [yield [?async [\$f \$i 2]]]]]]]\n')
	defer {
		os.rm(path) or {}
	}
	want := '[out ' + []string{len: 64, init: '${(index + 1) * 2 + 1}'}.join(' ') + ']'
	for _ in 0 .. 20 {
		out, bodies := body_run(path, 'CX_LAZY_TRACE=1')
		assert out.contains(want), out
		assert bodies.filter(it == 'f').len == 1, 'f parsed ${bodies.len} times'
	}
}

// 20,000 of the issue's one-line defs and one call, the issue's repro: its peak
// resident set, as a child, under a budget its AST held whole exceeds
// (BUDGET_NOTE below).
fn test_uncalled_defs_do_not_hold_their_bodies() {
	mut src := []string{cap: 20_001}
	for i in 1 .. 20_001 {
		src << '[?def f${i} (\$x \$y) [?let [= \$a [+ \$x ${i}]] [= \$b [* \$y 2.5e0]] [?if [< \$a \$b] [then [+ \$a \$b \$x]] [else [- \$a \$b]]]]]'
	}
	src << '[\$f1 1 2]'
	path := body_file('many', src.join('\n') + '\n')
	defer {
		os.rm(path) or {}
	}
	r := os.execute('${testenv.cx_bin()} ${path}')
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '8.0e0', r.output
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < many_defs_budget_bytes, '20,000 defs and one call peaked at ${peak} B (budget ${many_defs_budget_bytes} B; cx ${testenv.cx_bin()})'
}
