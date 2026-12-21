module main

import os
import testenv

// native_given_drop_test.v — https://github.com/cx-home/cx-private/issues/2052
// clause 1 (reverse-complement's memory, OUT 211 MB vs Go 162 MB at 25 MB of
// input): a host site's answer (a text) stays in its call's given map — the
// node its native copy came from — until the native call returns, so
// reversed's chain [$str:translate [$str:reverse [$str:replace [$re:group …]]]]
// held every step's text of a section at once. A text a host site answers
// that native code reads only as the argument of the next host site (at the
// same loop depth) is forgotten from the given map once that site's call has
// read it: under CX_NATIVE_TRACE the run names each such drop
// ('cx-native: given dropped at host N'), and the answer is the walker's.

fn ngd_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// ngd_check: SRC built --native-only answers the walker's answer under
// CX_NATIVE_STRICT=list with no fallback, and the trace names at least MIN
// given drops
fn ngd_check(name string, src string, min int) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-ngd-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	if !ngd_kit() {
		return
	}
	out := os.join_path(dir, name)
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	errf := os.join_path(dir, 'run.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
	trace := os.read_file(errf) or { '' }
	assert run.exit_code == 0, '${name} strict run: ${run.output} ${trace}'
	assert !trace.contains('fell back'), '${name} strict run fell back: ${trace}'
	assert run.output.trim_space() == walker.output.trim_space(), '${name} native ${run.output} vs walker ${walker.output}'
	drops := trace.split_into_lines().filter(it.starts_with('cx-native: given dropped at host ')).len
	assert drops >= min, '${name}: ${drops} given drops (want >= ${min}): ${trace}'
}

const ngd_head = "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/strings' as=str]
"

// a chain of three host sites: per section, replace -> reverse -> translate,
// each step's text read once by the next — two drops a section, two sections
// (FROM and TO are parameters here: with literals the three calls are ONE host
// site, the case below)
fn test_a_chain_of_host_texts_drops_each_step() {
	ngd_check('chain of three', ngd_head + '[?const section [\$re:compile "(>[^\\n]*)\\n([^>]*)"]]
[?const line [\$re:compile ".{1,4}"]]
[?def reversed (\$s \$from \$to)
  [?let [= \$letters [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$s 2] "\\n" ""]] \$from \$to]]
    [\$concat [\$re:group \$s 1] "\\n" [\$str:join [\$re:find-all-text \$line \$letters] "\\n"] "\\n"]]]
[?def main (\$fasta) [\$str:join [?for [in \$s [\$re:find-all \$section \$fasta]] [yield [\$reversed \$s "ACGTacgt" "TGCATGCA"]]] ""]]
[\$main ">ONE x\\nACGTTG\\nCA\\n>TWO y\\nGGACT\\n"]
', 4)
}

// reverse-complement's shape, FROM and TO literals: the translate over the
// reverse over the replace is ONE host site (native_fstr_host_test.v) — no
// step's text exists to hold; the group's text it reads is dropped once read,
// one drop a section, two sections
fn test_the_chain_written_in_place_drops_its_subject() {
	ngd_check('chain', ngd_head + '[?const section [\$re:compile "(>[^\\n]*)\\n([^>]*)"]]
[?const line [\$re:compile ".{1,4}"]]
[?def reversed (\$s)
  [?let [= \$letters [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$s 2] "\\n" ""]] "ACGTacgt" "TGCATGCA"]]
    [\$concat [\$re:group \$s 1] "\\n" [\$str:join [\$re:find-all-text \$line \$letters] "\\n"] "\\n"]]]
[?def main (\$fasta) [\$str:join [?for [in \$s [\$re:find-all \$section \$fasta]] [yield [\$reversed \$s]]] ""]]
[\$main ">ONE x\\nACGTTG\\nCA\\n>TWO y\\nGGACT\\n"]
', 2)
}

// a text read twice (a [?let] slot read by two host sites) is never dropped
// at the first: both reads answer the walker's text
fn test_a_text_read_twice_is_kept() {
	ngd_check('twice', ngd_head + '[?def f (\$s)
  [?let [= \$t [\$str:replace \$s "a" "b"]]
    [\$concat [\$str:reverse \$t] "-" [\$str:upper \$t]]]]
[?def main (\$xs) [\$str:join [?for [in \$x \$xs] [yield [\$f \$x]]] ","]]
[\$main ("abca", "aab")]
', 0)
}

