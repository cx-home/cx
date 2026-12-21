module main

import os
import testenv

// start_lazy_members_test.v — cx-private#2068: a built executable's bundled
// modules build each def's head and scope closure at its first reference, not
// all of them at `[?lib]`. These are the behaviours that laziness could break
// without a red anywhere else, each read through a program built --native (the
// path whose modules travel as images): a member called and taken as a value
// through its module alias, a member first reached from many `[?par-map]`
// workers at once (a fresh process each round, so the first build races), a
// member referred unqualified with `[only …]`, and the refusal for a member that
// does not exist (its text, suggestion included, unchanged).

fn lazy_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// built answers the stdout+stderr and exit code of program SRC built --native
// in a fresh directory and run ROUNDS times (the outputs must all agree).
fn built(tag string, src string, rounds int) (string, int) {
	return built_with(tag, src, rounds, '--native')
}

fn built_with(tag string, src string, rounds int, mode string) (string, int) {
	return built_env(tag, src, rounds, mode, '', fn (i int, out string) {})
}

// heads_built counts the full closures a run built from stubs for module
// member MEMBER (`<module>:<def>`), read from its CX_LAZY_TRACE lines
fn heads_built(out string, member string) int {
	return out.split_into_lines().filter(it == 'cx-lazy: head ${member}').len
}

// untraced is a run's output without its CX_LAZY_TRACE lines (whose order
// follows the [par] workers' schedule)
fn untraced(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-lazy: ')).join('\n')
}

// built_env is built_with run under the environment ENVS, each round's whole
// output handed to CHECK; the rounds agree on the output less its trace lines
fn built_env(tag string, src string, rounds int, mode string, envs string, check fn (int, string)) (string, int) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-lazy-members-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), src) or { panic(err) }
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build ${mode} --allow-all p.cx -o p')
	assert b.exit_code == 0, '${tag} builds: ${b.output}'
	mut first := ''
	mut code := 0
	for i in 0 .. rounds {
		r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${envs} ./p 2>&1')
		check(i, r.output)
		if i == 0 {
			first = r.output
			code = r.exit_code
		} else {
			assert untraced(r.output) == untraced(first) && r.exit_code == code, '${tag} round ${i} answered ${r.exit_code} `${r.output}`, round 0 ${code} `${first}`'
		}
	}
	return first, code
}

fn test_a_member_through_its_alias_by_call_and_as_a_value() {
	if !lazy_kit() {
		return
	}
	out, code := built('alias',
		'[?lib \'cx-stdlib/math\']\n[?lib \'cx-stdlib/strings\' as=s]\n[?lib \'cx-stdlib/env\']\n[?let [= \$f \$math:floor] [= \$u \$s:upper]\n  [?do [\$env:write-line [?str "{[\$f 2.7]} {[\$u "ab"]} {[\$math:sqrt 16.0e0]} {[\$s:lower "CD"]}"]] [\$env:exit 0]]]\n', 1)
	assert code == 0, out
	assert out.trim_space() == '2 AB 4.0e0 cd', out
}

fn test_a_member_first_reached_from_many_par_workers() {
	if !lazy_kit() {
		return
	}
	out, code := built('par',
		'[?lib \'cx-stdlib/math\']\n[?lib \'cx-stdlib/strings\' as=s]\n[?lib \'cx-stdlib/env\']\n[?let [= \$xs [?for [in \$x [\$range 1 64]] [par 8] [yield [\$s:length [\$s:upper [?str "{[\$math:floor [\$math:sqrt [cast \$x :float]]]}"]]]]]]\n  [?do [\$env:write-line [?str "{[\$sum \$xs]}"]] [\$env:exit 0]]]\n', 100)
	assert code == 0, out
	assert out.trim_space() == '64', out
}

fn test_a_member_referred_with_only() {
	if !lazy_kit() {
		return
	}
	out, code := built('only',
		'[?lib \'cx-stdlib/strings\' [only upper lower]]\n[?lib \'cx-stdlib/env\']\n[?do [\$env:write-line [?str "{[\$upper "ab"]}{[\$lower "CD"]}"]] [\$env:exit 0]]\n', 1)
	assert code == 0, out
	assert out.trim_space() == 'ABcd', out
}

