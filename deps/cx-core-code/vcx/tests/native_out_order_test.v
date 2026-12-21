module main

import os
import testenv

// native_out_order_test.v — https://github.com/cx-home/cx-private/issues/2052 (fasta 25,000,000: peak 1.58 of
// Go's, bar 1.05). `cx build --native` links every built program in the kit's order (-order_file, cx-private#1934).
// That order was the cli's training order (vcx/cli.order): the functions the cli's runs enter, first entry first —
// its own start, the parser, the native generator, the interpreter's tiers — and, last, the ~75 a built program
// enters that the cli never does. A built program with nothing to import is packed by it (the floor: 3,712 KB
// resident against 3,680 with its own functions first). One that imports modules and runs native code is not: the
// functions it enters (fasta: 678 of them, 0.97 MB of code, lldb's first-entry trace) are entered by the cli at
// different times, between the generator's and the parser's, so they lie across the order's whole 1.9 MB — on 116
// pages of 16 KB where 60 hold them. fasta's built program at 1,000 letters peaked 5,840 KB resident in the kit's
// order, 6,656 with no order, 4,944 in an order that lists its own functions first (box-2 arm64, x3 equal).
//
// Now `make cli-order` also trains built programs — the floor, then programs that import modules and run native
// code — and writes the kit's own order (vcx/kit.order): the functions the built programs enter, first entry
// first, then the cli's. `make cli-kit` copies it beside libcx-cli.a as the order `cx build` links with.
//
// The bars: the kit's order lists what a built program enters to run native code before what only the cli enters
// (the native generator); and a built program that imports strings, io and env and writes lines from native code
// peaks at least 1,216 KB under the same program linked with no order on 16 KB pages (928 KB under in the cli's
// order, 1,488 in the kit's own as trained 11-28, box-2 arm64 x3), the bound scaled by the page as
// cli_umbrella_test's kit-order row scales its own (cx-core-code#290).

const out_order_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?lib \x27cx-stdlib/io\x27 as=io]
[?lib \x27cx-stdlib/env\x27 as=env]
[?const text \x27abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\x27]
[?def lines impure (\$path \$n)
  [?let [= \$out [\$io:open \$path "w"]]
    [?do [?reduce [\$range 1 \$n] [using [?fn (\$_ \$i) [\$io:write-string \$out [\$concat [\$str:slice \$text 1 [+ 1 [% \$i 60]]] "\\n"]]]] [init null]]
         [\$io:close \$out]]]]
[?do [\$lines "/dev/stdout" [\$str:to-int [\$nth [\$env:argv] 2]]] [\$env:exit 0]]
'

// what a built program enters to run its native code (its payload, the ring fill, the native entry and its host
// call) and what only the cli enters (the native generator: a built program carries its native code compiled)
const out_order_own = ['_cx_ring1_fill', '_code__set_payload_program', '_code__native_try_x',
	'_code__native_host_call_x']
const out_order_cli_only = '_code__NGen_gen_node'

fn out_order_kit() string {
	return os.getenv_opt('CX_NATIVE_KIT') or {
		os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	}
}

fn out_order_peak_kb(cmd string, runs int) i64 {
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

fn test_the_kit_s_order_lists_a_built_program_s_functions_before_the_cli_s_own() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	order := os.join_path(out_order_kit(), 'cli.order')
	assert os.exists(order), 'the kit ${out_order_kit()} carries no cli.order (make cli-kit copies the kit\'s order beside libcx-cli.a)'
	names := os.read_lines(order) or { panic(err) }
	gen := names.index(out_order_cli_only)
	assert gen >= 0, 'the kit\'s order does not name ${out_order_cli_only} (the cli\'s runs enter it): ${names.len} names'
	for want in out_order_own {
		i := names.index(want)
		assert i >= 0, 'the kit\'s order does not name ${want}, a function a built program enters to run its native code'
		assert i < gen, 'the kit\'s order lists ${want} (line ${i + 1}), which a built program enters, after ${out_order_cli_only} (line ${
			gen + 1}), which only the cli enters: the order is the cli\'s training order, so a built program\'s functions lie between the cli\'s across the whole order, a page a few functions (https://github.com/cx-home/cx-private/issues/2052)'
	}
}

