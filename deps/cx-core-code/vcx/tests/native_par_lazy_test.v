module main

import os
import testenv

// native_par_lazy_test.v — a [par] map's native parallel worker (gen_par_native's
// cxn_pwK) is generated at the map's first run above the [par] bound, not with the
// def that holds the map (cx-private#1934, RULED (a2) 23:53 ET 11-15). The worker was
// generated with its caller: a built executable regenerates each def's C at the def's
// first call to find its linked function by key, so every run paid the worker's
// generation — spectral-norm at N=1 (no map ever above the bound) peaked about 1 MB
// higher than with CX_NATIVE_PAR_LOOP=0 (9.39 vs 8.22 MB; the worker body's generation
// was 0.75 MB of it). Now the caller's C names no worker: the map's site is looked up
// at its first run above the bound, its worker generated then (a unit of its own, the
// training run's copy linked into the executable), and a run below the bound
// generates none.

const npz_program = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]] [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def ata (\$u) [\$times [\$times \$u false] true]]
[?def run (\$n) [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [?if [= \$r 10] [then [break [\$sum [?for [in \$x \$v] [yield \$x]]]]] [else [?let [= \$w [\$ata \$u]] [continue [+ \$r 1] [\$ata \$w] \$w]]]]]]
[?for [in \$n (1, 1, 1, N)] [yield [\$run \$n]]]
'

const npz_worker = 'cx-native: map as a native [par] loop'

// npz_to: every run is bounded, so a hang (a lock taken twice on the worker's
// first build) is a red, not a wait
const npz_to = "perl -e 'alarm 120; exec @ARGV' "