// the refusal's text is pinned as the eager build answered it
fn test_a_missing_member_is_refused_as_before() {
	if !lazy_kit() {
		return
	}
	// a built executable with no native code: the training run of --native
	// refuses the program before it is built
	out, code := built_with('missing',
		'[?lib \'cx-stdlib/math\']\n[?lib \'cx-stdlib/env\']\n[?do [\$env:write-line [?str "{[\$math:flor 2.7]}"]] [\$env:exit 0]]\n',
		1, '')
	println('start_lazy_members: missing member answered ${code}: ${out.trim_space()}')
	assert code == 1, out
	assert out.trim_space() == '[err code=cx-err:CXER0136 message=\'E_NO_CALLABLE: no callable "math:flor" — did you mean `math:floor`?\' at=\'1:1\']error: the result carries an error value — cx-err:CXER0136 at /err', out
}

// many [par 8] workers first reach the same unbuilt members (defs with cx
// bodies, built lazily: not the self-forwards the module registers as the
// builtin): each member's full closure is built once per process (one
// `cx-lazy: head` line) and every worker answers through it, round after round
// in fresh processes
fn test_par_workers_build_each_stub_once() {
	if !lazy_kit() {
		return
	}
	out, code := built_env('paronce',
		'[?lib \'cx-stdlib/math\']\n[?lib \'cx-stdlib/strings\' as=s]\n[?lib \'cx-stdlib/env\']\n[?let [= \$xs [?for [in \$x [\$range 1 64]] [par 8] [yield [\$s:length [\$s:reverse [?str "{[\$math:sign [\$math:clamp \$x 1 9]]}"]]]]]]\n  [?do [\$env:write-line [?str "{[\$sum \$xs]}"]] [\$env:exit 0]]]\n',
		30, '--native', 'CX_LAZY_TRACE=1', fn (i int, o string) {
		for m in ['cx-stdlib/math:sign', 'cx-stdlib/math:clamp', 'cx-stdlib/strings:reverse'] {
			assert heads_built(o, m) == 1, 'round ${i}: ${m} built ${heads_built(o, m)} times: ${o}'
		}
	})
	assert code == 0, out
	assert untraced(out).trim_space() == '64', out
}

// a site that needs only a member's NAME (the did-you-mean listing of a missing
// member) builds no head: the unbuilt def is still listed; the one member the
// program called is built once
fn test_a_name_only_read_builds_no_head() {
	if !lazy_kit() {
		return
	}
	out, code := built_env('nameonly',
		'[?lib \'cx-stdlib/math\']\n[?lib \'cx-stdlib/env\']\n[?do [\$env:write-line [?str "{[\$math:sign -4]}"]] [\$env:write-line [?str "{[\$math:clammp 2 1 3]}"]] [\$env:exit 0]]\n',
		1, '', 'CX_LAZY_TRACE=1', fn (i int, o string) {})
	println('start_lazy_members: name-only read answered ${code}: ${untraced(out).trim_space()}')
	assert code == 1, out
	assert untraced(out).contains('did you mean `math:clamp`?'), out
	heads := out.split_into_lines().filter(it.starts_with('cx-lazy: head cx-stdlib/math:'))
	assert heads == ['cx-lazy: head cx-stdlib/math:sign'], 'heads built: ${heads}'
}

// a member reached only through a module body's own import alias
// (module_member_closure), and passed on as a value to a builtin
fn test_a_member_reached_through_a_module_alias_only() {
	if !lazy_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-lazy-members-modalias-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'),
		'[?lib \'cx-stdlib/strings\' as=s]\n[?def shout scope=public pure [returns string] (\$x::string) [\$s:title \$x]]\n[?def flip-all scope=public pure [returns any] (\$xs::any) [\$map \$xs \$s:reverse]]\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'p.cx'),
		'[?lib \'./m.cx\' as=m]\n[?lib \'cx-stdlib/env\']\n[?do [\$env:write-line [?str "{[\$m:shout "ab"]} {[\$m:flip-all ("cd", "ef")]}"]] [\$env:exit 0]]\n') or {
		panic(err)
	}
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all p.cx -o p')
	assert b.exit_code == 0, 'modalias builds: ${b.output}'
	r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_LAZY_TRACE=1 ./p 2>&1')
	println('start_lazy_members: module alias answered ${r.exit_code}: ${untraced(r.output).trim_space()}')
	assert r.exit_code == 0, r.output
	assert untraced(r.output).trim_space().starts_with('Ab '), r.output
	assert heads_built(r.output, 'cx-stdlib/strings:title') == 1, r.output
	assert heads_built(r.output, 'cx-stdlib/strings:reverse') == 1, r.output
}