// what every built program enters and the training's coverage does not see it enter: the collector's constructor
// (before main, before the coverage starts), the table lookups (a built program's own object, compiled without the
// coverage; the kit's copies are the cli's), the kit's chunk start (dropped with the program's own _cxn_ units) and
// the exit. In the cli's part of the order each lay on a page of the cli's later runs: four 16 KB pages of fasta's
// built program held one small function each (box-2 arm64, cx-core-code 3bea9cbd, a first-entry trace against the
// link map: _vgc_size_tables_ctor + _cxn_aot_lookup, _cxn_aot_seeds, _cxn_chunks_init, _builtin___v_exit)
const out_order_unseen = ['_vgc_size_tables_ctor', '_cxn_aot_lookup', '_cxn_aot_seeds', '_cxn_chunks_init',
	'_builtin___v_exit']

fn test_the_kit_s_order_lists_what_the_training_cannot_see_a_built_program_enter() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	order := os.join_path(out_order_kit(), 'cli.order')
	assert os.exists(order), 'the kit ${out_order_kit()} carries no cli.order'
	names := os.read_lines(order) or { panic(err) }
	gen := names.index(out_order_cli_only)
	assert gen >= 0, 'the kit\'s order does not name ${out_order_cli_only}: ${names.len} names'
	for want in out_order_unseen {
		i := names.index(want)
		assert i >= 0 && i < gen, 'the kit\'s order lists ${want} at line ${i + 1} (0: not at all), the native generator, which only the cli enters, at line ${
			gen + 1}: every built program enters ${want} — before main, from its own table object, or at its exit, where the training\'s coverage does not see it — and it lies on a page of the cli\'s later runs (https://github.com/cx-home/cx-private/issues/2052)'
	}
}

fn test_a_built_program_with_imports_and_native_code_is_packed_by_the_kit_s_order() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_noo_${os.getpid()}')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'lines.cx')
	os.write_file(prog, out_order_program) or { panic(err) }
	ordered := os.join_path(dir, 'lines_ordered')
	plain := os.join_path(dir, 'lines_plain')
	bo :=
		os.execute('HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(ordered)} -- 2000 2>&1 > /dev/null')
	assert bo.exit_code == 0, 'cx build --native --native-only (ordered) failed: ${bo.output}'
	bp :=
		os.execute('HOME=${os.quoted_path(home)} CX_NATIVE_ORDER=0 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(plain)} -- 2000 2>&1 > /dev/null')
	assert bp.exit_code == 0, 'cx build --native --native-only (CX_NATIVE_ORDER=0) failed: ${bp.output}'
	// the same answer either way: the order moves functions, nothing else
	ao := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(ordered)} 300')
	ap := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(plain)} 300')
	assert ao.exit_code == 0 && ap.exit_code == 0, 'ordered exit ${ao.exit_code}, plain exit ${ap.exit_code}: ${ao.output#[..400]}'
	assert ao.output == ap.output && ao.output.count('\n') == 300, 'the two programs write different lines (${ao.output.len} bytes ordered, ${ap.output.len} plain)'
	ordered_kb :=
		out_order_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(ordered)} 1000', 3)
	plain_kb :=
		out_order_peak_kb('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(plain)} 1000', 3)
	page := os.page_size()
	bound := i64(1216) * i64(page) / 16384
	assert ordered_kb + bound <= plain_kb, 'a built program that imports strings, io and env and writes lines from native code peaks at ${ordered_kb} KB resident in the kit\'s order against ${plain_kb} with no order: with a built program\'s functions first in the kit\'s order it reads at least ${bound} KB under on ${page}-byte pages (1,216 on 16 KB pages; 928 in the cli\'s order, 1,488 in the kit\'s own; https://github.com/cx-home/cx-private/issues/2052)'
}
