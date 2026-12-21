module main

import os
import testenv

// native_nest_callee_first_test.v — https://github.com/cx-home/cx-core-code/issues/317
// (cli_umbrella_test's [par] warm run of fannkuch-redux 11 built a unit and
// traced 'cx-native: collected after a build'). Cause: tally's recursive call
// [$tally [$rotate $p $k $d] [- $k 1]] is a nested unit (lever 6 of
// cx-private#1934, tally a sibling inside it), and every call of tally but
// the top-level ones goes through it, so the nested unit and tally/2 reach
// their 64 runs on the same call. The nested site asks first: it signed, the
// [par] worker waited for its build, and from then on it answered every one
// of tally's calls — tally/2 was never called on the compiled tree again, never
// signed, and left no shape or library in the cache. With several workers the
// two counters race (unlocked increments), so a cold run signed tally/2 or
// not by chance; the warm run, its other units loaded from the cache at their
// first call, raced again — and when it signed tally/2 where its cold run had
// not, it built tally's unit (0d157e06…) and collected. One worker makes the
// race one-sided: the nested unit always wins, tally/2 never signs.
//
// A nested unit now defers to the def it calls while that def is untried
// (and not refused) or being built, for its next 64 runs: the call is
// evaluated, the def signs on it (or a [par] worker waits for its build), and
// its own unit — the whole def, not one call of it — runs the subtree. The
// warm run then reads tally's shape from the cache and loads its library at
// tally's first call: it builds nothing.

const fk_module = "[?lib 'cx-stdlib/array' as=array]

[?def rotate ($p $len $d)
  [$array:join ([$array:subarray $p [+ $d 1] [- $len $d]],
                [$array:subarray $p 1 $d],
                [$array:subarray $p [+ $len 1] [$count $p]])]]

[?def flips ($p)
  [?loop [= $p $p] [= $flips 0]
    [?let [= $first [$array:get $p 1]]
      [?if [= $first 0]
        [then [break $flips]]
        [else [continue [$reversed-prefix $p [+ $first 1]] [+ $flips 1]]]]]]]

[?def reversed-prefix ($p $len)
  [$array:join ([$array:reverse [$array:subarray $p 1 $len]], [$array:subarray $p [+ $len 1] [$count $p]])]]

[?def combine ($tallies)
  {checksum: [$sum [?for [in $t $tallies] [yield $t.checksum]]],
   most: [$max [?for [in $t $tallies] [yield $t.most]]]}]

[?def tally scope=public ($p $k)
  [?if [= $k 2]
    [then [?let [= $even [$flips $p]] [= $odd [$flips [$rotate $p 2 1]]]
            {checksum: [- $even $odd], most: [$max ($even, $odd)]}]]
    [else [$combine [?for [in $d [$range 0 [- $k 1]]] [yield [$tally [$rotate $p $k $d] [- $k 1]]]]]]]]
"

// one [par] task: tally(0..8, 9) on a worker, the run's one caller of it
const fk_run = "[?lib './fk.cx' as=s]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?do [?let [= \$p [?for-array [in \$i [\$range 0 8]] [yield \$i]]]
           [= \$t [?map [\$range 0 0] [using [?fn (\$b) [?let [= \$r [\$s:tally \$p 9]] \$r.checksum]]] [par]]]
       [\$io:write-file \"/dev/stdout\" [?str \"{[\$sum \$t]}\\n\"]]]
     [\$env:exit 0]]
"

fn run_traced(dir string, cache string) os.Result {
	return os.execute('env CX_NATIVE_TRACE=1 XDG_CACHE_HOME=${cache} HOME=${dir} ${testenv.cx_bin()} --allow-all ${os.join_path(dir,
		'run.cx')} 2>&1')
}

fn test_a_par_worker_signs_the_recursive_def_before_the_nested_unit_that_calls_it() {
	dir := os.join_path(os.temp_dir(), 'cx-nest-callee-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'fk.cx'), fk_module) or { panic(err) }
	os.write_file(os.join_path(dir, 'run.cx'), fk_run) or { panic(err) }
	cache := os.join_path(dir, 'cache')
	os.mkdir_all(cache) or { panic(err) }
	cold := run_traced(dir, cache)
	assert cold.exit_code == 0, cold.output
	assert cold.output.ends_with('\n8629\n') || cold.output == '8629\n', 'fannkuch-redux 9 checksum: ${cold.output}'
	warm := run_traced(dir, cache)
	assert warm.exit_code == 0, warm.output
	assert warm.output.contains('cx-native: learned shape from the cache tally/2'), 'the cold run signed tally/2 (its shape is in the cache), not only the nested unit of its recursive call — cold: ${cold.output}\nwarm: ${warm.output}'
	assert !warm.output.contains('cx-native: collected after a build'), 'the warm run builds nothing — ${warm.output}'
}
