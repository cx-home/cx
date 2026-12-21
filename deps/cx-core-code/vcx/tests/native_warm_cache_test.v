module main

import os
import time
import testenv

// native_warm_cache_test.v — cx-core-code#363: a program that ran before
// still built native libraries and loaded them fresh on its next runs
// (cx-platform-flow's real/flow_host.cx, three runs on one kept cache on
// box-2: files added under cx-native/ 94 / 13 / 8). Each fresh library is a
// dlopen whose code signature the kernel registers then (0.5-2.0 s on a busy
// box), so a warm run that still loads 3-6 fresh ones pays seconds.
// Two causes, measured by pc363-p1a (STREAMS/state/measure/pc363-p1a/):
//
// 1. A build the program's end overtook never landed. A unit the optimizing
//    compiler builds alone (no tcc beside cx) compiles on a background
//    thread — cc writes <key>.<pid>.dylib, that thread renames it — and the
//    exit drain counted tcc builds only, so the process ended with nothing
//    to wait for: the orphaned cc finished a <key>.<pid>.dylib nobody
//    renamed, its <key>.<pid>.c stayed, and the shape the build would have
//    kept (<shash>.seed) was never written. f--pkg-tree/1 was compiled by
//    20 flow host processes on every run and never landed.
// 2. A def turned native from a kept shape signs at its first call — on the
//    first call's argument kinds, not those of the hot call the earlier run
//    signed on — so its source, and its key, differed from the unit the
//    cache held (f--seq-append/2: a[1] uint64 in run 1's unit, an array in
//    run 2's), and the run built and loaded a library again.
//
// The bars: a program that ends right after its def turns native leaves the
// library under its own name, and no <key>.<pid>.* file; and a second run of
// a program on the same cache adds no file under cx-native/ (it builds
// nothing and loads nothing fresh).

// one def, hot past the tier's runs from a loop, and the program ends at once
const wc_short = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{one: [\$go 200]}'

// the same def's first call takes a sequence where its hot calls take an
// integer (f--seq-append/2's shape): a kept shape must not sign it there
const wc_kinds = '[?def sq (\$n \$m) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i \$i]]]] [init 0]]]
{zero: [\$sq 3 (1, 2)], one: [\$go 200]}'

fn wc_in_tree() bool {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no cc')
		return false
	}
	return true
}

fn wc_home(tag string) string {
	home := os.join_path(os.temp_dir(), 'cx_nwc_${tag}_${os.getpid()}')
	os.rmdir_all(home) or {}
	os.mkdir_all(home) or { panic(err) }
	return home
}

// wc_run runs PROG as a new process on HOME's cache; the optimizing compiler
// alone builds (CX_NATIVE_TCC=0: the cc path cause 1 is about), in the
// background as a default run does
fn wc_run(home string, prog string) string {
	return wc_run_env(home, prog, '')
}

fn wc_run_env(home string, prog string, env string) string {
	cx := testenv.cx_bin()
	r := os.execute('env -u XDG_CACHE_HOME -u CX_NATIVE -u CX_NATIVE_KEEP -u CX_NATIVE_EMIT HOME=${os.quoted_path(home)} CX_NATIVE_TCC=0 ${env} ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)} 2>&1')
	assert r.exit_code == 0, r.output
	return r.output
}

// wc_files: every file under the cache's cx-native/, relative, sorted
fn wc_files(home string) []string {
	root := os.join_path(home, '.cache', 'cx-native')
	if !os.exists(root) {
		return []string{}
	}
	mut out := os.walk_ext(root, '').map(it[root.len + 1..])
	out.sort()
	return out
}

// wc_pid_named: <key>.<pid>.<ext…> — a build's temporary name
fn wc_pid_named(f string) bool {
	parts := os.file_name(f).split('.')
	return parts.len >= 3 && parts[0].len == 16 && parts[1].len > 0
		&& parts[1].bytes().all(it.is_digit())
}

fn wc_lib_in_place(files []string) bool {
	ext := $if macos { '.dylib' } $else { '.so' }
	return files.any(os.file_name(it).len == 16 + ext.len && it.ends_with(ext))
}

