module main

// module_path_heads_test.v — https://github.com/cx-home/cx-core-code/issues/378
// (RULED (b), dispatcher 04:32 ET 12-08): a path-form library
// (`[?lib './lib.cx']`) loaded in full on every run — cx-platform/connector
// (920 KB) held 64 MB loaded by its path against 15 MB loaded by its bundled
// name, which is heads-only (cx-private#1977). The first load of a text by a
// cx runs the whole load-time check and records the text's digest; a later
// run of the same cx loading the same bytes is heads-only. A def that does not
// parse is still refused at load, and an edited file is checked whole again.
//
// Each row runs the built cx on a generated library in its own temp dir with
// XDG_CACHE_HOME pointed into it, and reads peak RSS (/usr/bin/time -l, the
// lower of two reads).
//   a — the second run answers the same and its peak sheds at least half of
//       what the library added to the first run's peak (base: no library)
//   b — a def that does not parse is refused at load, the second run too
//   c — an edited library (new bytes) loads whole again, then heads-only
import os
import strings
import testenv

const mph_defs = 3000

fn mph_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-mph-${tag}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'cache')) or { panic('mkdir: ${err.msg()}') }
	return dir
}

// mph_lib — a library of n public defs f<i> ($x) = $x + i, plus `extra`.
fn mph_lib(n int, extra string) string {
	mut b := strings.new_builder(n * 64)
	for i in 0 .. n {
		b.write_string('[?def f${i} scope=public (\$x) [?let [= \$y [+ \$x ${i}]] [?if [> \$y 0] [then \$y] [else 0]]]]\n')
	}
	b.write_string(extra)
	return b.str()
}

struct MphRun {
	rc  int
	out string
	kb  int
}

// mph_run runs `prog` (a file in dir) with the cache in dir; peak in KB.
fn mph_run(dir string, prog string) MphRun {
	cx := testenv.cx_bin()
	cmd := 'cd ${os.quoted_path(dir)} && env XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'cache'))} CX_NATIVE=0 /usr/bin/time -l ${os.quoted_path(cx)} --allow-all ${prog} 2>${os.quoted_path(os.join_path(dir,
		'time.txt'))}'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' sh -c ${os.quoted_path(cmd)}")
	mut kb := 0
	for l in (os.read_file(os.join_path(dir, 'time.txt')) or { '' }).split_into_lines() {
		if l.contains('maximum resident set size') {
			kb = int(l.trim_space().all_before(' ').i64() / 1024)
		}
	}
	return MphRun{
		rc:  r.exit_code
		out: r.output.trim_space()
		kb:  kb
	}
}

fn mph_write(dir string, name string, text string) {
	os.write_file(os.join_path(dir, name), text) or { panic('write: ${err.msg()}') }
}

fn test_a_the_second_run_of_the_same_bytes_loads_heads_only() {
	dir := mph_dir('a')
	mph_write(dir, 'lib.cx', mph_lib(mph_defs, ''))
	mph_write(dir, 'run.cx', "[?lib './lib.cx' as=l]\n[\$l:f2999 1]\n")
	mph_write(dir, 'base.cx', '[+ 2999 1]\n')
	mut base := mph_run(dir, 'base.cx').kb
	base = int_min(base, mph_run(dir, 'base.cx').kb)
	first := mph_run(dir, 'run.cx')
	assert first.rc == 0 && first.out == '3000', 'a: the first run: rc ${first.rc}: ${first.out}'
	mut second := mph_run(dir, 'run.cx')
	assert second.rc == 0 && second.out == '3000', 'a: the second run: rc ${second.rc}: ${second.out}'
	second = MphRun{
		...second
		kb: int_min(second.kb, mph_run(dir, 'run.cx').kb)
	}
	added := first.kb - base
	assert added > 2048, 'a: the library added only ${added} KB to the first run (base ${base} KB) — the row cannot discriminate'
	assert second.kb - base <= added / 2, 'a: the second run peaked ${second.kb} KB against the first ${first.kb} KB (base ${base} KB): the library still costs ${second.kb - base} KB of ${added} KB — it loaded in full again'
	os.rmdir_all(dir) or {}
}

fn test_b_a_def_that_does_not_parse_is_refused_at_load_every_run() {
	dir := mph_dir('b')
	mph_write(dir, 'bad.cx', mph_lib(5, '[?def broken scope=public (\$x) [+ \$x 1]\n'))
	mph_write(dir, 'run.cx', "[?lib './bad.cx' as=l]\n[\$l:f1 1]\n")
	first := mph_run(dir, 'run.cx')
	assert first.rc != 0, 'b: a library with an unparsable def loaded: ${first.out}'
	second := mph_run(dir, 'run.cx')
	assert second.rc == first.rc && second.out == first.out, 'b: the second run answered differently: rc ${second.rc} ${second.out} vs rc ${first.rc} ${first.out}'
	os.rmdir_all(dir) or {}
}

fn test_c_an_edited_library_is_checked_whole_again() {
	dir := mph_dir('c')
	mph_write(dir, 'lib.cx', mph_lib(mph_defs, ''))
	mph_write(dir, 'run.cx', "[?lib './lib.cx' as=l]\n[\$l:f2999 1]\n")
	full := mph_run(dir, 'run.cx')
	heads := mph_run(dir, 'run.cx')
	assert full.out == '3000' && heads.out == '3000', 'c: the runs answer: ${full.out} / ${heads.out}'
	// one more def: new bytes, the whole check again, then heads-only
	mph_write(dir, 'lib.cx', mph_lib(mph_defs, '[?def g scope=public (\$x) [+ \$x 7]]\n'))
	mph_write(dir, 'run.cx', "[?lib './lib.cx' as=l]\n[\$l:g 1]\n")
	edited := mph_run(dir, 'run.cx')
	assert edited.rc == 0 && edited.out == '8', 'c: the edited library answers: rc ${edited.rc}: ${edited.out}'
	again := mph_run(dir, 'run.cx')
	assert again.out == '8', 'c: the second run of the edited library answers: ${again.out}'
	assert edited.kb > again.kb + (full.kb - heads.kb) / 2, 'c: the edited library loaded heads-only before its check (${edited.kb} KB) or not after it (${again.kb} KB); unedited full ${full.kb} / heads ${heads.kb} KB'
	os.rmdir_all(dir) or {}
}
