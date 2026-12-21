module main

import os
import testenv

// sibling_scrub_memory_test.v — cx-private#2017: binary-trees 18, cx interpreted, peaked
// 446-504 MB from cx-core-code 5835ff93 on (318-356 MB before): its first piece of a tuple
// builds, checks and drops the stretch tree, and the next piece runs the whole [par] phase on
// frames that re-enter the same stack. 5835ff93 moved exec_node's arms into frames of their
// own (cx-private#1934's wasm stack budget), and a stale slot of those frames kept naming the
// dropped tree, so the conservative stack scan marked it through every collection of the
// phase (VGC_GCTRACE=2: marked mean 59.6 -> 113.9 MB). A compiled collection literal's and a
// string's next element now starts on scrubbed dead stack once the elements before it
// allocated a megabyte (kid_scrub_after, eval_stack_guard.c.v).
// The program is binary-trees' main at depth 17 with the stretch tree on (m = 1) or a 0 in
// its place (m = 0): with the dropped tree unmarked, the [par] phase marks the same either way.
// The guard reads the defect itself — what the phase's collections mark — from the collector's
// own trace (VGC_GCTRACE=1, one "[gc N] marked=..MB ... threads=T" line a cycle): the largest
// marked= over the cycles the [par] workers run in (threads= above 2), with the stretch tree
// against without. It read the whole run's peak resident set before; since cx-examples#249's
// compact array the stretch tree's own life (it is live while it is checked, before the phase)
// is the larger part of that peak, so the peak no longer showed the phase (95 vs 77 MB with
// the phase marking 24 vs 24 MB). A stale mark of the dropped tree adds its size to every
// phase cycle and is caught at any size of the tree.
// The positive control (box-2's ruling, cx-private#1354, 11-15): the same program with the
// stretch tree bound before the phase and checked after it, so it is live through every phase
// cycle, must read 1.2x or more on the same measure — the guard tells a retained tree from a
// released one. #2017's own path (the stale exec_node slot) no longer reproduces on today's core,
// even with every dead-stack scrub off (cx-private#1354, 11-15 02:46 ET); the control is the red.

const defs = '[?lib \'cx-stdlib/strings\' as=str] [?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]] [?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]] [?def line (\$deepest \$depth) [\$sum [?for [in \$_ [\$range 1 [\$pow 2 [+ [- \$deepest \$depth] 4]]]] [yield [\$check [\$tree \$depth]]]]]] [?def main (\$n \$m) [?let [= \$long [\$tree \$n]] [\$str:join ([?str "{[?if [= \$m 1] [then [\$check [\$tree [+ \$n 1]]]] [else 0]]}"], [?splice [?map [\$range 4 \$n 2] [using [\$line \$n _]] [par]]], [?str "{[\$check \$long]}"]) \' \']]] '

// the retained variant's main: the stretch tree bound before the [par] phase, checked after it
const kept = '[?def kept (\$n) [?let [= \$long [\$tree \$n]] [= \$stretch [\$tree [+ \$n 1]]] [\$str:join ([?str "0"], [?splice [?map [\$range 4 \$n 2] [using [\$line \$n _]] [par]]], [?str "{[\$check \$long]}"], [?str "{[\$check \$stretch]}"]) \' \']]] '

// phase_marked runs the program's call with VGC_GCTRACE=1 and answers the largest marked MB over
// the [par] phase's cycles and how many such cycles there were.
fn phase_marked(call string, tag string, want string, tail string) (int, int) {
	cx := testenv.cx_bin()
	errf := os.join_path(os.temp_dir(), 'sibling_scrub_gc_${os.getpid()}_${tag}.txt')
	defer {
		os.rm(errf) or {}
	}
	// VGC_CM=0: every cycle stops the world, so the marks follow the allocation sequence alone
	// (FLAKE-1); the trace goes to its own file so the answer reads as it did
	res := os.execute('CX_NATIVE=0 VGC_CM=0 VGC_GCTRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(
		defs + call)} 2> ${os.quoted_path(errf)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	answer := res.output.trim_space().trim_left("'").trim_right("'")
	assert answer.starts_with(want) && answer.ends_with(tail), 'unexpected answer: ${res.output}'
	trace := os.read_file(errf) or { panic('no trace: ${err}') }
	mut most := 0
	mut cycles := 0
	for line in trace.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		mut marked := -1
		mut threads := 0
		for w in line.split(' ') {
			if w.starts_with('marked=') {
				marked = w.all_after('=').trim_right('MB').int()
			} else if w.starts_with('threads=') {
				threads = w.all_after('=').int()
			}
		}
		if threads > 2 && marked >= 0 {
			cycles++
			if marked > most {
				most = marked
			}
		}
	}
	return most, cycles
}

fn test_a_dropped_stretch_tree_is_not_marked_through_the_next_pieces_par_phase() {
	without, nw := phase_marked('[\$main 17 0]', 'm0', '0 4063232 ', '')
	with, nm := phase_marked('[\$main 17 1]', 'm1', '524287 4063232 ', '')
	retained, nr := phase_marked(kept + '[\$kept 17]', 'kept', '0 4063232 ', ' 524287')
	println('sibling_scrub phase marked MB: with ${with}, without ${without}, retained ${retained} (cycles ${nm}/${nw}/${nr})')
	assert nw >= 5 && nm >= 5 && nr >= 5, 'the trace shows ${nw}, ${nm} and ${nr} [par] cycles (threads above 2): no phase to read'
	assert without > 0, 'the phase marked nothing without the stretch tree'
	// the positive control: a stretch tree live through the phase reads 1.2x or more
	assert retained * 5 >= without * 6, 'binary-trees 17: the [par] phase marked up to ${retained} MB with its stretch tree held through it, ${without} MB with a 0 in its place: the measure does not see a retained tree (want 1.2x or more)'
	// the released tree reads nearer the tree-less run than the retained one: a stale mark adds the
	// tree's size to every phase cycle and puts it at the retained run's level; the largest marked=
	// moves with the cycles' timing under a parallel suite (24 vs 20 MB at 12 jobs), so the bound is
	// the control's midpoint, not a fixed ratio
	assert with * 2 < without + retained, 'binary-trees 17: the [par] phase marked up to ${with} MB after its stretch tree was dropped, ${without} MB with a 0 in its place, ${retained} MB with it retained (bound: under the midpoint ${(without + retained) / 2} MB)'
}
