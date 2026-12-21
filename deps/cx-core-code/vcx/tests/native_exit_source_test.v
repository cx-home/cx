module main

import os
import time
import testenv

// native_exit_source_test.v — https://github.com/cx-home/cx-core-code/issues/382:
// a cold run that exits while the native tier is still building a unit left
// that unit's source <key>.<pid>.c in the cache, and no later run removed it
// (pcore371-w1: 38 sources after four cold runs of the #371 walk on box-2).
// The source is written before the build forks its compiler's shell (which
// removes it when the compile ends); an exit that overtakes a build between
// the write and the fork — past the exit's 500 ms hold, or a build still
// waiting for its turn — ended the process with the source on disk.
//
// The bar: a run that exits while a build is still before its compiler
// leaves no <key>.<pid>.c behind. Driven by the test pause of a build just
// before its compiler's shell starts (CX_NATIVE_CC_START_PAUSE_MS) set past
// the hold, so the exit always overtakes it.
//   a — one unit paused 1,500 ms: the process exits, and no <key>.<pid>.c is
//       in the cache 1 s later
//   b — the next run on the same cache (no pause) answers the same and
//       leaves no <key>.<pid>.* once its builds settle

const es_prog = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{one: [\$go 200]}'

fn es_home(tag string) string {
	home := os.join_path(os.temp_dir(), 'cx_nes_${tag}_${os.getpid()}')
	os.rmdir_all(home) or {}
	os.mkdir_all(home) or { panic(err) }
	return home
}

fn es_run(home string, prog string, env string) string {
	cx := testenv.cx_bin()
	r := os.execute('env -u XDG_CACHE_HOME -u CX_NATIVE -u CX_NATIVE_KEEP -u CX_NATIVE_EMIT HOME=${os.quoted_path(home)} CX_NATIVE_TCC=0 ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)} 2>&1')
	assert r.exit_code == 0, r.output
	return r.output
}

fn es_files(home string) []string {
	root := os.join_path(home, '.cache', 'cx-native')
	if !os.exists(root) {
		return []string{}
	}
	mut out := os.walk_ext(root, '').map(it[root.len + 1..])
	out.sort()
	return out
}

// es_pid_named: <key>.<pid>.<ext…> — a build's temporary name
fn es_pid_named(f string) bool {
	parts := os.file_name(f).split('.')
	return parts.len >= 3 && parts[0].len == 16 && parts[1].len > 0
		&& parts[1].bytes().all(it.is_digit())
}

fn es_sources(files []string) []string {
	return files.filter(es_pid_named(it) && it.ends_with('.c'))
}

fn test_a_run_that_exits_before_its_compiler_leaves_no_source() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no cc')
		return
	}
	home := es_home('a')
	defer {
		os.rmdir_all(home) or {}
	}
	prog := os.join_path(home, 'p.cx')
	os.write_file(prog, es_prog) or { panic(err) }
	out := es_run(home, prog, 'CX_NATIVE_CC_START_PAUSE_MS=1500')
	assert out.contains('{one: 136016700}'), out
	time.sleep(1000 * time.millisecond)
	files := es_files(home)
	left := es_sources(files)
	println('native_exit_source a: ${if left.len == 0 { 'GREEN' } else { 'RED' }} want no <key>.<pid>.c 1 s after the exit, got ${left} (cache ${files})')
	assert left.len == 0, 'sources left by a run that exited before its compiler: ${left}'
	// b — the next run on the same cache, no pause
	out2 := es_run(home, prog, '')
	assert out2 == out, 'the runs answered differently:\n${out}\n${out2}'
	t0 := time.ticks()
	mut files2 := es_files(home)
	for time.ticks() - t0 < 15000 {
		files2 = es_files(home)
		if !files2.any(es_pid_named(it)) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	left2 := files2.filter(es_pid_named(it))
	println('native_exit_source b: ${if left2.len == 0 { 'GREEN' } else { 'RED' }} want no <key>.<pid>.* after the next run settles, got ${left2}')
	assert left2.len == 0, 'files left under a temporary name after the next run: ${left2}'
}
