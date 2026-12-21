module main

import os
import testenv

// native_main_stack_test.v — cx-core-code#268 (the native executable's
// start-up at parity with the Go twin): a `cx build` executable asks for its
// evaluation stack at exec — LC_MAIN's stacksize is code.cx_eval_stack_bytes
// (256 MiB, gap-264) — and runs its program on its main thread, instead of
// starting a thread with that stack and waiting for it (box-p, x21: an empty C
// program 0.85 ms, the same with one 256 MiB-stack thread 0.90 ms; the floor's
// start-up 1.37 ms against the Go twin's 1.30). The depth gap-264 bought stays:
// a non-tail recursion 10000 deep (code.md §7.7: the cx command admits at least 10,000 nested calls; cx-dev's debug frames stop near 14,700) answers, and one past the stack refuses
// with CXER0272, not a crash — the guard sizes the main thread's stack from
// what was reserved, not from the 8 MiB rlimit. Mach-O only.

fn main_stack_kit() bool {
	$if !macos {
		println('skip: LC_MAIN stacksize is Mach-O only')
		return false
	}
	kit := os.getenv_opt('CX_NATIVE_KIT') or {
		os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	}
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// lc_main_stacksize answers LC_MAIN's stacksize in EXE (`otool -l`), 0 when none
fn lc_main_stacksize(exe string) u64 {
	r := os.execute('otool -l ${os.quoted_path(exe)}')
	assert r.exit_code == 0, 'otool -l ${exe}: ${r.output}'
	lines := r.output.split_into_lines()
	for i, line in lines {
		if line.trim_space() != 'cmd LC_MAIN' {
			continue
		}
		for j in i + 1 .. lines.len {
			t := lines[j].trim_space()
			if t.starts_with('stacksize ') {
				return t.all_after('stacksize ').trim_space().u64()
			}
			if t.starts_with('Load command') {
				break
			}
		}
	}
	return 0
}

fn test_cx_build_executable_runs_on_its_main_thread_with_the_eval_stack() {
	if !main_stack_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-main-stack-${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'h')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	home := os.join_path(dir, 'h')
	os.write_file(os.join_path(dir, 'deep.cx'), '[?def d (\$n) [?if [= \$n 0] [then 0] [else [+ 1 [\$d [- \$n 1]]]]]]\n[\$d 10000]\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'past.cx'), '[?def d (\$n) [?if [= \$n 0] [then 0] [else [+ 1 [\$d [- \$n 1]]]]]]\n[\$d 100000000]\n') or {
		panic(err)
	}
	for native in [false, true] {
		flag := if native { ' --native' } else { '' }
		// --native trains on a run of the program and refuses one that errs:
		// the run past the stack is built interpreted only
		progs := if native { ['deep'] } else { ['deep', 'past'] }
		for prog in progs {
			out := '${prog}${if native { '_n' } else { '_i' }}'
			b :=
				os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build${flag} ${prog}.cx -o ${out}')
			assert b.exit_code == 0, 'cx build${flag} ${prog}.cx: ${b.output}'
			exe := os.join_path(dir, out)
			assert lc_main_stacksize(exe) == u64(256 * 1024 * 1024), '${out}: LC_MAIN stacksize ${lc_main_stacksize(exe)}, want 268435456 (the eval stack asked for at exec, no thread started for it)'
			r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ./${out}')
			if prog == 'deep' {
				assert r.exit_code == 0 && r.output.trim_space() == '10000', '${out}: a 10000-deep non-tail recursion answers: ${r.exit_code} ${r.output.limit(400)}'
			} else {
				assert r.output.contains('CXER0272'), '${out}: a recursion past the stack refuses with CXER0272 (E_STACK_EXHAUSTED), not a crash: ${r.exit_code} ${r.output.limit(400)}'
			}
		}
	}
}
