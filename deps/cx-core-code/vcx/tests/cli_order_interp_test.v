// cli_order_interp_test.v — https://github.com/cx-home/cx-examples/issues/249:
// the cli's training order (vcx/cli.order, `make cli-order`,
// scripts/cli_order/order.cx) names the functions an INTERPRETED run enters.
//
// The order's training ran `cx --version`, an import-only program and
// fannkuch-redux under the run-time native tier (cx-core-code#145), so the
// functions the interpreter's own tiers enter and a native run never does —
// the [par] map's workers, the compact tier, the float and bytes builtins —
// kept the compiler's place, one 16 KB page each across 29 MB of __TEXT.
// Mandelbrot 16000 interpreted (CX_NATIVE=0, the row's arm) kept 4.43 MB of
// the cli's code resident on box-2 (vmmap, examples-249r 11-28,
// STREAMS/state/measure/bin/examples-249r/mid/vmfull.txt), in a peak of 17.42 MB
// against a bar of 14.20 MB ('peak memory within 5 %' of Python 3.12's 13.52).
// The training now adds seven of the game's programs with the native tier off
// (359 more functions in the order at core 387ca389).
//
// The row reads the tree's order file, as the cli is linked with it
// (CLI_LAYOUT_CFLAGS); cli_order_trainer_test regenerates one from scratch.
// Mach-O only (ld64 -order_file).
module main

import os
import testenv

// functions an interpreted [par] map of a comprehension enters and no run of
// the native-tier training does
const interp_own = ['_code__par_map_slot_worker', '_code__kernel_exec', '_code__bytes_pack']

fn test_cli_order_names_the_interpreter_s_own_tiers() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	order := os.join_path(vcx, 'cli.order')
	if !os.exists(order) {
		println('skip: no ${order} (a cx outside its tree)')
		return
	}
	names := os.read_lines(order) or { panic(err) }
	for want in interp_own {
		assert want in names, 'vcx/cli.order does not name ${want}, a function an interpreted (CX_NATIVE=0) [par] map enters: the training order covers the native tier\'s runs only, so the interpreter\'s own functions lie one 16 KB page each across the image (make cli-order; https://github.com/cx-home/cx-examples/issues/249)'
	}
}

fn test_the_order_trainer_runs_the_native_tier_off() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	trainer := os.join_path(os.dir(vcx), 'scripts', 'cli_order', 'order.cx')
	if !os.exists(trainer) {
		println('skip: no ${trainer} (a cx outside its tree)')
		return
	}
	src := os.read_file(trainer) or { panic(err) }
	assert src.contains('CX_NATIVE: "0"'), 'scripts/cli_order/order.cx has no run with the native tier off: a regeneration drops the interpreter\'s own functions from the order again'
	for prog in ['mandelbrot.run.cx', 'spectral-norm.run.cx', 'binary-trees.run.cx'] {
		assert src.contains(prog), 'scripts/cli_order/order.cx does not train on ${prog}'
	}
}

// functions the game's mandelbrot enters as the game runs it (cx-examples
// benchmarks/mandelbrot/run.cx: a [?let] of the header and the rows, the rows
// 64 at a time, each block appended as bytes) and bench/game's older copy —
// one [$io:write-file] of [$p:main N] — never did. The training ran the older
// copy, so on box-2 the graded run (16000, CX_NATIVE=0, core 65348a8a) touched
// 18 code pages outside the ordered region, 0.29 MB of a peak of 14.20 MB
// against a bar of 14.06 MB (a first-touch trace of the cli's __TEXT at 200
// and at 4000: the same pages, so the size is not the cause).
const game_run_own = ['_code__eval_let', '_code__let_value_eval', '_code__pc_rows_keys']

fn test_cli_order_names_the_game_s_mandelbrot_as_the_game_runs_it() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	order := os.join_path(vcx, 'cli.order')
	run := os.join_path(os.dir(vcx), 'bench', 'game', 'mandelbrot.run.cx')
	if !os.exists(order) || !os.exists(run) {
		println('skip: no ${order} or ${run} (a cx outside its tree)')
		return
	}
	src := os.read_file(run) or { panic(err) }
	assert src.contains('append-file-bytes') && src.contains(':rows '), 'bench/game/mandelbrot.run.cx is not the program the game runs (the header, then [\$p:rows] 64 rows at a time, each block appended): the order and the hot literals are trained on another program than the graded one'
	names := os.read_lines(order) or { panic(err) }
	for want in game_run_own {
		assert want in names, 'vcx/cli.order does not name ${want}, a function the game\'s mandelbrot enters as the game runs it: the training ran an older copy of the program (make cli-order; https://github.com/cx-home/cx-examples/issues/249)'
	}
}

// https://github.com/cx-home/cx-core-code/issues/410 (bar 2): the functions one
// [$arr-sort] enters and no training run does. Left to the compiler's place,
// these ~5 KB of code lay on 7 pages of 16 KB spread over 6 MB of __text, and
// the first sort in a process (audit's query) made 96-112 KB of code resident
// against a bar of 64 KB (box-2 + box-p hold-and-vmmap, core 9f16ba94a; the pages
// named in issuecomment of core-seat100k 12-10). The order lists them as one
// group, next to each other, so they share one or two pages; the trainer
// appends the same group, so `make cli-order` keeps it.
const sort_group = ['_code__arr_native_sort', '_code__similar_sort_keys', '_code__similar_sort_key_of',
	'_code__order_collection_items', '_code__similar_scalar_f64', '_code__similar_node_string',
	'_code__arr_native_rebuild']

fn test_cli_order_lists_the_sort_path_as_one_group() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	order := os.join_path(vcx, 'cli.order')
	if !os.exists(order) {
		println('skip: no ${order} (a cx outside its tree)')
		return
	}
	names := os.read_lines(order) or { panic(err) }
	at := names.index(sort_group[0])
	assert at >= 0, 'vcx/cli.order does not name ${sort_group[0]}: the sort path keeps the compiler\'s place, a 16 KB page a function (https://github.com/cx-home/cx-core-code/issues/410)'
	for i, want in sort_group {
		assert at + i < names.len && names[at + i] == want, 'vcx/cli.order does not list ${want} as entry ${i} of the sort group after ${sort_group[0]}: the group\'s functions must lie next to each other (https://github.com/cx-home/cx-core-code/issues/410)'
	}
	trainer := os.join_path(os.dir(vcx), 'scripts', 'cli_order', 'order.cx')
	if os.exists(trainer) {
		src := os.read_file(trainer) or { panic(err) }
		for want in sort_group {
			assert src.contains('"${want}"'), 'scripts/cli_order/order.cx does not keep ${want} in its sort group: make cli-order drops the group'
		}
	}
}
