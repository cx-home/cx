module main

import os
import time
import testenv

// native_tcc_sign_box_test.v — cx-private#2088, the bar's "at most 2 codesign
// children at a time across all cx processes" on the box, not per cache:
// a parallel test selection runs each test's cx processes under a HOME of
// its own (the test's isolation), so slots kept under HOME's cache
// (~/.cache/cx-native/locks, 9f449079) are 2 per HOME — 8 HOMEs built 16
// signatures at once. And `cx build` signs every program it writes
// (`codesign --remove-signature`, then `codesign --force --sign -`) outside
// any slot. Both are codesign children of cx processes on the same box.
//
// A `codesign` first on PATH stands in for the system's (as in
// native_tcc_sign_bound_test): it counts the copies of itself alive at its
// start, holds 0.3 s so that copies started together overlap, then runs
// /usr/bin/codesign one at a time under its own lock.

const box_homes = 8
const box_procs_per_home = 2
const box_builds = 8

const box_fake_codesign = '#!/bin/sh
d="\$CX_SIGN_PROBE"
: > "\$d/live/\$\$"
n=\$(ls "\$d/live" | wc -l | tr -d " ")
echo "\$n \$*" >> "\$d/calls"
sleep 0.3
/usr/bin/perl -e \'use Fcntl ":flock"; open(my \$f, ">>", shift) or die; flock(\$f, LOCK_EX) or die; exit(system(@ARGV) >> 8)\' "\$d/real.lock" /usr/bin/codesign "\$@"
rc=\$?
rm -f "\$d/live/\$\$"
exit \$rc
'

fn box_program(k int) string {
	return '[?def f (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i ${k}]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$f \$i]]]] [init 0]]]
[\$go 200]'
}

fn box_answer(k int) i64 {
	mut s := i64(0)
	for i in 1 .. 201 {
		s += i64(i) * i64(i + 1) / 2
	}
	return s * i64(k)
}

fn box_on_macos() bool {
	if os.user_os() != 'macos' {
		println('skip: codesign runs on macOS only')
		return false
	}
	return true
}

fn box_tcc_in_tree() bool {
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	if !os.exists(os.join_path(d, 'tcc.exe')) || !os.exists(os.join_path(d, 'lib', 'libtcc1.a')) {
		println('skip: no tcc beside the pinned v (${d})')
		return false
	}
	return true
}

struct BoxRun {
	root  string
	probe string
	fbin  string
}

fn box_setup(tag string) BoxRun {
	root := os.join_path(os.temp_dir(), 'cx_nbox_${tag}_${os.getpid()}')
	probe := os.join_path(root, 'probe')
	fbin := os.join_path(root, 'bin')
	for d in [os.join_path(probe, 'live'), fbin, os.join_path(root, 'out')] {
		os.mkdir_all(d) or { panic(err) }
	}
	os.write_file(os.join_path(fbin, 'codesign'), box_fake_codesign) or { panic(err) }
	os.chmod(os.join_path(fbin, 'codesign'), 0o755) or { panic(err) }
	return BoxRun{root, probe, fbin}
}

// box_go runs the shell lines of SH at once and answers the codesign calls
// the stand-in saw and the most copies of it alive at once
fn box_go(r BoxRun, sh []string) ([]string, int) {
	script := os.join_path(r.root, 'run.sh')
	os.write_file(script, sh.join('\n') + '\nwait\n') or { panic(err) }
	t0 := time.now()
	mut p := os.new_process('/bin/sh')
	p.set_args([script])
	p.run()
	for p.is_alive() {
		time.sleep(100 * time.millisecond)
		assert time.since(t0).seconds() < 600, 'the processes ran past 10 minutes'
	}
	p.wait()
	p.close()
	calls := (os.read_file(os.join_path(r.probe, 'calls')) or { '' }).split_into_lines()
	mut peak := 0
	for c in calls {
		n := c.all_before(' ').int()
		if n > peak {
			peak = n
		}
	}
	return calls, peak
}

