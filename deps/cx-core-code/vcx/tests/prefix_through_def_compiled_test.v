module main

import os
import time
import testenv

// prefix_through_def_compiled_test.v — cx-private#2049 (conformance
// program-gap-326 under `cx build --native`), RULED STREAM-1 (cx-private#1860):
// a prefix consumer — `$first`, `[?take N …]` — reads a [?for] only as far as
// it needs, through a [?def] (or a bound lambda) that answers the [?for] in
// tail position. The walker does (prefix_eval); a def the compiled tree runs
// called the source def whole, so `[$first [$upto 3]]` inside a compiled def
// walked the whole range — here 10^12 items, a run that never ends, where the
// walker answers 3 at once. The source is finite: the bound is the only thing
// that makes it answer.
//
// The check is on termination, not on a time ratio: each run gets a watchdog
// far above any bounded read (ptd_watchdog) and is failed when it is still
// running then. The program runs under cx with the native tier on and off,
// and as its `cx build --native` executable when a link kit is present.

const ptd_prog = '[?def upto (\$lo) [?for [in \$x [\$range \$lo [* \$lo 1000000000000]]] [yield \$x]]]
[?def f1 (\$lo) [\$first [\$upto \$lo]]]
[?def f2 (\$lo) [?take 2 [\$upto \$lo]]]
[?def f3 (\$lo) [?let [= \$u [?fn (\$a) [?for [in \$x [\$range \$a [* \$a 1000000000000]]] [yield \$x]]]] [\$first [\$u \$lo]]]]
[?def f4 (\$lo) [+ 1 [\$first [\$upto \$lo]]]]
([\$f1 3], [\$f2 3], [\$f3 3], [\$f4 3])
'

const ptd_want = '(3, (3, 4), 3, 4)'

const ptd_watchdog = 120 * time.second

// ptd_run runs `cmd` with `args` and the environment `env`, killing it when it
// is still running after ptd_watchdog; answers (finished, exit code, stdout)
fn ptd_run(cmd string, args []string, env map[string]string) (bool, int, string) {
	mut p := os.new_process(cmd)
	p.set_args(args)
	p.set_environment(env)
	p.set_redirect_stdio()
	// its own process group: a kill reaches a training run cx build started
	p.use_pgroup = true
	p.run()
	start := time.now()
	for p.is_alive() {
		if time.since(start) > ptd_watchdog {
			p.signal_pgkill()
			p.wait()
			p.close()
			return false, -1, ''
		}
		time.sleep(100 * time.millisecond)
	}
	out := p.stdout_slurp()
	p.close()
	return true, p.code, out.trim_space()
}

fn ptd_dir(label string) (string, string) {
	dir := os.join_path(os.temp_dir(), 'cx-2049-prefix-def-${label}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'home')) or { panic(err) }
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, ptd_prog) or { panic(err) }
	return dir, prog
}

fn ptd_cx(label string, native string) {
	dir, prog := ptd_dir(label)
	defer {
		os.rmdir_all(dir) or {}
	}
	done, code, out := ptd_run(testenv.cx_bin(), [prog], {
		'HOME':      os.join_path(dir, 'home')
		'PATH':      '/usr/bin:/bin'
		'CX_NATIVE': native
	})
	assert done, '${label}: cx was still running after ${ptd_watchdog}: a prefix read through a def call walked the whole source'
	assert code == 0 && out == ptd_want, '${label}: cx answered ${out} (exit ${code})'
}

fn test_cx_reads_the_prefix_through_a_def_call_with_the_native_tier_on() {
	ptd_cx('native-on', '1')
}

fn test_cx_reads_the_prefix_through_a_def_call_with_the_native_tier_off() {
	ptd_cx('native-off', '0')
}

fn test_the_built_executable_reads_the_prefix_through_a_def_call() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	dir, prog := ptd_dir('built')
	defer {
		os.rmdir_all(dir) or {}
	}
	home := os.join_path(dir, 'home')
	out := os.join_path(dir, 'p')
	// the training run is a run of the program: it gets the same watchdog
	bdone, bcode, bout := ptd_run(cx, ['build', '--native', prog, '-o', out], {
		'HOME': home
		'PATH': '/usr/bin:/bin'
	})
	assert bdone, 'cx build --native was still running after ${ptd_watchdog} (its training run walked the whole source)'
	assert bcode == 0, 'cx build --native failed: ${bout}'
	done, code, got := ptd_run(out, []string{}, {
		'HOME': home
	})
	assert done, 'the built executable was still running after ${ptd_watchdog}'
	assert code == 0 && got == ptd_want, 'built ${got} (exit ${code}) vs cx ${ptd_want}'
}

// cx-private#2049, conformance program-gap-326 on the merged head (box-p-n3corp2049,
// 23d574acf): the source is a collection the program holds, passed to the def
// (or the bound lambda). The walker reads it as a prefix (prefix_eval's bounded
// [?for]), but in the built executable that bounded [?for] ran natively, and
// its free collection was converted whole first — 3,000,000 items for one
// item read (gap-326's timing rows false). The trace names each conversion of
// a free collection with its item count; none of the 2,000,000 is converted.
const ptd_coll_prog = '[?def over (\$xs) [?for [in \$x \$xs] [yield \$x]]]
[?let [= \$big [?to-array [\$range 1 2000000]]]
      [= \$lam [?fn (\$ys) [?for [in \$y \$ys] [yield \$y]]]]
  ([\$first [\$over \$big]], [?take 2 [\$over \$big]], [\$first [\$lam \$big]])]
'

fn test_the_built_executable_reads_the_prefix_of_a_held_collection_through_a_def_call() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-2049-prefix-coll-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'home')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, ptd_coll_prog) or { panic(err) }
	home := os.join_path(dir, 'home')
	wdone, wcode, want := ptd_run(cx, [prog], {
		'HOME':      home
		'PATH':      '/usr/bin:/bin'
		'CX_NATIVE': '0'
	})
	assert wdone && wcode == 0 && want == '(1, (1, 2), 1)', 'the walker answered ${want} (exit ${wcode})'
	out := os.join_path(dir, 'p')
	bdone, bcode, bout := ptd_run(cx, ['build', '--native', prog, '-o', out], {
		'HOME': home
		'PATH': '/usr/bin:/bin'
	})
	assert bdone && bcode == 0, 'cx build --native failed: ${bout}'
	r := os.execute('HOME=${os.quoted_path(home)} CX_NATIVE_TRACE=1 ${os.quoted_path(out)}')
	assert r.exit_code == 0, r.output
	got := r.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
	assert got == want, 'built ${got} vs the walker ${want}'
	whole := r.output.split_into_lines().filter(it.starts_with('cx-native: free cache') && it.contains('2000000'))
	assert whole.len == 0, 'the built executable converted the 2,000,000-item collection for a prefix read: ${whole}'
}
