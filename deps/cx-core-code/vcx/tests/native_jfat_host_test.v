module main

import os
import testenv

// native_jfat_host_test.v — a [$concat A… [$str:join [$re:find-all-text RX S]
// SEP] LIT…] in a native unit is ONE 'jfat' host site: the walker's fused
// join (exec_concat_jfat, cx-examples#249) writes each match's text into the
// concat's buffer as it is found (cx-private#2052: reverse-complement's
// `reversed` ran the join natively over a find-all-text host that made every
// one of 2,080,000 lines a member, then copied them twice). The answer is
// the walker's, the run stays native (no bail, no refusal, no node of the
// compiled tree run for want of an arm), and the generated C carries the
// site's mark.

const native_jfat_program = "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/strings' as=str]
[?const section [\$re:compile \"(>[^\\n]*)\\n([^>]*)\"]]
[?const line [\$re:compile '.{1,5}']]
[?def reversed (\$s)
  [?let [= \$letters [\$str:translate [\$str:reverse [\$str:replace [\$re:group \$s 2] \"\\n\" '']] 'ACGT' 'TGCA']]
    [\$concat [\$re:group \$s 1] \"\\n\" [\$str:join [\$re:find-all-text \$line \$letters] \"\\n\"] \"\\n\"]]]
[?def main (\$fasta)
  [\$str:join [?for [in \$s [\$re:find-all \$section \$fasta]] [yield [\$reversed \$s]]] '']]
[?for [in \$k (1, 1, 1, 3)] [yield [\$main [\$str:repeat \">ONE a\\nACGTACGTAC\\nGGT\\n>TWO b\\nTTTACG\\n\" \$k]]]]
"

fn njf_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_concat_over_a_fused_join_is_one_host_site() {
	dir := os.join_path(os.temp_dir(), 'cx_njf_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'jf.cx')
	os.write_file(file, native_jfat_program) or { panic(err) }
	walker := njf_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	// ONE: ACGTACGTACGGT reversed and complemented = ACCGTACGTACGT, in lines
	// of 5 (ACCGT ACGTA CGT); TWO: TTTACG -> CGTAAA (CGTAA A)
	assert walker.output.contains('ACCGT') && walker.output.contains('ACGTA')
		&& walker.output.contains('CGTAA'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := njf_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1', file)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'main never answered natively: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: refused') || it.starts_with('cx-native: bail')
		|| it.starts_with('cx-native: fell back'))
	assert left.len == 0, 'the run left native code: ${left}'
	assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut marks := 0
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			src := os.read_file(os.join_path(cdir, f)) or { '' }
			marks += src.count('/* cxn jfat */')
		}
	}
	assert marks >= 1, 'the concat over the fused join was not one host site: ${native.output}'
}
