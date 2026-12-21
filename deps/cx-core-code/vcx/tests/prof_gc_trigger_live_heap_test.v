module main

import os
import testenv

// prof_gc_trigger_live_heap_test.v — cx-examples#249 / cx-core-code#278:
// prof-052 (mem-snapshot's heap-bytes is the collector's live heap as of its
// last completed collection) read red under the landing gate's parallel load
// and green alone. The cause is in the collector (cx-home/v, read with
// -d vgc_rootdiag: root=data sym=vgc_perm_slab_end+0 reaches=2400008 B
// objs=1): the perm-bits slab's end, an integer in the data segment, is also
// the address of whatever the arena carves next to the slab, and the
// data-segment root scan read it as a reference, so the array's 2.4 MB item
// buffer stayed live whenever it was carved there. The slab is carved by the
// promotion (vgc_perm_promote); the red reads only with the concurrent cycle
// on — it always is under VGC_CM=1 (4-10 % of runs read red on box-1, none in 20 under
// VGC_CM=0), or on a loaded box where vgc picks that cycle more often (the
// last mark's wall-clock work passes VGC_CM_MIN_US) — so this reads on an
// idle box what the landing gate read under load. Fixed in the V
// fork (vgc_scan_data_range leaves vgc_perm_slab_cur/end out,
// vgc_slab_word_selftest). A second root was a stale word in the
// evaluator's own frame: a slot of eval_code_streaming_opts's ~8 KB frame
// that the program's path never writes still held a heap address the
// start-up and parse calls had left there (an lldb watchpoint read it at
// entry; -d vgc_rootdiag: root=stack frame=code__eval_code_streaming_opts
// fp_off=1000), and the buffer was carved at that block. The evaluator now
// scrubs the dead stack and runs its body in a frame of its own, so that
// frame starts on zeroed slots. This test holds cx's side of both.

const build_prog = "[?lib 'cx-stdlib/prof' as=prof] [?def build (\$n) [\$count [?for-array [in \$i [\$range 1 \$n]] [yield [\$i, \$i]]]]] [?let [= \$g0 [\$prof:gc-trigger]] [= \$s0 [\$prof:mem-snapshot]] [= \$c [\$build 100000]] [= \$g1 [\$prof:gc-trigger]] [= \$s1 [\$prof:mem-snapshot]] [- \$s1@heap-bytes \$s0@heap-bytes]]"

fn test_a_dropped_value_leaves_the_live_heap_under_the_concurrent_cycle() {
	cxb := testenv.cx_bin()
	mut over := []string{}
	// the environment's size moves the initial stack, so a stale word lands in a
	// different slot at each size: 12 to 24 KB of padding put the start-up word
	// in the evaluator's frame on the buffer's block on box-1 in 5 to 13 runs
	// of 20 (on an idle shell with no padding, none in 40)
	for k in 0 .. 80 {
		pad := 'x'.repeat((12 + 4 * (k % 4)) * 1024)
		res := os.execute('PADX=${pad} VGC_CM=1 CX_NATIVE=0 ${os.quoted_path(cxb)} -e ${os.quoted_path(build_prog)}')
		assert res.exit_code == 0, res.output
		d := res.output.trim_space().i64()
		if d >= 1_000_000 {
			over << 'run ${k}: ${d} B'
		}
	}
	// the bound: the V collector scans a stack at every byte offset (cx-home/v#60,
	// vgc_scan_stack_range: clang spills a value at unaligned offsets), so the
	// bytes of two neighbouring live slots can now and then spell an address in
	// the dropped array — on box-1 after the fix 2 of 240 runs (12.0 and 14.4
	// MB), against 46 of 80 with the stale start-up word. A cx stale slot
	// reads in half the runs; the byte-scan class in under 1 % of them.
	assert over.len <= 3, 'a 100,000-item array of pairs, built and dropped between two gc-triggers, stayed in heap-bytes under the concurrent cycle (VGC_CM=1) in ${over.len} of 80 runs (at most 3: a rare false root of the byte-offset stack scan): ${over}'
}

// planted_prog: a top-level form recurses 300 deep through a def that carries
// a fresh 100,000-pair array (12 MB) in every level's frame, answers its count
// and drops it; the next top-level form forces a collection and reads the live
// heap. Its frames are pushed on the very addresses the recursion just filled,
// and a slot they never write still names the array — unless the top-level
// loop scrubs the dead stack between forms. The planting is by construction,
// not by luck: on box-1 the array stays in heap-bytes 5 of 5 runs without the
// scrub (437,616 -> 12,462,648 B) and leaves it 5 of 5 with it.
const planted_prog = "[?lib 'cx-stdlib/prof' as=prof] [?def mk (\$n) [?for-array [in \$i [\$range 1 \$n]] [yield [\$i, \$i]]]] [?def r (\$b \$k) [?if [= \$k 0] [then [\$count \$b]] [else [\$r \$b [- \$k 1]]]]] [\$prof:gc-trigger] [\$prof:mem-snapshot]@heap-bytes [\$r [\$mk 100000] 300] [?let [= \$g [\$prof:gc-trigger]] [\$prof:mem-snapshot]@heap-bytes]"

// The bound (cx-core-code#278): the first test's class applies here too — the
// collector scans a stack at every byte offset, so two neighbouring live slots
// can spell an address in the dropped array now and then, and this target is
// 3,000 pages. Without the scrub every run keeps the array (24 of 24); with it
// box-1 read 0 of 1,697 runs (with and without -d vgc_rootdiag, across
// environment sizes) and box-2 read 1 of 12 file runs of three (one program run
// of 72) and 2 of 18 on another tree. So: 24 runs a mode, red over at most 2.
fn test_a_top_level_form_starts_on_scrubbed_stack() {
	cxb := testenv.cx_bin()
	for cm in ['0', '1'] {
		mut over := []string{}
		for k in 0 .. 24 {
			res := os.execute('VGC_CM=${cm} CX_NATIVE=0 ${os.quoted_path(cxb)} -e ${os.quoted_path(planted_prog)}')
			assert res.exit_code == 0, res.output
			lines := res.output.trim_space().split_into_lines()
			assert lines.len == 4, res.output
			h0 := lines[1].trim_space().i64()
			h1 := lines[3].trim_space().i64()
			assert lines[2].trim_space() == '100000', res.output
			if h1 - h0 >= 1_000_000 {
				over << 'run ${k}: ${h0} -> ${h1} B'
			}
		}
		assert over.len <= 2, 'VGC_CM=${cm}: the array a 300-deep recursion carried and dropped in one top-level form stayed in heap-bytes through the next form\'s collection in ${over.len} of 24 runs (at most 2: a rare false root of the byte-offset stack scan; every run without the scrub — the next form\'s frames, pushed on the recursion\'s dead stack, keep a word naming it): ${over}'
	}
}
