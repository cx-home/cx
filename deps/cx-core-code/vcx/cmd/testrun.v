module main

import os
import code { grant_scope_install, grant_scope_root, opt_root, refuse_unenforced_grant_scope }
import cx

// `cx test [PATH…] [--allow-*]` — test.md §2.3's runner (cx-private#1552,
// RULED: STREAM-1 on the letter's (1)(a) (2)(a) (3)(a)).
//
// Discovery: each PATH that is a file is a test file; each that is a
// directory (default: the working directory) is searched recursively for
// `*_test.cx`. In each file every `[?def test-NAME …]` is a test. A test
// passes if it returns without an err (§2.3: "passes if it returns without
// raising"); an [err …] result or a raised refusal fails it, naming the err.
// Parameterized (§2.4): a `[?const test-NAME-cases (…)]` beside the def is a
// sequence of `[case A B …]`; each case calls the def with the case's items as
// its positional arguments and reports `test-NAME[i]`.
//
// Grants: the runner grants nothing implicitly — a test that reads a fixture
// runs under the `--allow-read` its command line carries (the letter's (2)(a)).
// Exit: 0 when every test passes, 1 when any fails or a file does not load,
// 2 on a usage error.
fn run_test(args []string) {
	mut paths := []string{}
	mut allow_all := false
	mut allow_common := false
	mut allow_caps := []string{}
	mut net_specs := []string{}
	mut read_roots := []string{}
	mut write_roots := []string{}
	for a in args {
		if a == '-h' || a == '--help' {
			println('Usage: cx test [PATH…] [--allow-<cap>…]')
			exit(0)
		} else if a == '--allow-all' {
			allow_all = true
		} else if a == '--allow-common' {
			allow_common = true
		} else if a.starts_with('--allow-') {
			rest_cap := a['--allow-'.len..]
			cap_name := rest_cap.all_before('=')
			if cap_name == '' || cap_name !in code.capability_names() {
				eprintln('cx test: unknown flag ${a}')
				exit(2)
			}
			refuse_unenforced_grant_scope('cx test', a, cap_name, rest_cap)
			if r := opt_root(grant_scope_root(cap_name, rest_cap, 'read')) { read_roots << r }
			if w := opt_root(grant_scope_root(cap_name, rest_cap, 'write')) { write_roots << w }
			allow_caps << cap_name
			if cap_name == 'net' && rest_cap.contains('=') {
				net_specs << rest_cap.all_after('=')
			}
		} else if a.starts_with('-') {
			eprintln('cx test: unknown flag ${a}')
			exit(2)
		} else {
			paths << a
		}
	}
	if paths.len == 0 {
		paths << '.'
	}
	mut files := []string{}
	for p in paths {
		if os.is_dir(p) {
			mut found := os.walk_ext(p, '_test.cx')
			found.sort()
			files << found
		} else if os.is_file(p) {
			files << p
		} else {
			eprintln('cx test: ${p}: no such file or directory')
			exit(2)
		}
	}
	mut passed := 0
	mut failed := 0
	for f in files {
		p, fl := run_test_file(f, allow_all, allow_common, allow_caps, net_specs, read_roots,
			write_roots)
		passed += p
		failed += fl
	}
	println('cx test: ${passed} passed, ${failed} failed, ${files.len} file(s)')
	exit(if failed > 0 { 1 } else { 0 })
}

fn test_install_caps(allow_all bool, allow_common bool, allow_caps []string, net_specs []string, read_roots []string, write_roots []string) {
	if allow_all {
		code.caps_set_all()
	} else if allow_common {
		code.caps_set_common()
	} else {
		code.caps_set_list(allow_caps) or {
			eprintln('cx test: ${err.msg()}')
			exit(2)
		}
		if net_specs.len > 0 {
			code.caps_set_net_hosts(net_specs)
		}
		grant_scope_install(read_roots, write_roots)
	}
}

