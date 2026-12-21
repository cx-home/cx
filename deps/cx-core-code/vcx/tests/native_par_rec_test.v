module main

import os
import testenv

// native_par_rec_test.v — https://github.com/cx-home/cx-core-code/issues/268
// (a `cx build --native` executable's start-up and idle memory at parity with
// the Go twin): a unit with a [par] map site had no record (native_rec_line
// refused any unit with sites — a site holds the generator's state at the map),
// so the executable generated that unit's C source at every start, at every N,
// to find the key of the code its image already holds: binary-trees',
// fannkuch-redux' main (release 49bfa9bf5, box-2: 'rec miss' + 'gen' under
// CX_NATIVE_TRACE=1 at N=1). The record now names the sites by count; the executable takes
// it with that many lazy sites and generates the unit again only at a site's
// first ask — the map above the bound — the generation answering the record's
// key, or the map runs its serial native loop. CX_NATIVE_PARREC=0 is the A/B
// arm (no record for such a unit, written or taken).
// Under CX_NATIVE_TRACE=1 an executable that generates a unit's source says
// `cx-native: gen <name>/<arity>`; one that fills a unit's sites says
// `cx-native: [par] sites of <key>: <n> filled`.

fn pr_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn pr_run(dir string, cmd string) os.Result {
	return os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${cmd}')
}

fn pr_build(name string, train string) string {
	return pr_build_env(name, train, '')
}

fn pr_build_env(name string, train string, env string) string {
	cx := testenv.cx_bin()
	game := os.join_path(@VMODROOT, '..', 'bench', 'game')
	dir := os.join_path(os.temp_dir(), 'cx-native-par-rec-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	for f in ['${name}.cx', '${name}.run.cx'] {
		os.cp(os.join_path(game, f), os.join_path(dir, f)) or { panic(err) }
	}
	b := pr_run(dir, '${env} ${os.quoted_path(cx)} build --native --native-only --allow-all ${name}.run.cx -o out -- ${train}')
	assert b.exit_code == 0, '${name} builds --native: ${b.output}'
	return dir
}

fn pr_gens(out string) []string {
	return out.split_into_lines().filter(it.starts_with('cx-native: gen '))
}

// binary-trees built --native: its top-level form (main inlined, its [par] map
// beside io:write-file) comes from its record at N=1 — no unit generated — and
// the executable answers as the walker; under CX_NATIVE_PARREC=0 it generates
// that form as before (the arm the test reads against).
fn test_binary_trees_top_level_form_with_a_par_map_links_from_its_record() {
	if !pr_kit() {
		return
	}
	dir := pr_build('binary-trees', '10')
	defer {
		os.rmdir_all(dir) or {}
	}
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out 1')
	assert r.exit_code == 0, 'binary-trees runs: ${r.output}'
	gens := pr_gens(r.output)
	println('native_par_rec: binary-trees N=1 — ${gens.len} generated')
	assert gens.len == 0, 'binary-trees generated ${gens.len} unit sources at run time: ${gens.join(' | ')}'
	a := pr_run(dir, 'CX_NATIVE_TRACE=1 CX_NATIVE_PARREC=0 ./out 1')
	assert a.exit_code == 0 && pr_gens(a.output).len > 0, 'the A/B arm generates the form: ${a.output}'
	cx := testenv.cx_bin()
	for n in ['1', '10'] {
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all binary-trees.run.cx ${n}')
		o := pr_run(dir, './out ${n}')
		assert w.exit_code == 0 && o.exit_code == 0, 'both run at N=${n}: ${w.output} ${o.output}'
		assert o.output == w.output, 'the executable answers as the walker at N=${n}'
	}
}

