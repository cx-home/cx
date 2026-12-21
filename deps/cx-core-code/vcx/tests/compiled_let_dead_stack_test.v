module main

import os
import testenv

// compiled_let_dead_stack_test.v — https://github.com/cx-home/cx-examples/issues/249
// (binary-trees 21 interpreted: peak 5.63x Python 3.12, time 1.068). The game's
// main is a def whose [?let] builds, checks and drops the stretch tree in its
// first binding, builds the long-lived tree in the next and runs every depth
// under them. On the compiled tree the dropped stretch tree stayed marked to
// the end of the run: the frames under the [?let]'s own are dead once a
// binding has its value, and a slot of them the next bindings' frames never
// write kept naming the tree's root for the conservative stack scan (at 21:
// 576 MB marked at every collection of the [par] phase where the long-lived
// tree and the trees in the making are ~210 MB — the stretch tree's 2^22
// pairs of 88 B, as a pair was then, are the rest; the same lets at top level, on the walker, mark
// the long-lived tree alone). A tuple's elements and a [?str]'s holes scrub
// that dead stack between them (kid_scrub_after, cx-private#2017); a [?let]'s
// bindings did not.
//
// Each program: a def whose first binding makes a tree of depth 18 (2^18
// pairs, 12.6 MB) as the argument of a call inside a [?str] hole (the game's
// line) or of a builtin ($count), the second the long-lived tree of depth 17
// (6.3 MB), the third 3,000 trees of depth 10 one at a time — some hundred
// collections with the first tree dead. VGC_GCTRACE's marked= of the last
// collections is what the collector found reachable: the long-lived tree
// (6 MB), not both (19 MB). A pair is 48 B (cx.mk_array_inline,
// https://github.com/cx-home/cx-core-data/issues/99); at 88 B a pair the same
// sizes were the trees of depth 17 and 16, one level down.

const lds_defs = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]\n' +
	'[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]\n' +
	'[?def churn (\$m) [\$sum [?for [in \$_ [\$range 1 \$m]] [yield [\$check [\$tree 10]]]]]]\n'

// the largest marked= (MB) among the last `last` collections of a traced run
fn lds_marked(label string, main_def string, want string, last int) int {
	cx := testenv.cx_bin()
	path := os.join_path(os.temp_dir(), 'cx_let_dead_stack_${label}_${os.getpid()}.cx')
	os.write_file(path, lds_defs + main_def + '\n[\$main 17]\n') or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	res := os.execute('env -u VGC_NEXT_GC_MB CX_NATIVE=0 VGC_GCTRACE=1 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(path)}')
	assert res.exit_code == 0, '${label}: ${res.exit_code} ${res.output#[-400..]}'
	lines := res.output.split_into_lines()
	answer := lines.filter(!it.starts_with('[g')).join('\n').trim_space().trim("'")
	assert answer == want, '${label}: answered ${answer}, want ${want}'
	gcs := lines.filter(it.starts_with('[gc ') && it.contains(' marked='))
	// the floor only says the run still collects many times after the first
	// binding (the last `last` collections are then all of the churn). The count
	// itself moves run to run with where the first collections fall: the held
	// case reads 22 on most runs and 15 on about one in six (core f344f72d,
	// CX_KERNEL=0, x12), so a floor of 20 failed one run in six.
	assert gcs.len >= 10, '${label}: ${gcs.len} collections traced — the run no longer collects under the dead tree'
	mut most := 0
	for l in gcs#[-last..] {
		mb := l.all_after(' marked=').all_before('MB').int()
		if mb > most {
			most = mb
		}
	}
	return most
}

fn test_a_tree_dropped_in_a_str_hole_of_a_let_binding_is_not_marked_after_it() {
	// the game's line: the check of a tree made in a [?str] hole
	m := lds_marked('str', '[?def main (\$n) [?let [= \$s [?str "stretch {[\$check [\$tree [+ \$n 1]]]}"]] [= \$long [\$tree \$n]] [= \$c [\$churn 3000]] [?str "{\$s} {\$c} {[\$check \$long]}"]]]',
		'stretch 524287 6141000 262143', 5)
	assert m <= 9, 'the last collections marked ${m} MB: the long-lived tree is 6 MB, the dropped tree of the first binding 12.6 MB more (bound 9)'
}

fn test_a_tree_dropped_as_a_builtin_argument_of_a_let_binding_is_not_marked_after_it() {
	m := lds_marked('count', '[?def main (\$n) [?let [= \$s [\$count [\$tree [+ \$n 1]]]] [= \$long [\$tree \$n]] [= \$c [\$churn 3000]] [?str "{\$s} {\$c} {[\$check \$long]}"]]]',
		'2 6141000 262143', 5)
	assert m <= 9, 'the last collections marked ${m} MB: the long-lived tree is 6 MB, the dropped tree of the first binding 12.6 MB more (bound 9)'
}

fn test_a_tree_bound_by_the_let_stays() {
	// the control: a tree the [?let] holds is marked to the end (nothing is
	// scrubbed that a binding names)
	m := lds_marked('held', '[?def main (\$n) [?let [= \$t [\$tree [+ \$n 1]]] [= \$long [\$tree \$n]] [= \$c [\$churn 3000]] [?str "{[\$check \$t]} {\$c} {[\$check \$long]}"]]]',
		'524287 6141000 262143', 5)
	assert m >= 16, 'the last collections marked ${m} MB with both trees bound (18.9 MB)'
}
