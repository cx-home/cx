module main

import os
import time
import testenv

// native_tcc_sign_bound_test.v — cx-private#2088: the run-time native tier's
// tcc build signs every library it writes (V's tcc.exe runs
// `codesign -f -s - FILE` through system() on macOS), and under a parallel
// test selection 60 processes built at once: 60 codesign children sat on
// syspolicyd / amfid together and process exec on the whole box stalled for
// minutes (box-2 11-25 12:40, box-p 09:19). The bar: at most 2 codesign
// children at a time across every cx process on the box, a unit the cache
// already holds signed is never signed again (one unit = one library, the
// pid in no cache name), and the box keeps exec'ing while the builds run.
//
// 32 processes start at once (the issue's count): 24 run a program each with
// its own hot def (24 units), 8 run one same program (one unit raced by 8).
// A `codesign` first on PATH stands in for the system's: it counts the
// copies of itself alive at its start, holds 0.3 s so that copies started
// together overlap, then signs with /usr/bin/codesign — one real signature
// at a time under its own lock, so this test never storms the box itself,
// red or green.

const sign_procs_distinct = 24
const sign_procs_same = 8

fn sign_program(k int) string {
	return '[?def f (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i ${k}]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$f \$i]]]] [init 0]]]
[\$go 200]'
}

// sign_answer: [\$go 200] = k * sum_{i=1}^{200} i(i+1)/2
fn sign_answer(k int) i64 {
	mut s := i64(0)
	for i in 1 .. 201 {
		s += i64(i) * i64(i + 1) / 2
	}
	return s * i64(k)
}

const fake_codesign = '#!/bin/sh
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

// sign_tcc_mem: the pinned v's tcc carries libtcc, so cx builds units in
// memory and signs nothing (cx-private#2088)
fn sign_tcc_mem() bool {
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	return os.exists(os.join_path(d, 'lib', 'libtcc.a')) && os.exists(os.join_path(d, 'include', 'libtcc.h'))
}

fn sign_tcc_in_tree() bool {
	if os.user_os() != 'macos' {
		println('skip: tcc signs its libraries on macOS only')
		return false
	}
	d := os.join_path(testenv.front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	if !os.exists(os.join_path(d, 'tcc.exe')) || !os.exists(os.join_path(d, 'lib', 'libtcc1.a')) {
		println('skip: no tcc beside the pinned v (${d})')
		return false
	}
	return true
}

fn test_32_parallel_tcc_builds_keep_codesign_at_2_and_sign_each_unit_once() {
	if !sign_tcc_in_tree() {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_nsign_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	home := os.join_path(root, 'home')
	probe := os.join_path(root, 'probe')
	fbin := os.join_path(root, 'bin')
	outs := os.join_path(root, 'out')
	for d in [home, os.join_path(probe, 'live'), fbin, outs] {
		os.mkdir_all(d) or { panic(err) }
	}
	os.write_file(os.join_path(fbin, 'codesign'), fake_codesign) or { panic(err) }
	os.chmod(os.join_path(fbin, 'codesign'), 0o755) or { panic(err) }
	cx := testenv.cx_bin()
	mut ks := []int{}
	for i in 0 .. sign_procs_distinct {
		ks << 1000 + i
	}
	for _ in 0 .. sign_procs_same {
		ks << 999
	}
	mut sh := []string{}
	sh << 'export HOME=${os.quoted_path(home)} CX_SIGN_PROBE=${os.quoted_path(probe)} PATH=${os.quoted_path(fbin)}:"\$PATH" CX_NATIVE=sync CX_NATIVE_TRACE=1'
	sh << 'unset CX_NATIVE_TCC'
	for i, k in ks {
		pf := os.join_path(root, 'p${i}.cx')
		os.write_file(pf, sign_program(k)) or { panic(err) }
		sh << '${os.quoted_path(cx)} ${os.quoted_path(pf)} > ${os.quoted_path(os.join_path(outs,
			'${i}.out'))} 2>&1 &'
	}
	sh << 'wait'
	script := os.join_path(root, 'run.sh')
	os.write_file(script, sh.join('\n') + '\n') or { panic(err) }
	// the box keeps exec'ing while the 32 build: a sampler runs /usr/bin/true
	// every 100 ms in this process and keeps the slowest exec
	mut runner := os.new_process('/bin/sh')
	runner.set_args([script])
	runner.run()
	mut worst := i64(0)
	mut samples := 0
	t0 := time.now()
	for runner.is_alive() {
		s := time.now()
		os.execute('/usr/bin/true')
		w := time.since(s).milliseconds()
		if w > worst {
			worst = w
		}
		samples++
		time.sleep(100 * time.millisecond)
		assert time.since(t0).seconds() < 600, 'the 32 builds ran past 10 minutes'
	}
	runner.wait()
	runner.close()
	wall := time.since(t0).milliseconds()
	calls := (os.read_file(os.join_path(probe, 'calls')) or { '' }).split_into_lines()
	mut peak := 0
	for c in calls {
		n := c.all_before(' ').int()
		if n > peak {
			peak = n
		}
	}
	mut built := 0
	for i, k in ks {
		o := os.read_file(os.join_path(outs, '${i}.out')) or { panic(err) }
		lines := o.split_into_lines()
		assert lines.filter(!it.starts_with('cx-')).join('\n') == sign_answer(k).str(), 'process ${i} (k ${k}) answered ${o}'
		assert lines.any(it.starts_with('cx-native: ran ')), 'process ${i} ran native: ${o}'
		assert !lines.any(it.contains('tcc failed') || it.contains('does not load')), 'process ${i}: ${o}'
		built += lines.filter(it.starts_with('cx-native: tcc built ')).len
	}
	cache := os.join_path(home, '.cache', 'cx-native')
	tlibs := os.walk_ext(cache, '').map(os.file_name(it)).filter(it.ends_with('.tcc.dylib'))
	println('native_tcc_sign_bound: ${ks.len} processes, ${calls.len} codesign calls, peak ${peak} at once, ${built} tcc builds, ${tlibs.len} units cached, slowest exec ${worst} ms of ${samples}, wall ${wall} ms')
	assert peak <= 2, 'at most 2 codesign children at a time across the 32 processes: ${peak} (calls ${calls})'
	if sign_tcc_mem() {
		// libtcc in cx (cx-private#2088): the units are built in memory in
		// each process, with no library and no signature at all
		assert calls.len == 0 && tlibs.len == 0, 'nothing signed, no tcc library: ${calls.len} signatures, ${tlibs}'
		assert built >= ks.len, 'every process built its unit in memory: ${built} of ${ks.len}'
	} else {
		assert calls.len > 0, 'the tcc tier ran codesign through PATH: no call recorded'
		assert tlibs.len == sign_procs_distinct + 1, 'one tcc library per unit, no pid in its name: ${tlibs}'
		assert built == tlibs.len && calls.len == tlibs.len, 'each unit built and signed once: ${built} builds, ${calls.len} signatures, ${tlibs.len} units'
	}
	assert worst < 1000, 'a process exec on the box answered within 1 s while the 32 built: slowest ${worst} ms'
}
