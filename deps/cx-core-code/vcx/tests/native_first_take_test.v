module main

import os
import testenv

// native_first_take_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000 draws each of its
// 200,000,000 letters with `[$first [?for [in ($p, $letter) $rows] [where [> $p $r]] [take 1] [yield $letter]]]`).
// Native code answers the first yield in place (gen_for's first-match sink) and pushes nothing — yet each run of
// the comprehension still allocated its own empty output array in the arena, one for every letter. Now a
// comprehension whose one yield is the [$first]'s answer reads the shared empty array.
//
// The bars: the generated units allocate no empty array for the comprehension (`cxn_arr(ctx, 0)` is its mark),
// and the answers equal CX_NATIVE=0's — a fold that draws through the comprehension, the empty fold, a draw that
// matches and one that matches no row (the compiled tree's empty answer).

const first_take_program = '[?const rows ((0.3e0, \x27a\x27), (0.5e0, \x27c\x27), (0.8e0, \x27g\x27), (1.0e0, \x27t\x27))]
[?def draw (\$rows \$n)
  [?reduce [\$range 1 \$n] [using [?fn (\$acc \$i)
    [?let [= \$r [/ [cast [% [* \$i 7] 10] :float] 10.0e0]]
      [\$concat \$acc [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]]]]
    [init \x27\x27]]]
[?def pick (\$rows \$r) [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]
{d: [\$draw \$rows 40], e: [\$count [\$draw \$rows 0]], m: [\$pick \$rows 0.9e0], k: [\$pick \$rows 0.0e0], z: [\$count [\$pick \$rows 2.0e0]]}'

fn test_a_first_of_a_take_one_comprehension_allocates_no_array() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nft_${os.getpid()}')
	emit := os.join_path(dir, 'emit')
	os.mkdir_all(emit) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := first_take_program
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains('d: gcatgatgcagcatgatgcagcatgatgcagcatgatgca, e: 1, m: t, k: a, z: 0'), off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	cs := os.ls(emit) or { []string{} }
	mut nc := 0
	for f in cs {
		if !f.ends_with('.c') {
			continue
		}
		c := os.read_file(os.join_path(emit, f)) or { '' }
		if !c.contains('F') || !c.contains('_done') {
			continue
		}
		nc++
		assert !c.contains('cxn_arr(ctx, 0)'), '${f}: the first-match comprehension allocates its empty array'
		assert c.contains('= &cxn_empty_tree;'), '${f}: the first-match comprehension reads the shared empty array'
	}
	assert nc >= 2, 'draw and pick both generated: ${nc} units with a comprehension in ${cs}'
}