fn test_16_tcc_builds_under_8_homes_keep_codesign_at_2_on_the_box() {
	if !box_on_macos() || !box_tcc_in_tree() {
		return
	}
	r := box_setup('homes')
	defer {
		os.rmdir_all(r.root) or {}
	}
	cx := testenv.cx_bin()
	mut sh := []string{}
	sh << 'export CX_SIGN_PROBE=${os.quoted_path(r.probe)} PATH=${os.quoted_path(r.fbin)}:"\$PATH" CX_NATIVE=sync CX_NATIVE_TRACE=1'
	sh << 'unset CX_NATIVE_TCC XDG_CACHE_HOME'
	n := box_homes * box_procs_per_home
	for i in 0 .. n {
		home := os.join_path(r.root, 'home${i / box_procs_per_home}')
		os.mkdir_all(home) or { panic(err) }
		pf := os.join_path(r.root, 'p${i}.cx')
		os.write_file(pf, box_program(2000 + i)) or { panic(err) }
		sh << 'HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} ${os.quoted_path(pf)} > ${os.quoted_path(os.join_path(r.root,
			'out', '${i}.out'))} 2>&1 &'
	}
	calls, peak := box_go(r, sh)
	mut built := 0
	for i in 0 .. n {
		o := os.read_file(os.join_path(r.root, 'out', '${i}.out')) or { panic(err) }
		lines := o.split_into_lines()
		assert lines.filter(!it.starts_with('cx-')).join('\n') == box_answer(2000 + i).str(), 'process ${i} answered ${o}'
		built += lines.filter(it.starts_with('cx-native: tcc built ')).len
	}
	println('native_tcc_sign_box homes: ${n} processes in ${box_homes} HOMEs, ${calls.len} codesign calls, peak ${peak} at once, ${built} tcc builds')
	assert built >= n, 'every process built its unit with tcc: ${built} of ${n}'
	assert peak <= 2, 'at most 2 codesign children at a time across the processes of ${box_homes} HOMEs: ${peak} (calls ${calls})'
}

fn test_8_parallel_cx_builds_keep_codesign_at_2_on_the_box() {
	if !box_on_macos() {
		return
	}
	r := box_setup('build')
	defer {
		os.rmdir_all(r.root) or {}
	}
	cx := testenv.cx_bin()
	mut sh := []string{}
	sh << 'export CX_SIGN_PROBE=${os.quoted_path(r.probe)} PATH=${os.quoted_path(r.fbin)}:"\$PATH" CX_NATIVE_TCC=0'
	for i in 0 .. box_builds {
		home := os.join_path(r.root, 'home${i}')
		os.mkdir_all(home) or { panic(err) }
		pf := os.join_path(r.root, 'b${i}.cx')
		os.write_file(pf, '[+ ${100 + i} 0]') or { panic(err) }
		sh << 'HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build ${os.quoted_path(pf)} -o ${os.quoted_path(os.join_path(r.root,
			'out', 'b${i}'))} > ${os.quoted_path(os.join_path(r.root, 'out', 'b${i}.log'))} 2>&1 &'
	}
	calls, peak := box_go(r, sh)
	for i in 0 .. box_builds {
		exe := os.join_path(r.root, 'out', 'b${i}')
		assert os.exists(exe), 'build ${i}: ${os.read_file(exe + '.log') or { '' }}'
		res := os.execute(os.quoted_path(exe))
		assert res.exit_code == 0 && res.output.trim_space() == '${100 + i}', 'the signed program ${i} runs: ${res.output}'
	}
	println('native_tcc_sign_box build: ${box_builds} cx build at once, ${calls.len} codesign calls, peak ${peak} at once')
	assert calls.len >= box_builds, 'cx build ran codesign through PATH: ${calls}'
	assert peak <= 2, 'at most 2 codesign children at a time across ${box_builds} cx build processes: ${peak} (calls ${calls})'
}
