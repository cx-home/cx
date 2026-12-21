module main

import os
import testenv

// native_par_list_source_test.v — cx-private#2121 (k-nucleotide at 25M: cx native
// 3.242 s wall on 3.22 CPU-s, one core, against Go #7's 0.774 s on ~14 cores;
// DESIGN-2121 slice S1). The port's seven reports are a [par] map over a list
// literal — (1, 2, [?splice $wanted]), two ints for the frequency tables and the
// five spliced sequences of a free const — answered straight into strings:join.
// gen_map_loop_or_par took a [par] map's source only as an int range, a slot's
// array or (for a body that calls a def through the evaluator) a free name, so
// the literal ran as the serial native loop: no 'native [par] loop' line, wall =
// CPU. A literal sequence the native subset builds as an array (its items
// computed once, before the map) is that array to the workers too.

fn npls_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// npls_check: SRC (a program that writes its answer to stdout) built
// --native-only answers the walker's answer byte for byte with no fallback,
// and under CX_NATIVE_TRACE its [par] map runs as the native parallel loop
// over ITEMS items (PAR) or not (!PAR)
fn npls_check(name string, src string, items int, par bool) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-npls-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	if !npls_kit() {
		return
	}
	out := os.join_path(dir, name)
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	errf := os.join_path(dir, 'run.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
	trace := os.read_file(errf) or { '' }
	assert run.exit_code == 0, '${name} strict run: ${run.output} ${trace}'
	assert !trace.contains('fell back'), '${name} strict run fell back: ${trace}'
	assert run.output == walker.output, '${name} native ${run.output} vs walker ${walker.output}'
	ran := trace.split_into_lines().any(it.starts_with('cx-native: native [par] loop, ${items} items on '))
	if par {
		assert ran, '${name}: the [par] map did not run as the native parallel loop: ${trace}'
	} else {
		assert !ran, '${name}: the [par] map ran as the native parallel loop: ${trace}'
	}
	// the off arm: the same cx builds OUT with CX_NATIVE_PAR_LIT=0 (a built
	// OUT links its units by their records, so the switch is read at the
	// build): the same answer, the serial native loop
	offb := os.join_path(dir, '${name}-off')
	bo := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} CX_NATIVE_PAR_LIT=0 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(offb)}")
	assert bo.exit_code == 0, '${name} off-arm build: ${bo.output}'
	off := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} CX_NATIVE_TRACE=1 ${os.quoted_path(offb)} 2>${os.quoted_path(errf)}")
	otrace := os.read_file(errf) or { '' }
	assert off.exit_code == 0, '${name} off arm: ${off.output} ${otrace}'
	assert off.output == walker.output, '${name} off arm ${off.output} vs walker ${walker.output}'
	assert !otrace.contains('cx-native: native [par] loop, '), '${name} off arm ran the parallel loop: ${otrace}'
}

// k-nucleotide.cx's reports (cx-examples, the card's port), on a small fasta
const npls_fasta = '>ONE x\\nacgt\\n>THREE y\\nggtattttaatttatagtggtaggtatt\\nggtaggtattttaatttatagtacgtac\\ngtacggtattttaattacgt\\n>FOUR z\\nacgt\\n'

const npls_reports = "[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/io' as=io]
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
"

// the port's own main-lines: the map over the literal (1, 2, [?splice $wanted])
// — ints and strings — as strings:join's argument
fn test_the_ports_par_map_over_a_list_literal_runs_on_workers() {
	npls_check('kn', npls_reports + "[?def main-lines (\$lines)
  [?let [= \$dna [\$dna \$lines]]
    [\$str:join [?map (1, 2, [?splice \$wanted])
                 [using [?fn (\$job) [?match \$job
                                      [case _::int [\$frequency-table \$dna \$job]]
                                      [else [\$occurrences \$dna \$job]]]]]
                 [par]]
               '']]]
[\$io:write-file '/dev/stdout' [\$main-lines [\$str:split-lines '${npls_fasta}']]]",
		7, true)
}

// the five sequences alone, the free const spliced into a literal
fn test_a_par_map_over_a_spliced_const_runs_on_workers() {
	npls_check('kn5', npls_reports + "[?def main-lines (\$lines)
  [?let [= \$dna [\$dna \$lines]]
    [\$str:join [?map ([?splice \$wanted]) [using [?fn (\$s) [\$occurrences \$dna \$s]]] [par]] '']]]
[\$io:write-file '/dev/stdout' [\$main-lines [\$str:split-lines '${npls_fasta}']]]",
		5, true)
}
