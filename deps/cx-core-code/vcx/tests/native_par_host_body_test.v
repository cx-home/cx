module main

import os
import testenv

// native_par_host_body_test.v — cx-private#2085: regex-redux's OUT (`cx build
// --native --native-only`) ran slower than its interpreted run (box-p, stdin
// fasta 100,000: 46.1 vs 38.3 ms, x7 medians, core 0035c958). Its nine
// variants are counted by a [par] map whose body calls a def the evaluator
// answers ([$re:find-all], a host site per item) over a slot's array of nine
// items. The walker's par_map runs any [par] map of two or more items on its
// workers; native code took the native parallel loop only for a body that
// loops or makes an effect call, and only above native_map_par_min (2000)
// items, so the nine host calls ran one after another (the serial native
// loop). A body whose items each call a def through the evaluator is worth a
// thread an item: such a map runs the native parallel loop from two items,
// as the walker's par_map does, its host sites on the workers' own host
// ctxs, the answers in the source's order.

fn nphb_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// nphb_check: SRC built --native-only writes an executable; run under
// CX_NATIVE_STRICT=list it answers the walker's answer with no fallback, and
// under CX_NATIVE_TRACE its [par] map runs as the native parallel loop over
// ITEMS items (PAR) or not (!PAR)
fn nphb_check(name string, src string, items int, par bool) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	if !nphb_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nphb-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	errf := os.join_path(dir, 'run.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
	trace := os.read_file(errf) or { '' }
	assert run.exit_code == 0, '${name} strict run: ${run.output} ${trace}'
	assert !trace.contains('fell back'), '${name} strict run fell back: ${trace}'
	assert run.output.trim_space() == walker.output.trim_space(), '${name} native ${run.output} vs walker ${walker.output}'
	ran := trace.split_into_lines().any(it.starts_with('cx-native: native [par] loop, ${items} items on '))
	if par {
		assert ran, '${name}: the [par] map did not run as the native parallel loop: ${trace}'
	} else {
		assert !ran, '${name}: the [par] map ran as the native parallel loop: ${trace}'
	}
}

const nphb_text = 'agggtaaacattgcctttaccctagggtaaatttaccctgcgggtaaacgtaaacatttaccc'

// regex-redux.cx:20's shape: a lambda's [par] map over a slot's nine
// patterns, each item [$count [$re:find-all [$re:compile $v] $dna]], bound in
// a [?let] and joined
fn test_a_par_map_whose_body_calls_a_def_runs_on_workers() {
	nphb_check('variants', "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/strings' as=str]
[?const variants ('agggtaaa|tttaccct', '[cgt]gggtaaa|tttaccc[acg]', 'a[act]ggtaaa|tttacc[agt]t',
                  'ag[act]gtaaa|tttac[agt]ct', 'agg[act]taaa|ttta[agt]cct', 'aggg[acg]aaa|ttt[cgt]ccct',
                  'agggt[cgt]aa|tt[acg]accct', 'agggta[cgt]a|t[acg]taccct', 'agggtaa[cgt]|[acg]ttaccct')]
[?def main (\$dna)
  [?let [= \$counts [?map \$variants [using [?fn (\$v) [?str \"{\$v} {[\$count [\$re:find-all [\$re:compile \$v] \$dna]]}\\n\"]]] [par]]]
    [\$str:join \$counts '']]]
[\$main '${nphb_text}']",
		9, true)
}

// regex-redux.cx's own shape: the text the nine counts read is a host call's
// answer ([$re:replace …]) the caller holds as an opaque value (main runs in
// the top level's effect unit, as run.cx's [$io:write-file] of it); a worker reads
// it through the caller's opaque list (a worker that started with an empty
// list read the regex it had just compiled in its place: find-all signed as
// (o, o) and missed training's (o, s) record — cx-private#2085)
fn test_a_par_map_over_a_held_opaque_text_runs_on_workers() {
	nphb_check('opaque', "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/io' as=io]
[?const variants ('agggtaaa|tttaccct', '[cgt]gggtaaa|tttaccc[acg]', 'a[act]ggtaaa|tttacc[agt]t',
                  'ag[act]gtaaa|tttac[agt]ct', 'agg[act]taaa|ttta[agt]cct', 'aggg[acg]aaa|ttt[cgt]ccct',
                  'agggt[cgt]aa|tt[acg]accct', 'agggta[cgt]a|t[acg]taccct', 'agggtaa[cgt]|[acg]ttaccct')]
[?def main (\$fasta)
  [?let [= \$dna [\$re:replace [\$re:compile 'x'] \$fasta '']]
        [= \$counts [?map \$variants [using [?fn (\$v) [?str \"{\$v} {[\$count [\$re:find-all [\$re:compile \$v] \$dna]]}\\n\"]]] [par]]]
    [?str \"{[\$str:join \$counts '']}{[\$str:length \$dna]}\\n\"]]]
[\$io:write-file '/dev/stdout' [\$main 'x${nphb_text}x']]",
		9, true)
}

// the same body over an int range of two items: two items are enough, as the
// walker's par_map takes them
// (main is called twice: a training run whose two first calls of re:compile
// run at once on two par_map workers signs it in about 2 runs of 6 — each
// saw no earlier run and ran on the compiled tree — and OUT then has no unit
// for it; the second call of main signs it, so the case reads the [par] loop
// and not that race)
fn test_a_two_item_par_map_whose_body_calls_a_def_runs_on_workers() {
	nphb_check('two', "[?lib 'cx-stdlib/re' as=re]
[?def main (\$dna)
  [?let [= \$c [?map [\$range 1 2] [using [?fn (\$i) [\$count [\$re:find-all [\$re:compile [?str \"a{\$i}\"]] \$dna]]]] [par]]]
    [?str \"{[\$nth \$c 1]} {[\$nth \$c 2]}\"]]]
[?str \"{[\$main 'a1a2a1xa1']} {[\$main 'a2a2']}\"]",
		2, true)
}

// a body that calls no def through the evaluator keeps the bound: nine
// items of native arithmetic run the serial native loop
fn test_a_par_map_of_native_arithmetic_keeps_the_bound() {
	nphb_check('arith', '[?def main (\$n) [?let [= \$c [?map [\$range 1 \$n] [using [?fn (\$v) [* \$v \$v]]] [par]]] [?str "{[\$count \$c]} {[\$nth \$c 3]}"]]]
[\$main 9]',
		9, false)
}
