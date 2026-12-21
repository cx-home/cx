module main

import os
import time
import testenv

// native_tcc_cc_later_test.v — cx-private#2050: a unit the run-time tier built
// with tcc is built again with the optimizing compiler (cc -O2) in the
// background, into the cache, so the next process loads the optimized
// library (the cache prefers it); without it a hot pure program kept tcc's
// code in every later process (147 ms against 43 warm on box-1). The build
// starts when the process ends, one unit after another, detached: it never
// races the program for a core or for memory, and the process's exit does
// not wait for it. A killed build leaves no library a later process loads
// (the compiler writes a file of its own; only a whole library is renamed
// into place). CX_NATIVE_TCC=0 builds with cc as before and queues nothing.

const later_program = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def pa (\$k \$m) [\$sum [?for [in \$i [\$range \$k \$k]] [yield [+ \$m \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i] [\$pa \$i 5]]]] [init 0]]]
{go: [\$go 200]}'

fn later_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(later_program)}')
}

fn later_home(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_nlater_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn later_in_tree() bool {
	// testenv.tcc_kit_dir: tcc.exe and lib/libtcc1.a, the build's rule
	// (cx-core-code#338)
	if testenv.tcc_kit_dir() == '' {
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

// later_keys: the unit keys a trace names, from its library lines
fn later_keys(out string, suffix string) []string {
	mut keys := []string{}
	for l in out.split_into_lines() {
		if !l.starts_with('cx-native: ') || !l.contains('/cx-native/') || !l.ends_with(suffix) {
			continue
		}
		k := os.file_name(l).all_before('.')
		if k !in keys {
			keys << k
		}
	}
	keys.sort()
	return keys
}

// later_tcc_keys: the unit keys a trace names as tcc's — its library lines
// (<key>.tcc.dylib, the tcc.exe build) and its in-memory builds ('tcc built
// <key> in memory', cx-private#2088: libtcc in cx writes no library)
fn later_tcc_keys(out string) []string {
	mut keys := later_keys(out, '.tcc.dylib')
	for l in out.split_into_lines() {
		if l.starts_with('cx-native: tcc built ') && l.contains(' in memory ') {
			k := l.all_after('cx-native: tcc built ').all_before(' ')
			if k !in keys {
				keys << k
			}
		}
	}
	keys.sort()
	return keys
}

// later_settled waits until the background builds in HOME's cache are done:
// no unit source a build still reads and no library a compiler still writes
// (a build that does not finish fails the test, it is not a timing bar)
fn later_settled(home string) bool {
	dir := os.join_path(home, '.cache', 'cx-native')
	for _ in 0 .. 1200 {
		// the sources in the cache, the jobs in its jobs directory, the
		// outputs in the units' shards (cx-core-code#359)
		names := os.walk_ext(dir, '').map(os.file_name(it))
		if !names.any(it.ends_with('.cc.c') || it.contains('.cc.')) {
			return true
		}
		time.sleep(100 * time.millisecond)
	}
	return false
}

fn later_alive(home string) []string {
	// a process still at work in HOME, or a zombie of this test's own children
	me := os.getpid().str()
	r := os.execute('ps -axo pid=,ppid=,stat=,command=')
	return r.output.split_into_lines().filter(it.contains(home)
		|| (it.fields().len > 2 && it.fields()[1] == me && it.fields()[2].starts_with('Z')))
}

fn test_a_unit_tcc_built_is_built_by_cc_in_the_background_and_the_next_process_loads_that() {
	if !later_in_tree() {
		return
	}
	home := later_home('next')
	defer {
		os.rmdir_all(home) or {}
	}
	first := later_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert first.exit_code == 0, first.output
	tkeys := later_tcc_keys(first.output)
	assert tkeys.len >= 2, 'the hot defs were built by tcc: ${first.output}'
	queued := first.output.split_into_lines().filter(it.starts_with('cx-native: cc later '))
	assert queued.len == tkeys.len, 'every tcc-built unit is queued for the optimizing build: ${first.output}'
	assert later_settled(home), 'the background builds ended'
	dir := os.join_path(home, '.cache', 'cx-native')
	for k in tkeys {
		assert os.exists(os.join_path(dir, k[..2], '${k}.dylib')), 'the cache holds the cc -O2 build of ${k}: ${os.ls(dir) or {
			[]
		}}'
	}
	// nothing of the background build is left running, and no zombie (its
	// shell ends just after its last file is removed)
	for _ in 0 .. 100 {
		if later_alive(home).len == 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert later_alive(home).len == 0, 'no background build outlived its work: ${later_alive(home)}'
	second := later_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert second.exit_code == 0, second.output
	lines := second.output.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: tcc built ')), 'the second process built nothing: ${second.output}'
	assert !lines.any(it.starts_with('cx-native: cc later ')), 'the second process queued nothing: ${second.output}'
	assert later_tcc_keys(second.output).len == 0, 'no tcc build was loaded or made: ${second.output}'
	assert later_keys(second.output, '.dylib') == tkeys, 'the second process loaded the optimizing build of every unit: ${second.output}'
	assert lines.any(it.starts_with('cx-native: ran ')), second.output
	assert lines.filter(!it.starts_with('cx-')) == first.output.split_into_lines().filter(!it.starts_with('cx-'))
}

fn test_a_killed_background_build_leaves_no_library_a_later_process_loads() {
	if !later_in_tree() {
		return
	}
	home := later_home('kill')
	defer {
		os.rmdir_all(home) or {}
	}
	// a compiler that writes half a library where it was told, says so, and
	// hangs: the build is killed there
	fake := os.join_path(home, 'fakecc')
	mark := os.join_path(home, 'fakecc.pids')
	os.write_file(fake, '#!/bin/sh\nout=""\nwhile [ $# -gt 0 ]; do if [ "$1" = "-o" ]; then out="$2"; fi; shift; done\nprintf partial > "$out"\necho "$$ $PPID" >> ${os.quoted_path(mark)}\nexec sleep 300\n') or {
		panic(err)
	}
	os.chmod(fake, 0o755) or { panic(err) }
	first := later_run('HOME=${os.quoted_path(home)} CC=${os.quoted_path(fake)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert first.exit_code == 0, first.output
	tkeys := later_tcc_keys(first.output)
	assert tkeys.len >= 2, first.output
	for _ in 0 .. 600 {
		if os.exists(mark) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	pids := (os.read_file(mark) or { '' }).fields()
	assert pids.len == 2, 'the background build reached the compiler: ${pids}'
	// the compiler and the shell that runs the builds are killed mid-build
	os.execute('kill -9 ${pids[1]} ${pids[0]}')
	dir := os.join_path(home, '.cache', 'cx-native')
	for k in tkeys {
		assert !os.exists(os.join_path(dir, k[..2], '${k}.dylib')), 'no library of ${k} under the name a process loads: ${os.ls(dir) or {
			[]
		}}'
	}
	// a later process with the real compiler loads the tcc build, answers as
	// the first did, and its own background build makes the whole library
	later := later_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert later.exit_code == 0, later.output
	assert !later.output.contains('cx-native: build failed'), later.output
	assert later_tcc_keys(later.output) == tkeys, 'the later process ran the tcc builds (the cache\'s library, or built again in memory): ${later.output}'
	assert later.output.split_into_lines().filter(!it.starts_with('cx-')) == first.output.split_into_lines().filter(!it.starts_with('cx-'))
	for _ in 0 .. 1200 {
		if tkeys.all(os.exists(os.join_path(dir, it[..2], '${it}.dylib'))) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for k in tkeys {
		lib := os.join_path(dir, k[..2], '${k}.dylib')
		assert os.exists(lib), 'the later build made ${k}: ${os.ls(dir) or { [] }}'
		assert os.file_size(lib) > 1000, 'a whole library, not the killed half: ${os.file_size(lib)}'
	}
	third := later_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert later_keys(third.output, '.dylib') == tkeys && later_tcc_keys(third.output).len == 0, third.output
	assert third.output.split_into_lines().filter(!it.starts_with('cx-')) == first.output.split_into_lines().filter(!it.starts_with('cx-'))
}

fn test_cx_native_tcc_0_queues_no_background_build() {
	if !later_in_tree() {
		return
	}
	home := later_home('off')
	defer {
		os.rmdir_all(home) or {}
	}
	r := later_run('HOME=${os.quoted_path(home)} CX_NATIVE_TCC=0 CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: tcc built ') || it.starts_with('cx-native: cc later ')), r.output
	keys := later_keys(r.output, '.dylib')
	assert keys.len >= 2, r.output
	// the one background job such a process may queue is its batch's PACK
	// (cx-core-code#394, CX_NATIVE_PACK): cc built every unit in the process,
	// so the pack of those units is the cc tier's own, queued at its exit as
	// pack-<pk>.<pid>.cc.job for the same detached shell. It is not a unit
	// rebuilt by cc after tcc (no 'cc later' line, no <key>.<pid>.cc.job), so
	// the test waits for the shell to take and finish it, then reads the cache
	// (cx-core-code#444: read at once, it found the pack job not yet taken)
	queued := lines.filter(it.starts_with('cx-native: ') && it.contains(' later '))
	assert queued.all(it.starts_with('cx-native: pack later ')), 'only the pack is queued: ${queued}'
	jobs := os.join_path(home, '.cache', 'cx-native', 'jobs')
	for j in os.ls(jobs) or { []string{} } {
		assert j.starts_with('pack-'), 'no unit job is queued, only the pack: ${j}'
	}
	assert later_settled(home), 'the pack job ended'
	// every file under the cache, the units' shards included (cx-core-code#359)
	names := os.walk_ext(os.join_path(home, '.cache', 'cx-native'), '').map(os.file_name(it))
	assert !names.any(it.contains('.tcc.') || it.contains('.cc.')), 'the optimizing compiler built every unit in the process, as before: ${names}'
	for k in keys {
		assert '${k}.dylib' in names
	}
}
