module main

import os
import time
import testenv

// native_cc_shell_fds_test.v — cx-core-code#359: the run-time tier's
// optimizing builds run in one detached shell per process (native_cc_shell),
// which outlives the builds' process and ends only once that process is gone.
// Started with system(), it inherited every descriptor the process held at
// that moment, so a pipe the process was reading — a child's output, made
// on another thread just then — never reached its end while the shell lived:
// the flow host's AUTOMATION driver sat at 0% CPU in read() with its own cc
// shell the pipe's only other holder (box-p, 12-06, a padded native cache).
//
// The test gives cx a descriptor it never closes (9, the write end of a pipe
// the test reads to its end) and a compiler that hangs, so the shell is
// still running when cx has ended: the reader sees the end of the pipe when
// cx ends — not when the shell does (30 s later, or never).

const fds_program = '[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$sq \$i]]]] [init 0]]]
{go: [\$go 200]}'

fn fds_in_tree() bool {
	// testenv.tcc_kit_dir: the tcc build queues the optimizing build that
	// starts the shell (cx-core-code#338)
	if testenv.tcc_kit_dir() == '' {
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_the_optimizing_build_shell_holds_no_descriptor_of_the_process() {
	if !fds_in_tree() {
		return
	}
	home := os.join_path(os.temp_dir(), 'cx_nccfds_${os.getpid()}')
	os.rmdir_all(home) or {}
	os.mkdir_all(home) or { panic(err) }
	mark := os.join_path(home, 'fakecc.pids')
	defer {
		// the hung compilers and the shells that wait on them
		for l in (os.read_file(mark) or { '' }).split_into_lines() {
			if l.trim_space() != '' {
				os.execute('kill -9 ${l}')
			}
		}
		os.rmdir_all(home) or {}
	}
	fake := os.join_path(home, 'fakecc')
	os.write_file(fake, '#!/bin/sh\necho "$$ $PPID" >> ${os.quoted_path(mark)}\nexec sleep 30\n') or {
		panic(err)
	}
	os.chmod(fake, 0o755) or { panic(err) }
	cx := testenv.cx_bin()
	out := os.join_path(home, 'run.out')
	t0 := time.ticks()
	r := os.execute('( env HOME=${os.quoted_path(home)} CC=${os.quoted_path(fake)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(fds_program)} 9>&1 > ${os.quoted_path(out)} 2>&1 ) | cat > /dev/null')
	ms := time.ticks() - t0
	assert r.exit_code == 0, r.output
	got := os.read_file(out) or { '' }
	assert got.contains('{go: '), got
	assert got.contains('cx-native: cc later '), 'no optimizing build was queued (the shell never started): ${got}'
	// the compiler reached: the shell is running while the reader waits
	for _ in 0 .. 100 {
		if os.exists(mark) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert os.exists(mark), 'the background build never reached the compiler: ${got}'
	println('native_cc_shell_fds: the pipe ended ${ms} ms after cx started (the shell lives 30 s)')
	assert ms < 15000, 'the reader of a pipe cx held waited ${ms} ms: the optimizing build shell kept the pipe open\n${got}'
}
