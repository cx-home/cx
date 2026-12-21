module main

import os
import testenv

// native_loop_opaque_state_test.v — https://github.com/cx-home/cx-private/issues/2052
// (reverse-complement's streaming port, handed to the compiled-tree coverage
// lever of https://github.com/cx-home/cx-private/issues/2047): a [?loop] in an
// impure def whose [continue] takes a field of an impure def's answer
// ($b.text / $b.last, the record [$read-block $in] answers) into a loop name
// that holds a string / a bool. The answer is opaque to native code, so the
// value was refused 'cont: value 1 o is not the loop name's s' and the def ran
// on the walker. An opaque value bound for a loop name of a scalar or string
// shape is read back in that shape (the 'id' host site): the loop is native.
// (read-block's own comprehension over an io line iterator is the next form.)

const nls_prog = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?const block 4]
[?def read-block impure (\$in)
  [?if [\$io:is-eof \$in] [then {text: '' last: true}] [else
    [?let [= \$ls [?for [in \$l [\$io:line-iter \$in]] [take \$block] [yield \$l]]] [= \$n [\$count \$ls]]
      {text: [?if [= \$n 0] [then ''] [else [\$concat [\$str:join \$ls \"\\n\"] \"\\n\"]]] last: [< \$n \$block]}]]]]
[?def tally scope=public impure (\$path)
  [?let [= \$in [\$io:open \$path \"r\"]]
    [?loop [= \$buf ''] [= \$n 0] [= \$eof false]
      [?if \$eof
        [then [break [\$concat [\$string \$n] \" \" [\$string [\$str:length \$buf]]]]]
        [else [?let [= \$b [\$read-block \$in]] [continue [\$concat \$buf \$b.text] [+ \$n 1] \$b.last]]]]]]]
[\$env:write-line [\$tally [\$nth [\$env:argv] 2]]]
"

fn test_a_loop_state_from_an_impure_answer_runs_native() {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nls-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'ls.cx')
	os.write_file(prog, nls_prog) or { panic(err) }
	txt := os.join_path(dir, 't.txt')
	mut lines := []string{}
	for i in 1 .. 11 {
		lines << 'l${i}'
	}
	os.write_file(txt, lines.join('\n') + '\n') or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(txt)}')
	assert walker.exit_code == 0, walker.output
	want := walker.output.split_into_lines()[0]
	assert want == '3 31', walker.output
	// built --native (read-block's own [?for] over [$io:line-iter …] with a
	// [take] is the next form: it has no compiled tree, so read-block runs
	// on the walker at an 'eff' site and is named): tally's loop is native —
	// the one fall named is read-block's, never the loop's [continue]
	out := os.join_path(dir, 'lsb')
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(txt)}")
	assert b.exit_code == 0, b.output
	errf := os.join_path(dir, 'strict.err')
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)} ${os.quoted_path(txt)} 2>${os.quoted_path(errf)}")
	list := os.read_file(errf) or { '' }
	assert run.output.split_into_lines()[0] == want, 'native ${run.output} vs walker ${want}'
	assert !list.contains('cont: value'), 'the loop refused at its continue: ${list}'
	assert !list.contains('fell back at tally'), 'tally fell back: ${list}'
	assert list.contains('fell back at read-block'), 'read-block not named: ${list}'
}
