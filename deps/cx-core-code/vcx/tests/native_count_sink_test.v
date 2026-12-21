module main

import os
import testenv

// native_count_sink_test.v — cx-private#2121 (k-nucleotide at 25M, DESIGN-2121
// slice S3): occurrences is [$count [?for [in $m [$str:windows $dna K]] [where
// [= $m $s]] [yield $m]]]. The comprehension kept every matching window — a
// header copied at the yield and an item word — only for the count to read the
// items' number: 74.7 MB of arena at 25M (GGT's 1,471,758 matches 50 MB of it),
// the peak RSS 227.8 MB against Go #7's 174.1. A [$count …] whose yield is a
// slot's native value counts each yield and keeps nothing: the arena's
// high-water is the same over 1,000,000 matches as over none.

fn ncs_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const ncs_prog = "[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?def occurrences (\$dna \$s)
  [?let [= \$n [\$count [?for [in \$m [\$str:windows \$dna [\$str:length \$s]]] [where [= \$m \$s]] [yield \$m]]]]
    [?str \"{\$n}\\t{\$s}\\n\"]]]
[?def main (\$s) [\$occurrences [\$str:repeat 'A' 1000002] \$s]]
[?do [\$io:write-file '/dev/stdout' [\$main [\$env:var 'NCS_S']]] [\$env:exit 0]]
"

// ncs_run: OUT under CX_NATIVE_TRACE with NCS_S=S: its answer and the
// largest 'arena high-water' it traces (0 when none)
fn ncs_run(out string, hd string, s string, extra string) (string, i64) {
	errf := '${out}.${s}.err'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' ${hd} NCS_S=${s} ${extra} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
	trace := os.read_file(errf) or { '' }
	assert r.exit_code == 0, 'run ${s}: ${r.output} ${trace}'
	assert !trace.contains('fell back'), 'run ${s} fell back: ${trace}'
	// no line: the arena never passed its first chunk (native_chunk)
	mut hw := i64(0)
	for l in trace.split_into_lines() {
		if l.starts_with('cx-native: arena high-water ') {
			v := l.all_after('high-water ').all_before(' ').i64()
			if v > hw {
				hw = v
			}
		}
	}
	return r.output, hw
}

fn test_a_count_of_a_million_matching_windows_keeps_no_item() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-ncs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'occ.cx')
	os.write_file(prog, ncs_prog) or { panic(err) }
	walker := os.execute('env NCS_S=AAA CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, 'walker: ${walker.output}'
	assert walker.output == '1000000\tAAA\n', walker.output
	if !ncs_kit() {
		return
	}
	out := os.join_path(dir, 'occ')
	hd := 'env HOME=${os.quoted_path(dir)}'
	b := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} NCS_S=AAA ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '--native-only build: ${b.output}'
	assert !b.output.contains('fell back'), 'fell back: ${b.output}'
	many, hmany := ncs_run(out, hd, 'AAA', '')
	none_, hnone := ncs_run(out, hd, 'CCC', '')
	assert many == walker.output, 'native ${many} vs walker ${walker.output}'
	assert none_ == '0\tCCC\n', none_
	// flat: a million matches add under 1 MB (the kept items were ~24 B each)
	assert hmany - hnone < 1048576, 'the count kept its matches: high-water ${hmany} B over 1,000,000 matches vs ${hnone} B over none'
	// the off arm: the same cx builds OUT with CX_NATIVE_COUNT_SINK=0 (the
	// switch is read at the build): the items kept, the same answer
	offb := '${out}-off'
	bo := os.execute("perl -e 'alarm 600; exec @ARGV' ${hd} NCS_S=AAA CX_NATIVE_COUNT_SINK=0 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(offb)}")
	assert bo.exit_code == 0, 'off-arm build: ${bo.output}'
	off, hoff := ncs_run(offb, hd, 'AAA', '')
	assert off == walker.output, 'off arm ${off}'
	assert hoff - hnone >= 1048576, 'the off arm kept no items: ${hoff} vs ${hnone}'
}