// https://github.com/cx-home/cx-core-code/issues/360: a text a host site
// answers that native code reads only as an operand of [$concat] (a copy),
// outside any loop, is forgotten once copied — the 'marked' program's input
// is built so ([$sec]'s [$str-repeat] answers), and the top-level form is one
// native call: the given map held all three to the end (native 39 MB vs the
// release walker's 29). One drop a [$sec] call, two calls
fn test_a_host_text_copied_by_concat_is_dropped() {
	ngd_check('concat', '[?def sec (\$h \$n) [\$concat ">" \$h "\\n" [\$str-repeat "GATTACA\\n" \$n]]]
[\$str-length [\$concat [\$sec "ONE" 3] [\$sec "TWO" 4]]]
', 2)
}

// ngd_dense: the collector's own levers, set so it collects every megabyte or
// 5 % of the marked set, whichever is more (VGC_NEXT_GC_MB pins the headroom,
// the two percents are the terms that grow it with the marked set) — a run's
// largest marked row is then its peak, not the row the pacer happened to take
const ngd_dense = 'VGC_NEXT_GC_MB=1 VGC_ONE_THREAD_PCT=5 VGC_LARGE_NOSCAN_PCT=5'

// ngd_marked: the largest set the collector marked in a run of CMD under
// ngd_dense (each '[gc N] marked=<M>MB' line under VGC_GCTRACE=1), in MB, and
// the number of those lines; -1 when no cycle ran
fn ngd_marked(cmd string) (int, int, string) {
	r := os.execute('env VGC_GCTRACE=1 ${ngd_dense} ${cmd} 2>&1 >/dev/null')
	mut m := -1
	mut n := 0
	for l in r.output.split_into_lines() {
		if l.starts_with('[gc ') && l.contains(' marked=') {
			n++
			v := l.all_after(' marked=').all_before('MB').int()
			if v > m {
				m = v
			}
		}
	}
	return m, n, r.output
}

// https://github.com/cx-home/cx-private/issues/2052 clause 1: a forgotten given
// node is unreachable — the chain's texts of a section go once read, so the
// native run marks no more than the walker's run over the same sections (25 MB
// reverse-complement: native marked 109 MB with or without the drops, the walker
// peaks at 84 MB in all). Three sections of 2, 3 and 5 MB, built in the program
//
// https://github.com/cx-home/cx-private/issues/2119: both runs are sampled
// densely (ngd_dense) and native's largest marked row is held within 7 MB of the
// walker's. Read where the pacer fell, the walker's largest row was 25 MB or
// 28-34 by where its last collection came, and native's 39 passed or failed on
// that alone (box-p p6f/gd3.rc; red in a parallel suite on box-1, 39 vs 25);
// and a slot of native_host_closure's frame that kept each section's dropped
// text (+2 / +3 / +5 MB) read 39, as the fixed tree, on the runs whose last
// collection came early. Sampled densely (box-p p6f/gd8.rc, three runs a side):
// walker 34 MB over 28 collections, native 39 over 13, and 44 with that slot
// held — gaps of 5 and 10 MB in whole-megabyte rows: 7 is two rows over the one
// and three under the other, and never over the bound it replaces (walker x
// 1.25 + 4)
//
// https://github.com/cx-home/cx-core-code/issues/360: the graded binary is the
// native executable the kit next to testenv.cx_bin() links; the walker's run
// is that cx's (cx-dev when the build folder holds one, else cx) and the
// message names it. The walker peaks at 34 MB on cx-dev and 29 on the release
// cx; native read 39 on both — red on the release cx alone (gap 10) — because
// [$sec]'s three [$str-repeat] answers stayed in the one native call's given
// map. Forgotten once [$concat] copies them, native reads ~29 MB on either,
// within 7 of both walkers
fn test_dropped_texts_are_not_marked() {
	if !ngd_kit() {
		return
	}
	cx := testenv.cx_bin()
	name := 'marked'
	dir := os.join_path(os.temp_dir(), 'cx-ngd-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, ngd_head + '[?const section [\$re:compile "(>[^\\n]*)\\n([^>]*)"]]
[?const line [\$re:compile ".{1,60}"]]
[?def reversed (\$s)
  [?let [= \$letters [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$s 2] "\\n" ""]] "ACGTacgt" "TGCATGCA"]]
    [\$concat [\$re:group \$s 1] "\\n" [\$str:join [\$re:find-all-text \$line \$letters] "\\n"] "\\n"]]]
[?def main (\$fasta) [\$str:join [?for [in \$s [\$re:find-all \$section \$fasta]] [yield [\$reversed \$s]]] ""]]
[?def sec (\$h \$n) [\$concat ">" \$h "\\n" [\$str-repeat "GATTACAACGTTGCA\\n" \$n]]]
[\$str-length [\$main [\$concat [\$sec "ONE" 131072] [\$sec "TWO" 196608] [\$sec "THREE" 327680]]]]
') or {
		panic(err)
	}
	out := os.join_path(dir, name)
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	wm, wn, wt := ngd_marked('${hd} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	nm, nn, nt := ngd_marked('${hd} CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	assert wm > 0 && nm > 0, '${name}: no collection ran (walker ${wt}, native ${nt})'
	// the sampling took: by its own pacing the walker collects 9 times here and native 7
	assert wn >= 20 && nn >= 10, '${name}: not sampled densely — walker ${wn} collections (want >= 20), native ${nn} (want >= 10) under ${ngd_dense}: ${wt} ${nt}'
	old := wm + wm / 4 + 4
	bound := if wm + 7 < old { wm + 7 } else { old }
	assert nm <= bound, '${name}: native marked ${nm} MB vs walker ${wm} MB of ${cx} (want <= walker + 7, and never over walker x 1.25 + 4), ${nn} and ${wn} collections: ${nt}'
}
