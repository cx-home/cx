module main

import os
import time
import testenv

// native_tier_resident_cost_test.v — https://github.com/cx-home/cx-core-code/issues/386
// The native tier's resident cost in a short program: a connector a-std walk
// peaked ~12 MB over the same run with CX_NATIVE=0 (80.9 vs 68.5 MB on
// cx-fix10, cx's own RSS) at every GC pacing point. The vmmap split on core
// C1 + C2 + P7 (pcore368-w2, issuecomment-7525903320) named the parts of the
// +6.4 MB left there: the tier's live state in the collected heap (+3.5 MB with
// its headroom), one dylib image per loaded unit (42 images: __TEXT +1.3,
// __LINKEDIT +0.65, __DATA_CONST +0.67 dirty = +2.6 MB) and the compile
// thread's stack (+0.2 MB). Each part has its own issue; this test is the
// peak bound of the same shape: one program whose 40 defs each turn native
// (40 unit images from a warm cache, no C compiler child in the measured
// runs), read default against CX_NATIVE=0, the least of 5 interleaved runs a
// arm. Default may sit at most 8 MB over the walker: the bound guards the
// +12 MB class the issue measured. Reads on box-2 12-08 (warm, 40 images):
// core main e5ac978460 default 31.4 MB / walker 29.9 MB; C1 + C2 + P7
// (cx-p7q) default 26.7 / walker 21.3 MB.

const ntrc_defs = 40

fn ntrc_program() string {
	mut s := []string{}
	for i in 1 .. ntrc_defs + 1 {
		// no [*]: tcc's in-memory build has no __builtin_mul_overflow, so a
		// product's unit goes to cc — a child whose peak /usr/bin/time -l
		// would count as the run's
		s << '[?def f${i} (\$x) [+ [- \$x ${i}] [\$idiv \$x ${i + 1}]]]'
	}
	s << '[?let [= \$n 200000]'
	for i in 1 .. ntrc_defs + 1 {
		s << '  [= \$s${i} [\$sum [?for [in \$x [\$range 0 \$n]] [yield [\$f${i} \$x]]]]]'
	}
	s << '  [+ \$s1 \$s${ntrc_defs}]]'
	return s.join('\n') + '\n'
}

fn ntrc_run(cx string, dir string, env string) (f64, string) {
	prog := os.join_path(dir, 'many.cx')
	err := os.join_path(dir, 'time.err')
	cache := os.join_path(dir, 'cache')
	r := os.execute("perl -e 'alarm 300; exec @ARGV' sh -c ${os.quoted_path('env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(cache)} ${env} /usr/bin/time -l ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 2>${os.quoted_path(err)}')}")
	t := os.read_file(err) or { '' }
	if r.exit_code != 0 {
		return -1, '${r.output}\n${t}'
	}
	for l in t.split_into_lines() {
		if l.contains('maximum resident set size') {
			return l.trim_space().all_before(' ').f64() / 1048576.0, r.output.trim_space()
		}
	}
	return -1, t
}

// ntrc_idle waits (at most 60 s) for the background shell's jobs: the unit
// builds and the pack a run's exit queued (native_pack_images_test.v's
// npi_idle)
fn ntrc_idle(dir string) {
	jobs := os.join_path(dir, 'cache', 'cx-native', 'jobs')
	for _ in 0 .. 600 {
		if (os.ls(jobs) or { []string{} }).filter(it.ends_with('.job')).len == 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	// the shell runs a job before it removes the job's file
	time.sleep(500 * time.millisecond)
}

fn test_default_mode_peak_within_8_mb_of_the_walker_with_40_unit_images() {
	if os.user_os() != 'macos' {
		return // /usr/bin/time -l is macOS's
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-ntrc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'many.cx'), ntrc_program()) or { panic(err) }
	// warm the cache: a CX_NATIVE=sync run builds every def's unit on its
	// calling thread, so the cache holds all 40 when it ends however loaded
	// the box is; the background shell then lands the pack its exit queued,
	// and one default run loads the batch (and queues the pack when the sync
	// run's did not). Two default runs warmed it before, and in box-2's -j12
	// suite storm the cold path builds 2-3 units a run, so the measured warm
	// run ran 3 of 40 (https://github.com/cx-home/cx-private/issues/2177).
	ps, so := ntrc_run(cx, dir, 'CX_NATIVE=sync')
	assert ps > 0, 'sync warm-up run: ${so}'
	ntrc_idle(dir)
	pw, ow := ntrc_run(cx, dir, '')
	assert pw > 0, 'warm-up run: ${ow}'
	ntrc_idle(dir)
	// the default arm turns native: the units load from the cache and run, and
	// no C compiler runs (its peak would count as the run's)
	tr := os.execute("sh -c ${os.quoted_path('env HOME=${os.quoted_path(dir)} XDG_CACHE_HOME=${os.quoted_path(os.join_path(dir,
		'cache'))} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(os.join_path(dir,
		'many.cx'))} 2>&1 >/dev/null')}")
	ran := tr.output.count('cx-native: ran ')
	assert ran >= 10, 'a warm default run ran ${ran} native units (want >= 10 of ${ntrc_defs}): ${tr.output#[..2000]}'
	assert !tr.output.contains('cc builds'), 'a warm run started a C compiler: ${tr.output#[..2000]}'
	mut d := 1.0e9
	mut w := 1.0e9
	mut dout := ''
	mut wout := ''
	for _ in 0 .. 5 {
		p, x := ntrc_run(cx, dir, '')
		q, y := ntrc_run(cx, dir, 'CX_NATIVE=0')
		assert p > 0 && q > 0, 'runs: ${x} / ${y}'
		d = if p < d { p } else { d }
		w = if q < w { q } else { w }
		dout = x
		wout = y
	}
	assert dout == wout, 'the arms answer differently: ${dout} vs ${wout}'
	println('native_tier_resident_cost: ${ntrc_defs} defs, ${ran} native units ran: peak ${d:.1f} MB default, ${w:.1f} MB CX_NATIVE=0 (+${d - w:.1f} MB)')
	assert d <= w + 8.0, 'the native tier costs ${d - w:.1f} MB resident over the walker (default ${d:.1f} MB, CX_NATIVE=0 ${w:.1f} MB; bound 8 MB, https://github.com/cx-home/cx-core-code/issues/386)'
}
