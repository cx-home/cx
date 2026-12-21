module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// native_self_call_arena_test.v — cx-core-code#145: a native function that
// calls itself gives back, at each self call whose answer holds no pointer,
// what the callee built. fannkuch-redux's recursive tally (below, without the
// game's [par]) built every rotated array of its n! permutations into the one
// arena of the top-level native call: at n = 10 it peaked at 1.06 GB resident
// (box-2 macOS arm64, the cx of cx-private eeab36f8b), and from n = 11 the
// arena reached its cap (a fixed 256 MB then), the call answered BAIL and the work re-ran
// on the compiled tree (n = 11 under [par]: 341 s against 3.8 s). With the
// arena released to the mark taken before each self call the same run peaks
// at 58 MB — the C compiler's build of the function included, since the
// child's peak is read from getrusage(RUSAGE_CHILDREN).

const fk_program = '
[?lib \'cx-stdlib/array\' as=array]

[; the first LEN items of P rotated left by D ]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]],
                [\$array:subarray \$p 1 \$d],
                [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]

[?def flips (\$p)
  [?loop [= \$p \$p] [= \$flips 0]
    [?let [= \$first [\$array:get \$p 1]]
      [?if [= \$first 0]
        [then [break \$flips]]
        [else [continue [\$reversed-prefix \$p [+ \$first 1]] [+ \$flips 1]]]]]]]

[; P with its first LEN items reversed ]
[?def reversed-prefix (\$p \$len)
  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]

[?def combine (\$tallies)
  {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]],
   most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]

[; the tally of every permutation of P\'s first K items, in the game\'s order ]
[?def tally (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]
            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]
    [else [\$combine [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tally [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]

[?lib \'cx-stdlib/env\' as=env]
[?let [= \$n [\$str-to-int [\$nth [\$env:argv] 2]]] [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]] [= \$t [\$tally \$start \$n]]
  [?str "{\$t.checksum} {\$t.most}"]]
'

const fk_budget_bytes = i64(200_000_000)

fn test_a_recursive_native_def_releases_its_self_calls_arena() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native tier is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_145_${os.getpid()}')
	os.mkdir_all(os.join_path(dir, 'home')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'fk.cx')
	os.write_file(prog, fk_program) or { panic(err) }
	// a fresh HOME: an empty native cache, so the function is built from this
	// cx's own generated source; sync: built on the calling thread
	res := os.execute('HOME=${os.quoted_path(os.join_path(dir, 'home'))} CX_NATIVE=sync ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 10')
	assert res.exit_code == 0, 'cx failed: ${res.output}'
	assert res.output.trim_space().trim("'") == '73196 38', res.output
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < fk_budget_bytes, 'recursive native tally (n = 10) peaked at ${peak} B resident (budget ${fk_budget_bytes} B; cx ${cx})'
}