// wc_settle waits (at most 15 s) until the cache holds a library under its
// own name and no file under a build's temporary name: a build the exit
// overtook lands from its compiler's own shell, after the process is gone
fn wc_settle(home string) ([]string, i64) {
	t0 := time.ticks()
	mut files := wc_files(home)
	for time.ticks() - t0 < 15000 {
		files = wc_files(home)
		if wc_lib_in_place(files) && !files.any(wc_pid_named(it)) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	return files, time.ticks() - t0
}

fn test_a_program_that_ends_after_its_first_native_call_leaves_the_library_in_place() {
	if !wc_in_tree() {
		return
	}
	home := wc_home('end')
	defer {
		os.rmdir_all(home) or {}
	}
	prog := os.join_path(home, 'p.cx')
	os.write_file(prog, wc_short) or { panic(err) }
	out := wc_run(home, prog)
	assert out.contains('{one: 136016700}'), out
	files, ms := wc_settle(home)
	println('native_warm_cache: ${ms} ms after the exit ${files}')
	assert wc_lib_in_place(files), 'no <key> library in the cache 15 s after the program ended: ${files}'
	assert !files.any(wc_pid_named(it)), 'a build left files under its temporary name: ${files}'
	// and the library is the one the next process loads: it builds nothing
	wc_run(home, prog)
	time.sleep(500 * time.millisecond)
	again := wc_files(home)
	assert again == files, 'the next run changed the cache: ${files} -> ${again}'
}

// the def turns hot at its last calls (the tier's 64 runs, 66 calls in all):
// the program ends right after the build thread is spawned. Before the exit
// held a build from its spawn, a thread that had not started by then left
// nothing at all — no source, no shape — and the next run built the unit
// (box-p under a parallel native set, core-seat86's p459e; on box-2 7 of 8
// such runs left nothing)
const wc_last = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{one: [\$go 66]}'

fn test_a_program_that_ends_as_its_def_turns_native_leaves_the_library_in_place() {
	if !wc_in_tree() {
		return
	}
	mut empty := 0
	mut runs := []string{}
	for k in 0 .. 5 {
		home := wc_home('last${k}')
		prog := os.join_path(home, 'p.cx')
		os.write_file(prog, wc_last) or { panic(err) }
		wc_run(home, prog)
		mut files := wc_files(home)
		if files.len == 0 {
			// nothing was started: no compiler is left to land anything
			time.sleep(1000 * time.millisecond)
			files = wc_files(home)
		}
		if files.len == 0 {
			empty++
		} else {
			files, _ = wc_settle(home)
		}
		runs << '${files}'
		os.rmdir_all(home) or {}
		assert files.len == 0 || (wc_lib_in_place(files) && !files.any(wc_pid_named(it))), 'run ${k}: ${files}'
	}
	println('native_warm_cache last: ${runs} (${empty} of 5 left nothing; bar 0)')
	assert empty == 0, '${empty} of 5 programs that ended as their def turned native left nothing in the cache: ${runs}'
}

// the program ends between the build's hold and its compiler's shell (a
// test pause of 300 ms there, CX_NATIVE_CC_START_PAUSE_MS): the exit holds
// the build until the shell is forked, so the library lands. Before, the hold
// was let go just before the shell's start, and such an exit left the shape
// and <key>.<pid>.c and no library (design-core363a 01:58 (b))
fn test_a_program_that_ends_before_the_compiler_starts_leaves_the_library_in_place() {
	if !wc_in_tree() {
		return
	}
	home := wc_home('gap')
	defer {
		os.rmdir_all(home) or {}
	}
	prog := os.join_path(home, 'p.cx')
	os.write_file(prog, wc_short) or { panic(err) }
	out := wc_run_env(home, prog, 'CX_NATIVE_CC_START_PAUSE_MS=300')
	assert out.contains('{one: 136016700}'), out
	files, ms := wc_settle(home)
	println('native_warm_cache gap: ${ms} ms after the exit ${files}')
	assert wc_lib_in_place(files), 'no <key> library 15 s after a program that ended before its compiler started: ${files}'
	assert !files.any(wc_pid_named(it)), 'files left under a temporary name: ${files}'
}

// the exit does not wait for the optimizing compiler (design-flow46a 23:44,
// cx-platform-flow#46: a flow host exits ~40 times a run, and an exit that
// waited on native work stalled 58 s): a program that ends with 20 builds
// in flight returns in under 1,000 ms
const wc_defs = 20

fn wc_many() string {
	mut s := []string{}
	for k in 1 .. wc_defs + 1 {
		s << '[?def f${k} (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i ${k}]]]]]'
	}
	mut calls := []string{}
	for k in 1 .. wc_defs + 1 {
		calls << '[\$f${k} \$i]'
	}
	s << '[?def go (\$m) [?reduce [\$range 1 \$m] [using [?fn (\$acc \$i) [+ \$acc ${calls.join(' ')}]]] [init 0]]]'
	s << '{one: [\$go 300]}'
	return s.join('\n')
}

fn test_a_program_that_ends_with_20_builds_in_flight_exits_at_once() {
	if !wc_in_tree() {
		return
	}
	home := wc_home('exit')
	defer {
		os.rmdir_all(home) or {}
	}
	prog := os.join_path(home, 'p.cx')
	os.write_file(prog, wc_many()) or { panic(err) }
	t0 := time.ticks()
	out := wc_run(home, prog)
	ms := time.ticks() - t0
	files, sms := wc_settle(home)
	println('native_warm_cache: 20 builds in flight, the process took ${ms} ms (bar 1,000); the cache settled ${sms} ms later with ${files.len} files')
	assert out.contains('{one: '), out
	assert ms < 1000, 'the program took ${ms} ms with ${wc_defs} builds in flight: its exit waited for them'
}

fn test_a_second_run_on_one_cache_adds_no_native_file() {
	if !wc_in_tree() {
		return
	}
	for name, src in {
		'short': wc_short
		'kinds': wc_kinds
	} {
		home := wc_home(name)
		prog := os.join_path(home, 'p.cx')
		os.write_file(prog, src) or { panic(err) }
		o1 := wc_run(home, prog)
		run1, _ := wc_settle(home)
		o2 := wc_run(home, prog)
		run2, _ := wc_settle(home)
		added := run2.filter(it !in run1)
		println('native_warm_cache ${name}: run 1 ${run1}; run 2 added ${added} (bar 0)')
		os.rmdir_all(home) or {}
		assert o1 == o2, '${name}: the two runs answered differently:\n${o1}\n${o2}'
		assert added.len == 0, '${name}: run 2 on the same cache added ${added.len} file(s) under cx-native/: ${added} (run 1 left ${run1})'
	}
}
