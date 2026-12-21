module main

import os
import testenv

// native_fstr_host_test.v — `[$str:translate [$str:reverse [$str:replace S F T]] FROM TO]`
// written in place in a native unit is ONE host site (the mark `/* cxn fstr */`): the
// replace's new text is reversed and translated in its own buffer, as the compiled tree
// does for the same shape (exec_fstr_translate, cx-examples#249). The three verbs were
// three host sites, each answering a new text: reverse-complement's streaming port made
// three 1 MiB texts a chunk where one is enough
// (https://github.com/cx-home/cx-private/issues/2052). The answers are the walker's for
// every subject — ASCII with and without the replaced text (the subject itself is never
// written), a CR LF, a text past ASCII, the empty text — and the run stays native.

const native_fstr_program = "[?lib 'cx-stdlib/strings' as=str]
[?def rc (\$mine)
  [\$str:translate [\$str:reverse [\$str:replace \$mine \"\\n\" '']] 'ACGTacgt' 'TGCATGCA']]
[?def both (\$s) [\$concat [\$rc \$s] '|' \$s]]
[?def main (\$k)
  [\$str:join ([\$both [\$str:repeat \"ACGTACgtNNacgtTTGAC\\nGGn\\n\" \$k]],
              [\$both [\$str:repeat 'ACGTTTGGACCAnnACGTA' \$k]],
              [\$both [\$str:repeat \"AC\\r\\nGT\\n\" \$k]],
              [\$both [\$str:repeat \"ACé\\nGT\" \$k]],
              [\$both ''])
             ';']]
[?for [in \$k (1, 1, 1, 3, 7, 40)] [yield [\$main \$k]]]
"

fn nfs_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_translate_over_a_reverse_over_a_replace_is_one_host_site() {
	dir := os.join_path(os.temp_dir(), 'cx_nfs_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'fs.cx')
	os.write_file(file, native_fstr_program) or { panic(err) }
	walker := nfs_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	// ACGTACgtNNacgtTTGAC GGn without its newlines, reversed, complemented
	assert walker.output.contains('nCCGTCAAACGTNNACGTACGT|ACGTACgtNNacgtTTGAC'), walker.output
	compiled := nfs_run('CX_NATIVE=0', file)
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := nfs_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1',
		file)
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
			marks += src.count('/* cxn fstr */')
		}
	}
	assert marks >= 1, 'the translate over the reverse over the replace was not one host site: ${native.output}'
}
