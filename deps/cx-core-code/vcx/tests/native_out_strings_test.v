module main

import os
import testenv

// native_out_strings_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: peak 1.16 of
// Go's with the kit's own link order and a round's release that allocates nothing; bar 1.05). What a built program
// still holds over Go's is its own image's pages, and two kinds of them lie a few bytes to a page:
//
//   - string literals. A built program reads few of its image's at its start — fasta's 963 of them, 38 KB of the
//     312 KB the image holds (map keys hashed as the constants initialise, builtin names compared; counted by
//     address, a single-step read of every load from __TEXT,__cstring: 58,714 reads) — and the linker lays every
//     literal out where the kit's objects first name it, so the read ones lay on 18 of the section's 20 16 KB pages;
//   - globals. It touches 2,054 of at most 4 KB each at its start (55 KB of __DATA's 1.8 MB: constants the start
//     initialises, the collector's small tables), on 19 pages.
//
// Now the kit carries both, trained by `make kit-strings` on built programs (scripts/cli_order/strings_trace.c and
// data_trace.c): vcx/kit.strings.c, one never-called function that names the literals — `make cli-kit` compiles it
// (kit.strings.o) and `cx build` hands that object to the linker ahead of a built program's own, and ld64 keeps a
// literal at its first object's place (the cli's cli.strings.c, cx-examples#249, does the same for the cli) — and
// vcx/kit.data.order, the globals, which `cx build` appends to the order file it links with (data.order in the kit).
// fasta's built program at 1,000 letters, box-2 arm64 x3 equal: 5,168 KB resident -> 4,944 with both lists as trained
// on the floor and seven of the game's programs (1,542 literals, 2,380 globals), 4,848 with lists of its own reads
// alone (Go 4,300-4,460); this row's program 5,232 -> 5,088.
//
// The bars: the tree and the kit carry both lists; and a built program that imports strings, io and env and writes
// lines from native code peaks at least 96 KB resident under the same program linked without them
// (CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0) on 16 KB pages, the bound scaled by the page, and writes the same
// lines. Mach-O only, as the order file.

