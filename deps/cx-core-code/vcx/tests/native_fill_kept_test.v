module main

import os
import testenv

// native_fill_kept_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// a built program links the builtins its kept defs call, not those of every
// def of every module it carries. The module imports cx-stdlib/re for `regexy`,
// an entry run.cx never names, and its `plain` calls `[$str:replace …]` and
// `[$str:split …]`: the bare words `replace` and `split` kept cx-stdlib/re's
// defs of those names, and the build read the natives of every carried text
// whole — the executable linked the re dispatcher and RE2 for a program that
// calls no pattern (reverse-complement, whose streaming path does exactly
// this: seven resident pages of an idle 4.4 MB on box-2 arm64).

const fk_module = "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/strings' as=str]
[?const lower-pat [\$re:compile \"[a-z]+\"]]
[?def regexy scope=public (\$t) [\$str:join [\$re:find-all-text \$lower-pat \$t] ',']]
[?def plain scope=public (\$t) [\$str:join [\$str:split [\$str:replace \$t 'a' 'b'] ','] '+']]
"

const fk_run = "[?lib './m.cx' as=s]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?do [\$io:write-file \"/dev/stdout\" [\$concat [\$s:ENTRY 'a,ca,d'] \"\\n\"]] [\$env:exit 0]]
"

fn fk_builtins(dir string, exe string) []string {
	v := os.execute('cd ${os.quoted_path(dir)} && ./${exe} --version')
	for line in v.output.split_into_lines() {
		if line.starts_with('builtins ') {
			return line.all_after('builtins ').split(' ')
		}
	}
	return []string{}
}

fn test_a_built_program_links_the_builtins_its_kept_defs_call() {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	cx := os.quoted_path(testenv.cx_bin())
	dir := os.join_path(os.temp_dir(), 'cx-fill-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	q := os.quoted_path(dir)
	os.write_file(os.join_path(dir, 'm.cx'), fk_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), fk_run.replace('ENTRY', 'plain')) or { panic(err) }
	os.write_file(os.join_path(dir, 'runre.cx'), fk_run.replace('ENTRY', 'regexy')) or {
		panic(err)
	}
	src := os.execute('cd ${q} && env HOME=${q} ${cx} --allow-all run.cx')
	assert src.exit_code == 0 && src.output == 'b+cb+d\n', 'the source run: ${src.output}'
	// a plain build evaluates every const of a module it loads, so its module
	// compiles the pattern inside the entry (m2.cx)
	os.write_file(os.join_path(dir, 'm2.cx'), fk_module.replace('[?const lower-pat [\$re:compile "[a-z]+"]]\n',
		'').replace('\$lower-pat', '[\$re:compile "[a-z]+"]')) or { panic(err) }
	for mode in ['--native', ''] {
		if mode == '' {
			for f in ['run.cx', 'runre.cx'] {
				t := os.read_file(os.join_path(dir, f)) or { panic(err) }
				os.write_file(os.join_path(dir, f), t.replace('./m.cx', './m2.cx')) or { panic(err) }
			}
		}
		b := os.execute('cd ${q} && env HOME=${q} ${cx} build ${mode} --allow-all run.cx -o p')
		assert b.exit_code == 0, 'the program builds ${mode}: ${b.output}'
		r := os.execute('cd ${q} && env HOME=${q} ./p')
		assert r.exit_code == 0 && r.output == src.output, 'OUT (${mode}) answers the source run: ${r.output}'
		got := fk_builtins(dir, 'p')
		println('native_fill_kept: build ${mode}: builtins ${got}')
		assert 'strings' in got, 'the strings dispatcher is linked: ${got}'
		assert 're' !in got, 'build ${mode}: the program calls no pattern — the entry that does is never named — and links the re dispatcher: ${got}'
		// the entry that calls the pattern links it, and answers
		b2 := os.execute('cd ${q} && env HOME=${q} ${cx} build ${mode} --allow-all runre.cx -o pre')
		assert b2.exit_code == 0, 'the pattern program builds ${mode}: ${b2.output}'
		r2 := os.execute('cd ${q} && env HOME=${q} ./pre')
		assert r2.exit_code == 0 && r2.output == 'a,ca,d\n', 'the pattern OUT (${mode}): ${r2.output}'
		assert 're' in fk_builtins(dir, 'pre'), 'the pattern program links re: ${fk_builtins(dir,
			'pre')}'
		// the A/B arm: every word names every module's def, every text is read whole
		b0 := os.execute('cd ${q} && env HOME=${q} CX_KEEP_ALIAS=0 ${cx} build ${mode} --allow-all run.cx -o p0')
		assert b0.exit_code == 0, 'the program builds ${mode} under CX_KEEP_ALIAS=0: ${b0.output}'
		r0 := os.execute('cd ${q} && env HOME=${q} ./p0')
		assert r0.exit_code == 0 && r0.output == src.output, 'that OUT answers: ${r0.output}'
		assert 're' in fk_builtins(dir, 'p0'), 'CX_KEEP_ALIAS=0 links what the build linked before: ${fk_builtins(dir,
			'p0')}'
	}
}
