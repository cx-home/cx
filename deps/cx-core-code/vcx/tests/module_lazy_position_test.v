module main

// module_lazy_position_test.v — https://github.com/cx-home/cx-core-code/issues/391:
// a path-form library loads heads-only once this cx has checked its bytes
// (https://github.com/cx-home/cx-core-code/issues/378), each def's body parsed
// at its first call. That parse counted the body's line and column over the
// module file from byte 0 to the def (module_def_body_parse_from), so a run
// that calls many defs of a big library was quadratic in the file: a 1.18 MB
// library of 3,000 defs, every def called, read 74 G instructions heads-only
// against 4.3 G on its first (eager) run. The position now comes from a newline
// index of the module built once.
//   a — the heads-only run that calls every def of a 1.2 MB, 3,000-def library
//       answers as the eager run, in at most 2x its user time (red: ~12x)
//   b — an error raised in a lazily parsed body still names the def's own line
import os
import strings
import testenv

const mlp_defs = 3000

fn mlp_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-mlp-${tag}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'cache')) or { panic('mkdir: ${err.msg()}') }
	return dir
}

// mlp_lib — n public defs f<i> ($x) = $x + i, each after a 300-byte comment
// line (the file is ~1.2 MB, as cx-platform/connector is ~1 MB), plus `extra`
fn mlp_lib(n int, extra string) string {
	pad := '# ' + strings.repeat(`x`, 300) + '\n'
	mut b := strings.new_builder(n * 400)
	for i in 0 .. n {
		b.write_string(pad)
		b.write_string('[?def f${i} scope=public (\$x) [?let [= \$y [+ \$x ${i}]] [?if [> \$y 0] [then \$y] [else 0]]]]\n')
	}
	b.write_string(extra)
	return b.str()
}

struct MlpRun {
	rc   int
	out  string
	user f64
}

// mlp_run runs `prog` (a file in dir) with the cache in dir; user CPU seconds
fn mlp_run(dir string, prog string) MlpRun {
	cx := testenv.cx_bin()
	cmd := 'cd ${os.quoted_path(dir)} && env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'cache'))} CX_NATIVE=0 /usr/bin/time -p ${os.quoted_path(cx)} --allow-all ${prog} 2>${os.quoted_path(os.join_path(dir,
		'time.txt'))}'
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	mut user := 0.0
	mut rest := []string{}
	for l in (os.read_file(os.join_path(dir, 'time.txt')) or { '' }).split_into_lines() {
		if l.starts_with('user ') {
			user = l.all_after('user ').trim_space().f64()
		} else if !l.starts_with('real ') && !l.starts_with('sys ') {
			rest << l
		}
	}
	return MlpRun{
		rc:   r.exit_code
		out:  (r.output + rest.join('\n')).trim_space()
		user: user
	}
}

fn mlp_write(dir string, name string, text string) {
	os.write_file(os.join_path(dir, name), text) or { panic('write: ${err.msg()}') }
}

fn test_a_calling_every_def_heads_only_is_linear_in_the_file() {
	dir := mlp_dir('a')
	defer {
		os.rmdir_all(dir) or {}
	}
	mlp_write(dir, 'lib.cx', mlp_lib(mlp_defs, ''))
	mut calls := []string{}
	for i in 0 .. mlp_defs {
		calls << '[\$l:f${i} 1]'
	}
	mlp_write(dir, 'run.cx', "[?lib './lib.cx' as=l]\n[\$sum [${calls.join(', ')}]]\n")
	first := mlp_run(dir, 'run.cx')
	assert first.rc == 0 && first.out == '4501500', 'a: the first run: rc ${first.rc}: ${first.out}'
	second := mlp_run(dir, 'run.cx')
	assert second.rc == 0 && second.out == '4501500', 'a: the heads-only run: rc ${second.rc}: ${second.out}'
	println('mlp a: eager ${first.user} s, heads-only ${second.user} s user')
	// the floor keeps a sub-0.2 s eager read from making the bound a noise test
	bound := 2.0 * if first.user > 0.25 { first.user } else { 0.25 }
	assert second.user <= bound, 'a: the heads-only run took ${second.user} s user against the eager ${first.user} s (bound ${bound} s): a forced body counts its position over the file again'
}

fn test_b_an_error_in_a_lazily_parsed_body_names_its_own_line() {
	dir := mlp_dir('b')
	defer {
		os.rmdir_all(dir) or {}
	}
	// the last def divides by zero; it sits on line 2 * 3000 + 2 of the file
	mlp_write(dir, 'lib.cx', mlp_lib(mlp_defs, '\n[?def boom scope=public (\$x) [/ \$x 0]]\n'))
	mlp_write(dir, 'run.cx', "[?lib './lib.cx' as=l]\n[\$l:boom 1]\n")
	first := mlp_run(dir, 'run.cx')
	second := mlp_run(dir, 'run.cx')
	assert first.rc != 0 && second.rc != 0, 'b: boom answered: ${first.out} / ${second.out}'
	line := '${2 * mlp_defs + 2}'
	assert first.out.contains("at='${line}:"), 'b: the eager run does not name line ${line}: ${first.out}'
	assert second.out.contains("at='${line}:"), 'b: the heads-only run does not name line ${line}: ${second.out}'
}