fn npz_cc() bool {
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn npz_home(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_npz_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn npz_e(env string, n int) os.Result {
	cx := testenv.cx_bin()
	prog := npz_program.replace('N)', '${n})')
	return os.execute('${npz_to}env ${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn npz_answers(r os.Result) string {
	return r.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

// npz_peak_mb: the least of three peak resident sizes (MB) of CMD under
// /usr/bin/time; -1 where the system's time does not say
// npz_peak_ok: the N=1 peak with the par loop (ON, MB) is at most forty 16 KB
// pages (0.625 MB) above the peak without it (OFF). Each figure is
// npz_peak_mb's minimum of three runs of one executable. The bound is a
// difference, not a ratio: ON carries a fixed cost OFF has not — each [par]
// map site is registered at its def's first call (the NParSite with its
// generator state, 'its worker at its first run above the bound' x4 under
// CX_NATIVE_TRACE), 0.36 to 0.43 MB on every read (box-2 7b760fcd alone, five
// builds: 6.766-6.781 vs 6.391-6.406; box-p b5b47301 alone x3: 7.063 vs 6.703;
// box-p merge 166's gate share at load 4-7: 7.06 vs 6.63, which the old
// 'within 5 % plus four pages' bound refused, PARLAZY-4PAGE). The cost this
// test exists for — the worker generated below the bound — is 1.17 MB
// (spectral-norm at N=1, 9.39 vs 8.22 MB), so forty pages sits between the
// two with 0.2 MB of room each side. The trace check above (no worker line
// below the bound) is the exact check; this one is the memory row's.
const npz_page_mb = 16.0 / 1024.0

fn npz_peak_ok(on f64, off f64) bool {
	return on - off <= 40.0 * npz_page_mb
}

// every read of the registration cost so far holds
fn test_the_peak_bound_holds_the_site_registration_cost() {
	assert npz_peak_ok(7.047, 6.719), 'the base 93d4eb45'
	assert npz_peak_ok(7.078125, 6.703125), 'box-p b5b47301, a quiet box'
	assert npz_peak_ok(7.05, 6.671875), 'box-p b5b47301, beside a timing job'
	assert npz_peak_ok(6.78125, 6.390625), 'box-2 7b760fcd alone, the widest of five builds'
	assert npz_peak_ok(7.06, 6.63), 'box-p merge 166 gate share, load 4-7 (refused by the 5 % + four pages bound)'
}

fn test_the_peak_bound_still_catches_the_par_loops_cost() {
	// the worker generated with its caller (before cx-private#1934 (a2)):
	// spectral-norm at N=1, 9.39 vs 8.22 MB
	assert !npz_peak_ok(9.39, 8.22), 'the worker generated below the bound'
	// three fifths of the worker's cost on top of the registration
	assert !npz_peak_ok(6.719 + 0.7, 6.719), '0.7 MB over'
}

fn npz_peak_mb(cmd string) f64 {
	flag := if os.user_os() == 'macos' { '-l' } else { '-v' }
	mut best := f64(-1)
	for _ in 0 .. 3 {
		r := os.execute('${npz_to}/usr/bin/time ${flag} ${cmd}')
		if r.exit_code != 0 {
			return -1
		}
		mut mb := f64(-1)
		for l in r.output.split_into_lines() {
			if l.contains('maximum resident set size') {
				mb = l.trim_space().all_before(' ').f64() / 1048576.0
			} else if l.contains('Maximum resident set size') {
				mb = l.all_after_last(' ').f64() / 1024.0
			}
		}
		if mb < 0 {
			return -1
		}
		if best < 0 || mb < best {
			best = mb
		}
	}
	return best
}

// Below the bound the map runs the serial native loop and no worker is
// generated; past it the worker is generated at the map's first run there,
// once, and the answers are the walker's either way.
fn test_a_par_map_generates_its_worker_at_its_first_run_above_the_bound() {
	walker1 := npz_e('CX_COMPILED_DEFS=0 CX_NATIVE=0', 1)
	walker := npz_e('CX_COMPILED_DEFS=0 CX_NATIVE=0', 150)
	assert walker1.exit_code == 0, walker1.output
	assert walker.exit_code == 0, walker.output
	if !npz_cc() {
		return
	}
	home := npz_home('e')
	defer {
		os.rmdir_all(home) or {}
	}
	env := 'HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_TRACE=1'
	lo := npz_e(env, 1)
	assert lo.exit_code == 0, lo.output
	assert npz_answers(lo) == walker1.output.trim_space(), 'native ${lo.output} vs walker ${walker1.output}'
	assert lo.output.split_into_lines().filter(it.starts_with('cx-native: ran ')).len > 0, 'never ran natively: ${lo.output}'
	assert !lo.output.contains(npz_worker), 'a run below the bound generated the worker: ${lo.output}'
	hi := npz_e(env, 150)
	assert hi.exit_code == 0, hi.output
	assert npz_answers(hi) == walker.output.trim_space(), 'native ${hi.output} vs walker ${walker.output}'
	assert !hi.output.contains('cx-native: bail'), 'bailed: ${hi.output}'
	gens := hi.output.split_into_lines().filter(it.starts_with(npz_worker))
	// one line per site that ran above the bound (the map's def and the copies of it
	// inlined into its callers are sites of their own), none before
	assert gens.len > 0, 'no worker was generated above the bound: ${hi.output}'
	assert hi.output.split_into_lines().filter(it.starts_with('cx-native: native [par] loop, ')).len > 0, 'the map did not run as a native loop: ${hi.output}'
	// the worker's line comes after the first run of the map below the bound
	ls := hi.output.split_into_lines()
	first_run := ls.index(ls.filter(it.starts_with('cx-native: ran '))[0])
	assert ls.index(gens[0]) > first_run, 'the worker was generated before the map first ran: ${hi.output}'
}

// A built executable regenerates a def's C at its first call to find its linked
// function: at N=1 that generated no worker, and the executable's peak is the
// CX_NATIVE_PAR_LOOP=0 build's (within 5 %). Built with its training run past
// the bound, the executable answers the walker's there, no worker build failing.
fn test_a_built_executable_below_the_bound_generates_no_worker() {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || !npz_cc() {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	cx := testenv.cx_bin()
	home := npz_home('b')
	defer {
		os.rmdir_all(home) or {}
	}
	mut outs := map[string]string{}
	for arm in ['on', 'off'] {
		knob := if arm == 'off' { ' CX_NATIVE_PAR_LOOP=0' } else { '' }
		for n in [1, 150] {
			prog := os.join_path(home, 'sn${n}${arm}.cx')
			out := os.join_path(home, 'sn${n}${arm}')
			os.write_file(prog, npz_program.replace('N)', '${n})')) or { panic(err) }
			b := os.execute('${npz_to}env HOME=${os.quoted_path(home)} CX_NATIVE_MAP_PAR_MIN=100${knob} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
			assert b.exit_code == 0, 'build ${arm} N=${n}: ${b.output}'
			outs['${n}${arm}'] = out
		}
	}
	walker1 := npz_e('CX_COMPILED_DEFS=0 CX_NATIVE=0', 1)
	walker := npz_e('CX_COMPILED_DEFS=0 CX_NATIVE=0', 150)
	env := 'env HOME=${os.quoted_path(home)} CX_NATIVE_MAP_PAR_MIN=100'
	r1 := os.execute('${npz_to}${env} CX_NATIVE_TRACE=1 ${os.quoted_path(outs['1on'])}')
	assert r1.exit_code == 0, r1.output
	assert npz_answers(r1) == walker1.output.trim_space(), 'OUT ${r1.output} vs walker ${walker1.output}'
	assert !r1.output.contains(npz_worker), 'the executable generated the worker below the bound: ${r1.output}'
	r2 := os.execute('${npz_to}${env} CX_NATIVE_TRACE=1 ${os.quoted_path(outs['150on'])}')
	assert r2.exit_code == 0, r2.output
	assert npz_answers(r2) == walker.output.trim_space(), 'OUT ${r2.output} vs walker ${walker.output}'
	assert !r2.output.contains('cx-native: build failed'), r2.output
	on := npz_peak_mb('${env} ${os.quoted_path(outs['1on'])}')
	off := npz_peak_mb('${env} CX_NATIVE_PAR_LOOP=0 ${os.quoted_path(outs['1off'])}')
	if on < 0 || off < 0 {
		return // no peak reading on this system
	}
	assert npz_peak_ok(on, off), 'peak at N=1 ${on:.2f} MB with the par loop vs ${off:.2f} MB without'
}

// A [par] map inlined into a walker-hosted body (a program's top-level form calling
// the map's def) has no par_map fallback there (the compiled tree cannot host a
// closure built under the form's names): the map was then refused as a [par] loop
// altogether and ran as the serial native loop at every N — the built executable's
// run at N=150 never ran the native parallel loop. The native loop is taken above
// the bound there too, the serial native loop as its fallback. A program reading N
// from its arguments, trained at N=1, runs the native loop at N=150: the sites are
// generated with the unit whatever N the training run had.
const npz_argv_program = npz_program.replace('[?for [in \$n (1, 1, 1, N)] [yield [\$run \$n]]]', "[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]] [\$run \$n]]")

const npz_loop = 'cx-native: native [par] loop, '

fn test_a_built_executable_runs_the_native_loop_above_the_bound_from_a_hosted_body_and_any_training_n() {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || !npz_cc() {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	cx := testenv.cx_bin()
	home := npz_home('h')
	defer {
		os.rmdir_all(home) or {}
	}
	walker := npz_e('CX_COMPILED_DEFS=0 CX_NATIVE=0', 150)
	assert walker.exit_code == 0, walker.output
	want := walker.output.trim_space().split_into_lines()
	env := 'env HOME=${os.quoted_path(home)} CX_NATIVE_MAP_PAR_MIN=100'
	// the top-level form calls run: the map's def inlined into the hosted body
	hp := os.join_path(home, 'hosted.cx')
	ho := os.join_path(home, 'hosted')
	os.write_file(hp, npz_program.replace('N)', '150)')) or { panic(err) }
	hb := os.execute('${npz_to}${env} ${os.quoted_path(cx)} build --native ${os.quoted_path(hp)} -o ${os.quoted_path(ho)}')
	assert hb.exit_code == 0, 'build hosted: ${hb.output}'
	hr := os.execute('${npz_to}${env} CX_NATIVE_TRACE=1 ${os.quoted_path(ho)}')
	assert hr.exit_code == 0, hr.output
	assert npz_answers(hr) == walker.output.trim_space(), 'OUT ${hr.output} vs walker ${walker.output}'
	assert hr.output.split_into_lines().filter(it.starts_with(npz_loop)).len > 0, 'the hosted body ran the map serially above the bound: ${hr.output}'
	// N from the arguments, trained at N=1, run at N=150
	ap := os.join_path(home, 'argv.cx')
	ao := os.join_path(home, 'argv')
	os.write_file(ap, npz_argv_program) or { panic(err) }
	ab := os.execute('${npz_to}${env} ${os.quoted_path(cx)} build --native --allow-read ${os.quoted_path(ap)} -o ${os.quoted_path(ao)} -- 1')
	assert ab.exit_code == 0, 'build argv: ${ab.output}'
	ar := os.execute('${npz_to}${env} CX_NATIVE_TRACE=1 ${os.quoted_path(ao)} 150')
	assert ar.exit_code == 0, ar.output
	assert npz_answers(ar) == want[want.len - 1], 'OUT ${ar.output} vs walker ${walker.output}'
	assert ar.output.split_into_lines().filter(it.starts_with(npz_loop)).len > 0, 'trained at N=1, the map ran serially at N=150: ${ar.output}'
}
