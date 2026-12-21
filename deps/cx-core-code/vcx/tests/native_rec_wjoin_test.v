module main

import os
import testenv

// native_rec_wjoin_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// a unit that holds a write of joined chunks written in place links from its
// record. That write is ONE 'eff' host site that names its slice, chunks and
// join defs in the site's jname (gen_wjoin, cx-private#2052), and a record
// refused every site with a jname: the unit had no record, so OUT generated
// it at its first call — the generator's text and stack in a program that
// should only link (cx-examples' reverse-complement at f3b0112, whose top-level
// form holds that write: idle RSS 8,704 KB against 4,272 KB for the program
// before the port, box-2 arm64; `cx-native: rec miss /0: no record for …`).

const rw_line60 = 'ACGTTGCAACGGTTAACCGGTTAAACCCGGGTTTAAACCCGGGTTTACGTACGTACGTAC'

const rw_prog = '[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/env\' as=env]
[?def put impure (\$out \$mine \$from \$len)
  [?let [= \$w [\$io:write-string \$out [\$str:join [\$str:chunks [\$str:slice [\$str:translate [\$str:reverse [\$str:replace \$mine "\\n" \'\']] \'ACGT\' \'TGCA\'] \$from \$len] 60] "\\n"]]]
    [\$io:write-string \$out "|"]]]
[?def main impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
        [= \$mine [\$str-repeat "${rw_line60}\\n" \$n]]
        [= \$len [* \$n 60]]
        [= \$w [\$put \$out \$mine 1 \$len]]
        [= \$w2 [\$put \$out \$mine 61 [- \$len 120]]]
        [= \$c [\$io:close \$out]]
    \$len]]
[?let [= \$a [\$env:argv]]
  [?do [\$env:write-line [?str "{[\$main [\$nth \$a 2] [\$str:to-int [\$nth \$a 3]]]}"]]
       [\$env:exit 0]]]
'

fn test_a_unit_with_a_write_of_joined_chunks_links_from_its_record() {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	cx := os.quoted_path(testenv.cx_bin())
	dir := os.join_path(os.temp_dir(), 'cx-rec-wjoin-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	q := os.quoted_path(dir)
	os.write_file(os.join_path(dir, 'run.cx'), rw_prog) or { panic(err) }
	src := os.execute('cd ${q} && env HOME=${q} ${cx} --allow-all run.cx src.txt 40')
	assert src.exit_code == 0 && src.output.trim_space() == '2400', 'the source run: ${src.output}'
	want := os.read_file(os.join_path(dir, 'src.txt')) or { panic(err) }
	assert want.len > 2400
	b := os.execute('cd ${q} && env HOME=${q} ${cx} build --native --allow-all run.cx -o p -- train.txt 40')
	assert b.exit_code == 0, 'the program builds --native: ${b.output}'
	r := os.execute('cd ${q} && env HOME=${q} CX_NATIVE_TRACE=1 ./p out.txt 40 2>err.txt')
	err := os.read_file(os.join_path(dir, 'err.txt')) or { '' }
	assert r.exit_code == 0 && r.output.trim_space() == '2400', 'OUT runs: ${r.output} ${err}'
	assert (os.read_file(os.join_path(dir, 'out.txt')) or { '' }) == want, 'OUT writes the source run\'s bytes'
	lines := err.split_into_lines().filter(it.starts_with('cx-native: '))
	println('native_rec_wjoin: ${lines.filter(it.contains('rec ') || it.contains(': gen ')
		|| it.contains('linked') || it.contains('joined chunks'))}')
	assert lines.any(it.contains('a write of joined chunks in place')), 'the write runs as the one fused site: ${lines}'
	miss := lines.filter(it.contains('rec miss'))
	assert miss.len == 0, 'a unit of the program has no record and is generated at its first call: ${miss}'
	assert !lines.any(it.starts_with('cx-native: gen ')), 'OUT generates no unit: ${lines.filter(it.starts_with('cx-native: gen '))}'
	// the A/B arm: with no records OUT generates the unit and writes the same bytes
	r0 := os.execute('cd ${q} && env HOME=${q} CX_NATIVE_RECS=0 CX_NATIVE_TRACE=1 ./p out0.txt 40 2>err0.txt')
	err0 := os.read_file(os.join_path(dir, 'err0.txt')) or { '' }
	assert r0.exit_code == 0, 'OUT runs under CX_NATIVE_RECS=0: ${r0.output} ${err0}'
	assert (os.read_file(os.join_path(dir, 'out0.txt')) or { '' }) == want
	assert err0.contains('cx-native: gen '), 'CX_NATIVE_RECS=0 generates'
}
