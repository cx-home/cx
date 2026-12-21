module code

import os
import time

// native_cc_later_drain_test.v — cx-private#2088's own steps (tcc-2088/cost-r5
// 18d48461, box-2, 11-27 20:45): native_tcc_exit_drain_test's round 2 left
// ['91fcd25c2f502455.49756.cc.c'] in the cache of a program that had ended,
// with no .cc.job beside it. With libtcc in cx a unit is built in memory in
// ~5 ms and queues its optimizing build (native_cc_later) at once, often on a
// build thread; the queue writes the source, then the job, and the exit drain
// (cx-private#2089) did not count it, so a program that ended between the two
// writes left the source and no job that would remove it. The bar (2089's): a
// program that has ended leaves no <key>.<pid>.* file in the cache.

fn cc_later_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cx_cclater_${name}_${os.getpid()}')
	os.mkdir_all(d) or { panic(err) }
	return d
}

// the source in the cache, the job in its jobs directory (cx-core-code#359)
fn cc_later_left(dir string) []string {
	mut names := os.ls(dir) or { []string{} }
	names << os.ls(os.join_path(dir, 'jobs')) or { []string{} }
	return names.filter(it.contains('.${os.getpid()}.'))
}

// the shell that sources jobs is not started here: its jobs stay to be read
// (the queue starts it only while this flag is off; no queue runs yet)
fn cc_later_no_shell() {
	g_native_ccq_on = true
}

fn test_a_program_that_ends_while_a_queue_is_between_its_writes_waits_for_the_whole_job() {
	cc_later_no_shell()
	dir := cc_later_dir('drain')
	defer {
		os.rmdir_all(dir) or {}
		g_native_cc_later_pause_ms = 0
		C.atomic_store_u64(voidptr(&g_native_exiting), 0)
	}
	lib := os.join_path(dir, 'aaaa000000000001.dylib')
	g_native_cc_later_pause_ms = 300
	th := spawn native_cc_later(dir, 'aaaa000000000001', 'int f(void){return 1;}', lib, '.dylib')
	// the queue has written the source and pauses; the program ends: the
	// exit drain runs as atexit runs it
	time.sleep(80 * time.millisecond)
	native_drain_exit()
	left := cc_later_left(dir)
	th.wait()
	// what the drain left is what an ended process leaves: a source alone is
	// litter (no job will remove it); a whole job is the cc shell's to run
	assert !(left.any(it.ends_with('.cc.c')) && !left.any(it.ends_with('.cc.job'))), 'the exit drain returned with the source written and no job: ${left}'
}

fn test_a_program_that_has_ended_queues_nothing() {
	cc_later_no_shell()
	dir := cc_later_dir('ended')
	defer {
		os.rmdir_all(dir) or {}
		C.atomic_store_u64(voidptr(&g_native_exiting), 0)
	}
	C.atomic_store_u64(voidptr(&g_native_exiting), 1)
	native_cc_later(dir, 'aaaa000000000002', 'int f(void){return 2;}', os.join_path(dir,
		'aaaa000000000002.dylib'), '.dylib')
	assert cc_later_left(dir).len == 0, 'an ended program queued: ${cc_later_left(dir)}'
}

fn test_a_queue_whose_job_cannot_be_written_removes_its_source() {
	cc_later_no_shell()
	dir := cc_later_dir('noplace')
	defer {
		os.rmdir_all(dir) or {}
	}
	// a directory where the job is written aside: its write fails (a
	// directory at the job's own path would not do: os.rename moves into it)
	os.mkdir_all(os.join_path(dir, 'jobs', 'aaaa000000000003.${os.getpid()}.cc.jtmp', 'x')) or {
		panic(err)
	}
	native_cc_later(dir, 'aaaa000000000003', 'int f(void){return 3;}', os.join_path(dir,
		'aaaa000000000003.dylib'), '.dylib')
	left := cc_later_left(dir).filter(!it.ends_with('.cc.jtmp'))
	assert left.len == 0, 'a job that could not be written left ${left}'
}