const out_strings_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?lib \x27cx-stdlib/io\x27 as=io]
[?lib \x27cx-stdlib/env\x27 as=env]
[?const text \x27abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\x27]
[?def lines impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io:write-string \$out [\$concat [\$str:slice \$text 1 [+ 1 [% \$i 60]]] "\\n"]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$lines "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]] [\$env:exit 0]]
'

fn out_strings_kit() string {
	return os.getenv_opt('CX_NATIVE_KIT') or {
		os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	}
}

fn out_strings_peak_kb(cmd string, runs int) i64 {
	mut least := i64(0)
	for _ in 0 .. runs {
		t := os.execute('/usr/bin/time -l ${cmd} 2>&1')
		assert t.exit_code == 0, t.output
		mut kb := i64(0)
		for line in t.output.split_into_lines() {
			l := line.trim_space()
			if l.contains('maximum resident set size') {
				kb = l.all_before(' ').i64() / 1024
			}
		}
		assert kb > 0, 'no peak resident set in ${t.output}'
		if least == 0 || kb < least {
			least = kb
		}
	}
	return least
}

fn test_the_tree_and_the_kit_carry_the_hot_literals_and_the_data_order() {
	$if !macos {
		println("skip: the literals' and the globals' places are ld64's")
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	if !os.exists(os.join_path(vcx, 'kit.order')) {
		println('skip: a cx outside its tree')
		return
	}
	list := os.join_path(vcx, 'kit.strings.c')
	assert os.exists(list), 'no vcx/kit.strings.c: a built program\'s link names no hot literals, and the literals its start reads lie where the kit\'s objects first name them — fasta\'s 963 on 18 of 20 pages (https://github.com/cx-home/cx-private/issues/2052)'
	lits := (os.read_lines(list) or { panic(err) }).filter(it.starts_with('X("') && it.ends_with('")'))
	assert lits.len > 500, 'vcx/kit.strings.c names ${lits.len} literals'
	data := os.join_path(vcx, 'kit.data.order')
	assert os.exists(data), 'no vcx/kit.data.order: the globals a built program touches at its start lie where the kit\'s objects define them — fasta\'s 2,054 on 19 pages'
	globals := (os.read_lines(data) or { panic(err) }).filter(it.starts_with('_'))
	assert globals.len > 500, 'vcx/kit.data.order names ${globals.len} globals'
	mk := os.read_file(os.join_path(vcx, 'Makefile')) or { panic(err) }
	assert mk.contains('\nkit-strings:'), 'vcx/Makefile has no kit-strings target: the two lists cannot be regenerated'
	assert mk.contains('CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0'), 'make kit-strings does not train on programs linked without the lists (a trace of packed literals reads short)'
	kit := out_strings_kit()
	assert os.exists(os.join_path(kit, 'kit.strings.o')), 'the kit ${kit} carries no kit.strings.o (make cli-kit compiles vcx/kit.strings.c beside libcx-cli.a)'
	assert os.exists(os.join_path(kit, 'data.order')), 'the kit ${kit} carries no data.order (make cli-kit copies vcx/kit.data.order beside libcx-cli.a)'
}

// The list names literals and keeps none: its one function is called by nothing and marked for no one, so the
// linker drops it and every literal only it names. A built program that can make no compiled def links no part of
// the native generator (cx-private#2008, cli_umbrella_test) — and the generator's C text is among the literals
// the training's programs read. (The list's function was `used` at first: every built program then carried all
// 1,542 literals, 33 KB, the generator's text among them — cli_umbrella_test's 'hello OUT links the native
// generator', box-2 20:30 11-28 on cx-core-code 3bea9cbd.)
fn test_the_kit_s_literal_list_keeps_no_literal_in_a_program_that_reads_none_of_it() {
	$if !macos {
		println("skip: the literals' places are ld64's")
		return
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nosk_${os.getpid()}')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'hello.cx')
	os.write_file(prog, '[+ 1 2]') or { panic(err) }
	with_list := os.join_path(dir, 'hello_list')
	without := os.join_path(dir, 'hello_plain')
	bl := os.execute('HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(with_list)} 2>&1')
	assert bl.exit_code == 0, 'cx build failed: ${bl.output}'
	bp := os.execute('HOME=${os.quoted_path(home)} CX_NATIVE_STRINGS=0 ${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(without)} 2>&1')
	assert bp.exit_code == 0, 'cx build (CX_NATIVE_STRINGS=0) failed: ${bp.output}'
	assert os.execute(with_list).output.trim_space() == '3'
	// a line of the C the generator writes for every def (native_gen_q): one of the list's literals
	mark := 'static inline uint64_t cxn_u(double d)'
	assert !(os.read_file(with_list) or { panic(err) }).contains(mark), 'a built `[+ 1 2]` holds the native generator\'s C text: the kit\'s literal list keeps the literals it names alive (its function is kept by the link), so every built program carries all of them'
	// and none of the list's literals a plain build of the program does not carry: trained on the table's programs
	// (https://github.com/cx-home/cx-core-code/issues/268), whose built programs make no compiled def at run time, the
	// list no longer names the generator's text — the literals it names that `[+ 1 2]` does not read are the regex
	// programs' RE2 text and a compiled def's own descriptor (a NUL ends each in __cstring)
	list := os.read_file(os.join_path(os.dir(os.dir(cx)), 'kit.strings.c')) or { '' }
	if list != '' {
		plain_bin := os.read_file(without) or { panic(err) }
		list_bin := os.read_file(with_list) or { panic(err) }
		mut unread := []string{}
		for line in list.split_into_lines() {
			if line.starts_with('X("') && line.ends_with('")') && !line.contains('\\') {
				lit := line[3..line.len - 2] + '\x00'
				if !plain_bin.contains(lit) {
					unread << lit
				}
			}
		}
		assert unread.len > 0, 'vcx/kit.strings.c names no literal a plain build of `[+ 1 2]` does not carry: this row reads nothing'
		for lit in unread {
			assert !list_bin.contains(lit), 'a built `[+ 1 2]` holds ${lit.all_before('\x00')}, a literal only the kit\'s literal list names: the list keeps the literals it names alive, so every built program carries all of them'
		}
	}
	// and no byte more than the same program linked without the list (a page of slack for the link's own rounding)
	sl := os.file_size(with_list)
	sp := os.file_size(without)
	assert sl <= sp + 16384, 'a built `[+ 1 2]` is ${sl} bytes with the kit\'s literal list and ${sp} without it: the list adds literals the program never reads'
}

fn test_a_built_program_s_read_literals_and_touched_globals_lie_together() {
	$if !macos {
		println("skip: the literals' and the globals' places are ld64's")
		return
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nos_${os.getpid()}')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'lines.cx')
	os.write_file(prog, out_strings_program) or { panic(err) }
	packed := os.join_path(dir, 'lines_packed')
	plain := os.join_path(dir, 'lines_plain')
	bo :=
		os.execute('HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(packed)} -- 2000 2>&1 > /dev/null')
	assert bo.exit_code == 0, 'cx build --native --native-only failed: ${bo.output}'
	bp :=
		os.execute('HOME=${os.quoted_path(home)} CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(plain)} -- 2000 2>&1 > /dev/null')
	assert bp.exit_code == 0, 'cx build --native --native-only (CX_NATIVE_STRINGS=0 CX_NATIVE_DATA_ORDER=0) failed: ${bp.output}'
	// the same answer either way: the lists move literals and globals, nothing else
	ao := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(packed)} 300')
	ap := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(plain)} 300')
	assert ao.exit_code == 0 && ap.exit_code == 0, 'packed exit ${ao.exit_code}, plain exit ${ap.exit_code}: ${ao.output#[..400]}'
	assert ao.output == ap.output && ao.output.count('\n') == 300, 'the two programs write different lines (${ao.output.len} bytes packed, ${ap.output.len} plain)'
	packed_kb :=
		out_strings_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(packed)} 1000', 3)
	plain_kb :=
		out_strings_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(plain)} 1000', 3)
	page := os.page_size()
	bound := i64(96) * i64(page) / 16384
	assert packed_kb + bound <= plain_kb, 'a built program that imports strings, io and env and writes lines from native code peaks at ${packed_kb} KB resident against ${plain_kb} linked without the kit\'s hot literals and data order: with the literals its start reads and the globals it touches together it holds at least ${bound} KB less (https://github.com/cx-home/cx-private/issues/2052)'
}
