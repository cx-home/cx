// native_linkage_test.v — the collector linkage for emitted C (cx-private#1934,
// NATV-18; include/cx_native_gc.h): a native unit compiled by cc apart from the
// V program (native/cx_native_gc_unit.c, the shape of an emitted def) is
// linked with a V driver (native/driver.v) and run under forced collections,
// one mode per rule — frames (refs only in C locals), threads (attached
// native pthreads), stores (CX_STORE_REF into old objects under a concurrent
// collector; stores-mt: the same on k attached mutator threads at once), loop (collections complete under a native loop that never
// polls). The RED modes break a rule: the ungated stores must lose (the
// barrier is what the mode exercises), the unattached threads' loss is
// reported (the fork's own tests hold the collector's side, cx-home/v#47).
module main

import os

fn repo_root() string {
	return os.dir(@VMODROOT)
}

struct Built {
	exe string
}

fn build() ?Built {
	root := repo_root()
	target := os.join_path(root, 'vcx', 'target')
	os.mkdir_all(target) or {}
	cc := os.find_abs_path_of_executable('cc') or {
		eprintln('SKIP: no C compiler (cc) on PATH')
		return none
	}
	ndir := os.join_path(root, 'vcx', 'tests', 'native')
	inc := os.join_path(root, 'include')
	obj := os.join_path(target, 'cx_native_gc_unit.o')
	c := os.execute('${os.quoted_path(cc)} -std=c11 -O2 -g -pthread -I ${os.quoted_path(inc)} -c ${os.quoted_path(os.join_path(ndir,
		'cx_native_gc_unit.c'))} -o ${os.quoted_path(obj)} 2>&1')
	assert c.exit_code == 0, 'native unit build failed:\n${c.output}'
	exe := os.join_path(target, 'native_linkage_driver')
	v := os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -no-skip-unused -cflags ${os.quoted_path(obj)} -o ${os.quoted_path(exe)} ${os.quoted_path(os.join_path(ndir,
		'driver.v'))} 2>&1')
	assert v.exit_code == 0, 'driver build failed:\n${v.output}'
	return Built{exe}
}

// run executes one driver mode. The stores modes pin the collector's cycle
// selection to the concurrent cycle (VGC_CM=1): the fork's default (VGC_CM=2)
// takes the stop-the-world cycle whenever the last mark's work stayed under
// VGC_CM_MIN_US (1 ms), which this driver's ~2 MB heap always does — so under
// the default no cycle ever marks concurrently with the moves, the gate's
// range is empty and both stores modes read bad=0 (10-15 22:3xZ: the ungated
// assertion went red on a box where it had lost 23-27k the hour before, the
// selection having gone the other way). The rule under test is the barrier's,
// and the barrier is for the concurrent cycle: select it explicitly. They also
// lift the pacer's goal (VGC_NEXT_GC_MB=256): the collector thread forces every
// cycle, and a mutator whose own allocation reaches the goal of this ~2 MB heap
// waits on those cycles instead of storing through their middles — once the
// pacer sees a thread's allocation every sixteenth of the budget instead of
// every 1 MB (cx-home/v#56), the ungated mode read bad=0 x3 for that reason,
// and lost 255-293k again with the goal lifted.
fn run(b Built, mode string, n int) (int, string) {
	env := if mode.starts_with('stores') { 'VGC_CM=1 VGC_NEXT_GC_MB=256 ' } else { '' }
	r := os.execute('${env}${os.quoted_path(b.exe)} ${mode} ${n} 2>&1')
	println('${mode}: ${r.output.trim_space()}')
	return r.exit_code, r.output
}

fn bad_of(out string) int {
	i := out.index('bad=') or { return -1 }
	return out[i + 4..].all_before(' ').int()
}

fn test_native_linkage() {
	b := build() or { return }
	defer {
		os.rm(b.exe) or {}
	}
	// rule 1: frame slots in C locals of the registered main thread
	rc1, o1 := run(b, 'frames', 8)
	assert rc1 == 0 && bad_of(o1) == 0, 'frames: ${o1}'
	// rule 1 + 4: attached native pthreads hold refs only in their locals
	rc2, o2 := run(b, 'threads', 8)
	assert rc2 == 0 && bad_of(o2) == 0, 'threads: ${o2}'
	// rule 2: gated moves between old containers under a collector thread
	rc3, o3 := run(b, 'stores', 300)
	assert rc3 == 0 && bad_of(o3) == 0, 'stores: ${o3}'
	// rule 2 under 4 attached mutator threads, each on its own containers,
	// one collector: the gated moves lose nothing on any thread
	rc5, o5 := run(b, 'stores-mt', 300)
	assert rc5 == 0 && bad_of(o5) == 0, 'stores-mt: ${o5}'
	// rule 3: the collections complete under a native loop that never polls
	rc4, o4 := run(b, 'loop', 0)
	assert rc4 == 0 && bad_of(o4) == 0, 'loop: ${o4}'
	// the RED variants show what the rules prevent: ungated moves under the
	// concurrent cycle lose buffers on every run here (250-290k of the
	// 300 x 1036 checks; the gated run above loses none), so that one is
	// asserted — a stores run that passes without its gate would
	// mean the test no longer exercises the barrier; the unattached-thread
	// loss is reported (the fork may one day find such a thread by itself)
	_, r1 := run(b, 'threads-red', 8)
	_, r2 := run(b, 'stores-red', 300)
	_, r3 := run(b, 'stores-mt-red', 300)
	println('RED-MODE threads(unattached) bad=${bad_of(r1)} stores(ungated) bad=${bad_of(r2)} stores-mt(ungated, 4 threads) bad=${bad_of(r3)} (the losses the rules prevent; the collector working as designed)')
	assert bad_of(r2) > 0, 'stores-red lost nothing: the stores mode no longer exercises the write barrier: ${r2}'
}