// binary-trees built and run under CX_NATIVE_MAP_PAR_MIN=2 (a generation switch:
// its depths map, 2-5 items, is then above the bound): the top-level form comes
// from its record, and the map's first run asks its site's worker — the form is
// generated again once to fill its sites ('[par] sites of <key>: 1 filled'),
// the worker is linked from the image and runs; the answers are the A/B arm's
// and the walker's.
fn test_a_par_site_of_a_unit_from_its_record_fills_at_its_first_ask_above_the_bound() {
	if !pr_kit() {
		return
	}
	dir := pr_build_env('binary-trees', '10', 'CX_NATIVE_MAP_PAR_MIN=2')
	defer {
		os.rmdir_all(dir) or {}
	}
	// the fill path: under CX_NATIVE_PARWREC=0 (the A/B arm), since a site
	// whose record names its worker links it with no fill (the worker-key tests)
	r := pr_run(dir, 'CX_NATIVE_PARWREC=0 CX_NATIVE_MAP_PAR_MIN=2 CX_NATIVE_TRACE=1 ./out 12')
	assert r.exit_code == 0, 'binary-trees runs at N=12: ${r.output}'
	lines := r.output.split_into_lines()
	gens := pr_gens(r.output)
	assert gens.len == 0, 'binary-trees generated ${gens.len} unit sources: ${gens.join(' | ')}'
	fills := lines.filter(it.contains('[par] sites of ') && it.ends_with(' 1 filled'))
	assert fills.len == 1, 'the form\'s site filled once: ${lines.filter(it.contains('[par]')).join(' | ')}'
	assert lines.any(it.contains('native [par] loop')), 'the map ran on native workers: ${lines.filter(it.contains('[par]')).join(' | ')}'
	cx := testenv.cx_bin()
	for n in ['12', '14'] {
		o := pr_run(dir, 'CX_NATIVE_MAP_PAR_MIN=2 ./out ${n}')
		a := pr_run(dir, 'CX_NATIVE_MAP_PAR_MIN=2 CX_NATIVE_PARREC=0 ./out ${n}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all binary-trees.run.cx ${n}')
		assert o.exit_code == 0 && a.exit_code == 0 && w.exit_code == 0, 'all run at N=${n}'
		assert o.output == a.output && o.output == w.output, 'N=${n} answers as the A/B arm and the walker'
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: spectral-norm's main/1
// inlines times four times, each [par] map with its compiled-tree fallback, a
// 'cn' site of times' node; native_rec_line wrote no record for it, so the
// executable generated main's C at every start (release 49bfa9bf5 + parrec-r1,
// box-2: 'rec miss main/1: no record' + 'gen main/1' at N=1). The record now
// names such a site lazily (filled from the unit generated again at its first
// ask): main/1 comes from its record at N=1 — no unit generated — and the
// executable answers as the walker and the CX_NATIVE_PARREC=0 arm at N=1, 100
// and 2100 (its maps above the [par] bound).
fn test_spectral_norm_main_with_inlined_par_fallbacks_links_from_its_record() {
	if !pr_kit() {
		return
	}
	dir := pr_build('spectral-norm', '100')
	defer {
		os.rmdir_all(dir) or {}
	}
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out 1')
	assert r.exit_code == 0, 'spectral-norm runs: ${r.output}'
	gens := pr_gens(r.output)
	println('native_par_rec: spectral-norm N=1 — ${gens.len} generated')
	assert gens.len == 0, 'spectral-norm generated ${gens.len} unit sources at run time: ${gens.join(' | ')}'
	cx := testenv.cx_bin()
	for n in ['1', '100', '2100'] {
		o := pr_run(dir, './out ${n}')
		a := pr_run(dir, 'CX_NATIVE_PARREC=0 ./out ${n}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all spectral-norm.run.cx ${n}')
		assert o.exit_code == 0 && a.exit_code == 0 && w.exit_code == 0, 'all run at N=${n}: ${o.output} ${a.output} ${w.output}'
		assert o.output == a.output && o.output == w.output, 'N=${n} answers as the A/B arm and the walker: ${o.output} ${a.output} ${w.output}'
	}
}

// The lazy 'cn' sites' fill: spectral-norm built and run under
// CX_NATIVE_PAR_LOOP=0 (a generation switch: a [par] map above the bound runs
// the evaluator's par_map through its compiled-tree fallback, the 'cn' site of
// times' node) — main/1 comes from its record at N=1 with nothing generated,
// and at N=2100 the four sites' first asks fill them from one generation of
// main again ('cn site <i> of <key>: filled'); the answers are the walker's.
fn test_spectral_norm_lazy_compiled_tree_sites_fill_at_their_first_ask() {
	if !pr_kit() {
		return
	}
	dir := pr_build_env('spectral-norm', '100', 'CX_NATIVE_PAR_LOOP=0')
	defer {
		os.rmdir_all(dir) or {}
	}
	r1 := pr_run(dir, 'CX_NATIVE_PAR_LOOP=0 CX_NATIVE_TRACE=1 ./out 1')
	assert r1.exit_code == 0, 'spectral-norm runs at N=1: ${r1.output}'
	assert pr_gens(r1.output).len == 0, 'nothing generated at N=1: ${pr_gens(r1.output).join(' | ')}'
	r := pr_run(dir, 'CX_NATIVE_PAR_LOOP=0 CX_NATIVE_TRACE=1 ./out 2100')
	assert r.exit_code == 0, 'spectral-norm runs at N=2100: ${r.output}'
	lines := r.output.split_into_lines()
	// main's four sites, read by their unit's key. Under the walker-hole guard
	// (https://github.com/cx-home/cx-core-code/issues/419) main's site 0 runs a
	// [par] fan-out in its compiled tree with the hole open: its workers carry
	// the hole (https://github.com/cx-home/cx-core-code/issues/440), so the map
	// fans out, the guard raises nothing and no other unit fills a site — 4
	// fill lines, as on the guard's mutant arm. (Before cc#440 the fan-out
	// refused in an open hole, https://github.com/cx-home/cx-core-code/issues/418:
	// the site bailed to its tree and two linked units filled their own site
	// 0, 6 lines — https://github.com/cx-home/cx-private/issues/2181)
	fills := lines.filter(it.starts_with('cx-native: cn site ') && it.ends_with(': filled'))
	mut by_key := map[string][]string{}
	for l in fills {
		f := l.all_after('cx-native: cn site ').all_before(': filled')
		by_key[f.all_after(' of ')] << f.all_before(' of ')
	}
	mut mains := 0
	for _, ids in by_key {
		mut s := ids.clone()
		s.sort()
		if s == ['0', '1', '2', '3'] {
			mains++
		}
	}
	assert mains == 1, 'main\'s four sites filled once each: ${lines.filter(it.contains('cn site')).join(' | ')}'
	assert fills.len == 4, 'only main\'s four sites fill under the guard: ${fills.join(' | ')}'
	raised := lines.filter(it.contains('the hole guard raised'))
	assert raised.len == 0, 'a pure [par] map in a hole raises no guard: ${raised.join(' | ')}'
	// the guard's mutant arm: the same run fills main's four sites and no other
	g := pr_run(dir, 'CX_EFF_HOLE_GUARD=0 CX_NATIVE_PAR_LOOP=0 CX_NATIVE_TRACE=1 ./out 2100')
	assert g.exit_code == 0, 'spectral-norm runs at N=2100 with the guard off: ${g.output}'
	gfills := g.output.split_into_lines().filter(it.starts_with('cx-native: cn site ') && it.ends_with(': filled'))
	assert gfills.len == 4, 'with the guard off only main\'s four sites fill: ${gfills.join(' | ')}'
	assert !lines.any(it.contains(': not filled')), 'no site left unfilled'
	assert pr_gens(r.output).filter(it.starts_with('cx-native: gen main/')).len == 0, 'main itself is not generated as a unit to run'
	cx := testenv.cx_bin()
	for n in ['1', '2100'] {
		o := pr_run(dir, 'CX_NATIVE_PAR_LOOP=0 ./out ${n}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all spectral-norm.run.cx ${n}')
		assert o.exit_code == 0 && w.exit_code == 0, 'both run at N=${n}'
		assert o.output == w.output, 'N=${n} answers as the walker: ${o.output} ${w.output}'
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: an anonymous def ([?fn],
// no name) had no noted answer at the executable's first call — the image's
// seeds are keyed by name and arity, so the training run signed the lambda
// with the answer its compiled runs noted ('b') while the executable met it
// with none, and its record's identity ('…/s,/b//-') never matched the call's
// ('…/s,/-//-'): k-nucleotide's two take-while / drop-while predicates were
// generated at every start (release 49bfa9bf5 + cnrec, box-2: 'rec miss /1' +
// 'gen /1' x2 under CX_NATIVE_TRACE=1). The training run now seeds an
// anonymous def by its identity's head and arity, as a named def by its name:
// both predicates come from their records, and the executable answers as the
// walker.
fn test_anonymous_predicates_link_from_their_records() {
	if !pr_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-par-rec-anon-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'anon.run.cx'), "[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?def body (\$lines)
  [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>B']]]]]]
                          [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]
             '']]
[?do [\$io:write-file \"/dev/stdout\" [\$body [\$io:line-iter [\$io:open \"/dev/stdin\" \"r\"]]]]
     [\$env:exit 0]]
") or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'in.txt'), '>A\nxx\nyy\n>B\nab\ncd\nef\n>C\nzz\n') or { panic(err) }
	cx := testenv.cx_bin()
	b := pr_run(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all anon.run.cx -o out -- < in.txt')
	assert b.exit_code == 0, 'anon builds --native: ${b.output}'
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out < in.txt')
	assert r.exit_code == 0, 'anon runs: ${r.output}'
	anon := pr_gens(r.output).filter(it.starts_with('cx-native: gen /1'))
	println('native_par_rec: anon predicates — ${anon.len} generated')
	assert anon.len == 0, 'the predicates were generated at run time: ${r.output.split_into_lines().filter(it.contains('rec miss /1') || it.starts_with('cx-native: gen /1')).join(' | ')}'
	w := pr_run(dir, '${os.quoted_path(cx)} --allow-all anon.run.cx < in.txt')
	o := pr_run(dir, './out < in.txt')
	assert w.exit_code == 0 && o.exit_code == 0, 'both run: ${w.output} ${o.output}'
	assert o.output == w.output && o.output == 'abcdef', 'the executable answers as the walker: ${o.output} / ${w.output}'
}

// https://github.com/cx-home/cx-core-code/issues/268: a unit with an 'fcomp'
// site (a comprehension over columnar data: CCtx.col_comp, its AST and hole
// names held by the site) had no record — native_rec_line refused any site
// holding an AST but a literal's — so k-nucleotide's dna/1 (its take-while over
// a drop-while of the lines) was generated at every start (release 49bfa9bf5 +
// cnrec, box-2: 'rec miss dna/1: no record' + 'gen dna/1' under
// CX_NATIVE_TRACE=1). The record now names the site's node by its place in the
// unit's own tree, as a 'cn' site's, and the executable reads the AST and hole
// names off that node: dna/1 comes from its record, and the executable answers
// as the walker. The program is cx-examples' k-nucleotide (its comments left
// out), its input a small fasta.
fn test_k_nucleotide_dna_with_a_columnar_comprehension_links_from_its_record() {
	if !pr_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-native-par-rec-kn-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'kn.cx'), "[?lib 'cx-stdlib/strings' as=str]

[?const wanted ('GGT', 'GGTA', 'GGTATT', 'GGTATTTTAATT', 'GGTATTTTAATTTATAGT')]

[?def dna (\$lines)
  [\$str:upper [\$str:join [?take-while [?drop 1 [?drop-while \$lines [using [?fn (\$l) [not [\$str:starts-with \$l '>THREE']]]]]]
                                      [using [?fn (\$l) [not [\$str:starts-with \$l '>']]]]]
                         '']]]

[?def frequency-table (\$dna \$k)
  [?let [= \$total [+ [- [\$str:length \$dna] \$k] 1]]
        [= \$lines [?for [in \$m [\$str:windows \$dna \$k]] [group-by \$m] [order-by \$count desc \$m desc]
                    [yield [\$str:format \"{} {:.3f}\\n\" (\$m, [/ [* 100 \$count] \$total])]]]]
    [\$concat [\$str:join \$lines ''] \"\\n\"]]]

[?def occurrences (\$dna \$s)
  [?let [= \$n [\$count [?for [in \$m [\$str:windows \$dna [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
    [?str \"{\$n}\\t{\$s}\\n\"]]]

[?def main-lines scope=public (\$lines)
  [?let [= \$dna [\$dna \$lines]]
    [\$str:join [?map (1, 2, [?splice \$wanted])
                 [using [?fn (\$job) [?match \$job
                                      [case _::int [\$frequency-table \$dna \$job]]
                                      [else [\$occurrences \$dna \$job]]]]]
                 [par]]
               '']]]

[?def main scope=public (\$fasta)
  [\$main-lines [\$str:split-lines \$fasta]]]
") or { panic(err) }
	os.write_file(os.join_path(dir, 'kn.run.cx'), "[?lib './kn.cx' as=s]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?do [\$io:write-file \"/dev/stdout\" [\$s:main-lines [\$io:line-iter [\$io:open \"/dev/stdin\" \"r\"]]]]
     [\$env:exit 0]]
") or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'in.txt'), '>ONE\nAAAA\n>THREE\nggtattttaatttatagtacgt\nGGTACC\n>FOUR\nCC\n') or {
		panic(err)
	}
	cx := testenv.cx_bin()
	b := pr_run(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all kn.run.cx -o out -- < in.txt')
	assert b.exit_code == 0, 'kn builds --native: ${b.output}'
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out < in.txt')
	assert r.exit_code == 0, 'kn runs: ${r.output}'
	dg := pr_gens(r.output).filter(it.starts_with('cx-native: gen dna/'))
	println('native_par_rec: k-nucleotide dna — ${dg.len} generated')
	assert dg.len == 0, 'dna was generated at run time: ${r.output.split_into_lines().filter(it.contains('dna/')).join(' | ')}'
	w := pr_run(dir, '${os.quoted_path(cx)} --allow-all kn.run.cx < in.txt')
	o := pr_run(dir, './out < in.txt')
	assert w.exit_code == 0 && o.exit_code == 0, 'both run: ${w.output} ${o.output}'
	assert o.output == w.output && o.output.starts_with('T '), 'the executable answers as the walker: ${o.output} / ${w.output}'
}

// https://github.com/cx-home/cx-core-code/issues/268: a lazy [par] site's fill
// generated its unit again through every try native_gen_q makes (the first,
// refused at the [par] map beside an effect; then with the serial native loop
// as the map's fallback, g_native_gen_nohost) — binary-trees' top-level form
// twice, regex-redux' three times, at the site's first ask: at idle each
// generation is ~10 M instructions of the executable's start (box-2, release
// a57b7e22e + anonseed-r1: binary-trees N=1 33 M instructions retired vs
// fasta's 22.7 M). The record now carries the switches the training run's
// generation answered under (G<n>;), and the fill makes that one try first:
// one generation ('lazy sites of <key>: one try (switches <n>) answered'), the
// site filled, the answers the walker's.
fn test_a_lazy_par_fill_generates_its_unit_once_with_the_recorded_switches() {
	if !pr_kit() {
		return
	}
	dir := pr_build_env('binary-trees', '10', 'CX_NATIVE_MAP_PAR_MIN=2')
	defer {
		os.rmdir_all(dir) or {}
	}
	// the fill path: under CX_NATIVE_PARWREC=0 (the A/B arm), since a site
	// whose record names its worker links it with no fill (the worker-key tests)
	r := pr_run(dir, 'CX_NATIVE_PARWREC=0 CX_NATIVE_MAP_PAR_MIN=2 CX_NATIVE_TRACE=1 ./out 12')
	assert r.exit_code == 0, 'binary-trees runs at N=12: ${r.output}'
	lines := r.output.split_into_lines()
	tries := lines.filter(it.contains('effect unit hosts'))
	println('native_par_rec: binary-trees fill — ${tries.len} generation(s) of the form')
	assert lines.any(it.contains(': one try (switches ') && it.ends_with(' answered')), 'the fill made the recorded try: ${lines.filter(it.contains('lazy sites') || it.contains('[par]')).join(' | ')}'
	assert tries.len == 1, 'the form generated ${tries.len} times at the fill: ${tries.join(' | ')}'
	assert lines.filter(it.contains('[par] sites of ') && it.ends_with(' 1 filled')).len == 1, 'the site filled once'
	cx := testenv.cx_bin()
	for n in ['12', '14'] {
		o := pr_run(dir, 'CX_NATIVE_MAP_PAR_MIN=2 ./out ${n}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all binary-trees.run.cx ${n}')
		assert o.exit_code == 0 && w.exit_code == 0, 'both run at N=${n}'
		assert o.output == w.output, 'N=${n} answers as the walker'
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: a lazy [par] site's first
// ask generated its unit again (native_lazy_gen) and then the site's worker
// source, only to hash that source into the key of a worker the image already
// holds — binary-trees at N=1 (its map of 2 items on 2 workers): 31.8 M
// instructions retired at start-up against fasta's 22.8 M and the Go twin's
// 20.4 M (box-2, core genflags 9798dcb1). The training run now writes, beside
// the record's site count, each built worker's key and answer kind (W<i>,<key>,
// <ptr>; — a site whose worker makes no host call): the first ask links the
// worker by that key, no unit and no worker source generated, and the
// executable answers as the walker and the CX_NATIVE_PARREC=0 arm.
fn test_a_par_site_links_its_worker_from_the_record_with_nothing_generated() {
	if !pr_kit() {
		return
	}
	dir := pr_build('binary-trees', '10')
	defer {
		os.rmdir_all(dir) or {}
	}
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out 1')
	assert r.exit_code == 0, 'binary-trees runs at N=1: ${r.output}'
	lines := r.output.split_into_lines()
	par := lines.filter(it.contains('[par]') || it.contains('lazy sites') || it.contains('effect unit hosts'))
	println('native_par_rec: binary-trees N=1 — ${par.join(' | ')}')
	assert lines.any(it.contains('native [par] loop')), 'the map ran on native workers at N=1: ${par.join(' | ')}'
	assert lines.any(it.contains('[par] site ') && it.contains('its worker linked from the record')), 'the site linked its worker by the recorded key: ${par.join(' | ')}'
	assert !lines.any(it.contains('effect unit hosts')), 'no unit generated at the first ask: ${par.join(' | ')}'
	assert !lines.any(it.contains('[par] sites of ') && it.contains(' filled')), 'no lazy fill: ${par.join(' | ')}'
	assert !lines.any(it.contains('map as a native [par] loop')), 'no worker source generated: ${par.join(' | ')}'
	assert pr_gens(r.output).len == 0, 'no unit source generated: ${pr_gens(r.output).join(' | ')}'
	cx := testenv.cx_bin()
	for n in ['1', '12'] {
		o := pr_run(dir, './out ${n}')
		a := pr_run(dir, 'CX_NATIVE_PARREC=0 ./out ${n}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all binary-trees.run.cx ${n}')
		assert o.exit_code == 0 && a.exit_code == 0 && w.exit_code == 0, 'all run at N=${n}'
		assert o.output == a.output && o.output == w.output, 'N=${n} answers as the A/B arm and the walker'
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: regex-redux' [par] map
// (re:compile and re:find-all of each variant) has a worker that makes host
// calls, so its record named no worker and the site's first ask generated the
// unit again and the worker's source (regex-redux idle 44.2 M instructions
// retired vs the Go twin's 27 M, box-2, genflags 9798dcb1). The worker's host
// sites now ride its W entry (Y<n>;, the H block's form, named against the
// unit's scope): the first ask links the worker with its host sites, nothing
// generated, and the executable answers as the walker and the
// CX_NATIVE_PARREC=0 arm.
fn test_a_par_worker_with_host_sites_links_from_the_record_with_nothing_generated() {
	if !pr_kit() {
		return
	}
	cx := testenv.cx_bin()
	game := os.join_path(@VMODROOT, '..', 'bench', 'game')
	dir := os.join_path(os.temp_dir(), 'cx-native-par-rec-rr-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.cp(os.join_path(game, 'regex-redux.cx'), os.join_path(dir, 'regex-redux.cx')) or { panic(err) }
	// the program as the game runs it: the fasta text on stdin (bench/game's
	// regex-redux.run.cx makes its input in-process and does not build
	// --native-only: its top-level form runs on the walker)
	os.write_file(os.join_path(dir, 'rr.run.cx'), "[?lib './regex-redux.cx' as=s]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?do [\$io:write-file \"/dev/stdout\" [\$s:main [\$io:read-file \"/dev/stdin\"]]]
     [\$env:exit 0]]
") or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'a.fa'), '>ONE Homo sapiens alu\nagggtaaacattgtttaccctGGTACCaggtaaa\n>TWO IUB\ntHaNtaNDcaNHaDSWaSagggtaaa\n') or {
		panic(err)
	}
	os.write_file(os.join_path(dir, 'b.fa'), '>ONE\ntttaccctagggtaaacgggtaaatttacccaaaggtaaatttaccag\n>THREE\naggcgtaaatttaccgtatHaNt\n') or {
		panic(err)
	}
	b := pr_run(dir, '${os.quoted_path(cx)} build --native --native-only --allow-all rr.run.cx -o out -- < a.fa')
	assert b.exit_code == 0, 'regex-redux builds --native: ${b.output}'
	r := pr_run(dir, 'CX_NATIVE_TRACE=1 ./out < b.fa')
	assert r.exit_code == 0, 'regex-redux runs: ${r.output}'
	lines := r.output.split_into_lines()
	par := lines.filter(it.contains('[par]') || it.contains('lazy sites') || it.contains('effect unit hosts'))
	println('native_par_rec: regex-redux — ${par.join(' | ')}')
	assert lines.any(it.contains('native [par] loop with ') && it.contains(' host site(s) per worker')), 'the map ran on native workers with host sites: ${par.join(' | ')}'
	assert lines.any(it.contains('[par] site ') && it.contains('its worker linked from the record')), 'the site linked its worker by the recorded key: ${par.join(' | ')}'
	assert !lines.any(it.contains('[par] sites of ') && it.contains(' filled')), 'no lazy fill: ${par.join(' | ')}'
	assert !lines.any(it.contains('map as a native [par] loop')), 'no worker source generated: ${par.join(' | ')}'
	assert pr_gens(r.output).len == 0, 'no unit source generated: ${pr_gens(r.output).join(' | ')}'
	for inp in ['a.fa', 'b.fa'] {
		o := pr_run(dir, './out < ${inp}')
		a := pr_run(dir, 'CX_NATIVE_PARREC=0 ./out < ${inp}')
		w := pr_run(dir, '${os.quoted_path(cx)} --allow-all rr.run.cx < ${inp}')
		assert o.exit_code == 0 && a.exit_code == 0 && w.exit_code == 0, 'all run on ${inp}'
		assert o.output == a.output && o.output == w.output, '${inp} answers as the A/B arm and the walker: ${o.output} / ${w.output}'
	}
}