// test_def_names lists the file's `[?def test-NAME …]` names in source order.
fn test_def_names(src string) []string {
	mut out := []string{}
	mut i := 0
	for {
		j := src.index_after('[?def ', i) or { break }
		mut k := j + '[?def '.len
		for k < src.len && src[k] == ` ` {
			k++
		}
		mut e := k
		for e < src.len && (src[e].is_alnum() || src[e] == `-` || src[e] == `_`) {
			e++
		}
		name := src[k..e]
		if name.starts_with('test-') && name !in out {
			out << name
		}
		i = e
	}
	return out
}

fn test_eval(src string, mut env code.MatchEnv) !cx.Node {
	prog := cx.parse_program(src)!
	r := code.eval(prog.body, mut env)!
	return code.force_lazy_result(r, mut env)
}

// test_verdict reports one test: an err result or a raised refusal fails it.
fn test_verdict(label string, file string, src string, mut env code.MatchEnv) bool {
	v := test_eval(src, mut env) or {
		println('FAIL ${label} (${file}): ${err.msg()}')
		return false
	}
	if code.is_err_value(v) {
		println('FAIL ${label} (${file}): ${code.render_canonical(v).trim_space()}')
		return false
	}
	println('PASS ${label}')
	return true
}

fn run_test_file(file string, allow_all bool, allow_common bool, allow_caps []string, net_specs []string, read_roots []string, write_roots []string) (int, int) {
	src := os.read_file(file) or {
		println('FAIL ${file}: cannot read: ${err}')
		return 0, 1
	}
	code.set_program_dir(os.dir(os.real_path(file)))
	test_install_caps(allow_all, allow_common, allow_caps, net_specs, read_roots, write_roots)
	mut env := code.new_env()
	defer {
		env.close()
	}
	code.test_hooks_reset()
	test_eval(src, mut env) or {
		println('FAIL ${file}: does not load: ${err.msg()}')
		return 0, 1
	}
	mut passed := 0
	mut failed := 0
	if !test_run_hooks('before-all', file, mut env) {
		return 0, 1
	}
	for name in test_def_names(src) {
		if name.ends_with('-cases') {
			continue
		}
		cases_name := '${name}-cases'
		if src.contains('[?const ${cases_name} ') || src.contains('[?const ${cases_name}\n') {
			cases := test_eval('\$${cases_name}', mut env) or {
				println('FAIL ${name} (${file}): ${cases_name}: ${err.msg()}')
				failed++
				continue
			}
			for ci, c in code.iterate_pub(cases) {
				// the case's items bind as values (never re-spelled as source)
				mut call := '[\$${name}'
				if c.is_element() {
					for ii, it in c.element().items {
						env.bind_set('cx-test-arg-${ii}', it)
						call += ' \$cx-test-arg-${ii}'
					}
				}
				call += ']'
				if test_verdict_hooked('${name}[${ci}]', file, call, mut env) {
					passed++
				} else {
					failed++
				}
			}
			continue
		}
		if test_verdict_hooked(name, file, '[\$${name}]', mut env) {
			passed++
		} else {
			failed++
		}
	}
	if !test_run_hooks('after-all', file, mut env) {
		failed++
	}
	return passed, failed
}

// test_run_hooks calls the registered thunks of `kind` in order; an err from
// one fails the run it brackets.
fn test_run_hooks(kind string, file string, mut env code.MatchEnv) bool {
	for h in code.test_hooks(kind) {
		r := code.apply_fn_value(h, []cx.Node{}, mut env) or {
			println('FAIL ${kind} (${file}): ${err.msg()}')
			return false
		}
		if code.is_err_value(r) {
			println('FAIL ${kind} (${file}): ${code.render_canonical(r).trim_space()}')
			return false
		}
	}
	return true
}

// test_verdict_hooked is one test (or one case) inside before-each / after-each
// (test.md §3.3's runner order).
fn test_verdict_hooked(label string, file string, src string, mut env code.MatchEnv) bool {
	if !test_run_hooks('before-each', file, mut env) {
		return false
	}
	ok := test_verdict(label, file, src, mut env)
	after := test_run_hooks('after-each', file, mut env)
	return ok && after
}
