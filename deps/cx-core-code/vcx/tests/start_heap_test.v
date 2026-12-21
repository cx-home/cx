module main

import os
import testenv

// start_heap_test.v — cx-private#2068: a program built with `cx build --native`
// runs its start-up with no collection at the collector's default goals. Each
// CX_START_TRACE line carries heap=<bytes> (gc_memory_use, the arena bytes the
// collector has carved) and alloc=<bytes> (gc_total_allocated, the monotone
// count of bytes allocated so far), allocation beside carving.
//
// The lib-free first-mark bound (a `[?do 1]` program built --native under 256 KB
// carved at its payload read) is not met yet — 516,096 bytes carved, 307,179
// allocated on box-p 11-24 (core f8e058ab, V b32992fb2a) — and stays on
// cx-private#2068 as text with its lever (cx's own init tables built on first use;
// the collector's page per span class, V side) until a branch meets it. What this
// file holds of it is the allocation half: the carved heap can never be under the
// bound while the start-up allocates more than it (RULING BAR-2068 (a)).

fn heap_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

// field answers the `<key>=<n>` field of a phase line.
fn field(line string, key string) u64 {
	for p in line.split(' ') {
		if p.starts_with('${key}=') {
			return p[key.len + 1..].u64()
		}
	}
	assert false, 'a phase line carries ${key}=<bytes>: ${line}'
	return 0
}

// last_alloc answers the alloc= of the last `cx-start:` line of a run's stderr:
// the bytes the start-up allocated before the program's own work.
fn last_alloc(out string) u64 {
	mut a := u64(0)
	for line in out.split_into_lines() {
		if line.starts_with('cx-start: ') {
			a = field(line, 'alloc')
		}
	}
	return a
}

// n-body (cx-core-code bench/game) built --native runs its start-up with no
// collection at the collector's default goals (cx-private#2068,
// https://github.com/cx-home/v/issues/76): the start-up allocation stays under
// the first goal, so no cycle runs before the program's own work, nor during it
// at N=1. Each `[gc N]` line of VGC_GCTRACE=1 is a cycle.
fn test_n_body_built_native_runs_no_start_up_collection() {
	if !heap_kit() {
		return
	}
	cx := testenv.cx_bin()
	game := os.join_path(@VMODROOT, '..', 'bench', 'game')
	dir := os.join_path(os.temp_dir(), 'cx-start-heap-nb-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for f in ['n-body.cx', 'n-body.run.cx'] {
		os.cp(os.join_path(game, f), os.join_path(dir, f)) or { panic(err) }
	}
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all n-body.run.cx -o nb -- 1000')
	assert b.exit_code == 0, 'n-body builds --native: ${b.output}'
	r :=
		os.execute('cd ${os.quoted_path(dir)} && env -u VGC_FIRST_GOAL_KB -u VGC_NEXT_GC_MB -u VGC_HEADROOM_FLOOR_LO1_MB -u VGC_HEADROOM_FLOOR_LO1_KB HOME=${os.quoted_path(dir)} CX_START_TRACE=1 VGC_GCTRACE=1 ./nb 1')
	assert r.exit_code == 0, 'n-body runs under the knobs: ${r.exit_code} ${r.output}'
	cycles := r.output.split_into_lines().filter(it.starts_with('[gc ') && it.contains(' marked=')).len
	alloc := last_alloc(r.output)
	println('start_heap: n-body N=1 built --native — ${cycles} collections, ${alloc} bytes allocated at its last start-up mark')
	assert cycles == 0, 'n-body ran ${cycles} collections at N=1 (start-up allocation ${alloc} bytes): ${r.output.split_into_lines().filter(it.starts_with('[gc ')).join(' | ')}'
}

// first_mark answers the first `cx-start:` line of a run's stderr.
fn first_mark(out string) string {
	for line in out.split_into_lines() {
		if line.starts_with('cx-start: ') {
			return line
		}
	}
	assert false, 'a phase line under the knob: ${out}'
	return ''
}

// The bytes cx's own init allocates before a built program's first start-up mark
// (the payload read, before any module): the generated C's _vinit — every const and
// global of every linked module, and each module's init() — plus main's start-up up
// to the mark. The issue's bound on the carved heap at that mark is 256 KB; carving
// is at least the allocation, so the allocation must be under it first
// (cx-private#2068: 307,179 bytes on core f8e058ab).
const first_mark_alloc_bar = u64(256) * 1024

fn test_a_lib_free_built_program_allocates_under_256_kb_before_its_first_mark() {
	if !heap_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-start-heap-lf-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'p.cx'), '[?do 1]\n') or { panic(err) }
	b :=
		os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all p.cx -o p')
	assert b.exit_code == 0, 'the program builds: ${b.output}'
	r :=
		os.execute('cd ${os.quoted_path(dir)} && env -u VGC_FIRST_GOAL_KB -u VGC_NEXT_GC_MB -u VGC_HEADROOM_FLOOR_LO1_MB -u VGC_HEADROOM_FLOOR_LO1_KB HOME=${os.quoted_path(dir)} CX_START_TRACE=1 ./p')
	assert r.exit_code == 0, 'the executable runs under the knob: ${r.exit_code} ${r.output}'
	line := first_mark(r.output)
	assert line.starts_with('cx-start: payload read '), 'the first mark is the payload read: ${line}'
	alloc := field(line, 'alloc')
	heap := field(line, 'heap')
	println('start_heap: lib-free built --native — first mark ${alloc} bytes allocated, ${heap} carved')
	assert alloc < first_mark_alloc_bar, 'start-up allocated ${alloc} bytes before the first mark (${heap} carved), bar ${first_mark_alloc_bar}: ${line}'
}
