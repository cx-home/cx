// kit_order_graded_test.v — https://github.com/cx-home/cx-core-code/issues/268 (idle memory at parity with the
// Go twin, 5 %): the kit's order (vcx/kit.order, `make cli-order`, scripts/cli_order/order.cx) is trained on the
// programs the bar's table builds — cx-examples' benchmarks as the game runs them — not on bench/game's older
// copies.
//
// `cx build --native` links every built program in the kit's order (-order_file); a function the order does not
// name keeps the compiler's place, a 16 KB page each. The training built bench/game's seven programs, and the
// table's programs are cx-examples' versions, which enter other functions: the graded n-body (an enumerate over
// an array, array put/get) enters the fused comprehension path (_code__eval_for_comp_fused, the planar clause
// placement), which the kit's order did not name at all. On core main 554e0270 the n-body OUT at 1 touched about
// 30 code pages past the ordered front (a first-touch trace of __TEXT); trained on cx-examples' programs, 18
// fewer, idle RSS / Go 1.205 -> 1.137 (box-2 arm64, x41 interleaved; STREAMS/state/measure/bin/native-268/r26.out).
// k-nucleotide and regex-redux read the fasta on stdin and were never trained; the trainer now writes that fasta
// itself (the training fasta's output) and runs both on it.
//
// Mach-O only (ld64 -order_file).
module main

import os
import testenv

// functions the graded n-body's OUT enters that bench/game's n-body never did. Its `pairs` const (a
// [?for-array] over `planets`) took the fused comprehension path (_code__eval_for_comp_fused, the planar
// clause placement) at every start-up until a --native build carried its pure consts as values
// (code/const_fold.v): the OUT now binds them (_code__const_fold_carried) and enters the comprehension in
// no start-up, so the order names the carrier instead.
const graded_nbody_own = ['_code__const_fold_carried']

// the table's programs the trainer builds, cx-examples' copies vendored beside it
const graded_train = ['n-body', 'pi-digits', 'fasta', 'spectral-norm', 'binary-trees', 'mandelbrot',
	'fannkuch-redux', 'k-nucleotide', 'regex-redux', 'reverse-complement']

fn test_kit_order_names_the_graded_n_body_s_own_functions() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	order := os.join_path(vcx, 'kit.order')
	if !os.exists(order) {
		println('skip: no ${order} (a cx outside its tree)')
		return
	}
	names := os.read_lines(order) or { panic(err) }
	for want in graded_nbody_own {
		assert want in names, 'vcx/kit.order does not name ${want}, a function the graded n-body (cx-examples benchmarks/n-body) enters: the order is trained on bench/game\'s copies, so its functions lie a 16 KB page each past the ordered front (make cli-order; https://github.com/cx-home/cx-core-code/issues/268)'
	}
}

fn test_the_order_trainer_builds_the_table_s_programs() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	dir := os.join_path(os.dir(vcx), 'scripts', 'cli_order')
	trainer := os.join_path(dir, 'order.cx')
	if !os.exists(trainer) {
		println('skip: no ${trainer} (a cx outside its tree)')
		return
	}
	src := os.read_file(trainer) or { panic(err) }
	for name in graded_train {
		for f in ['${name}.run.cx', '${name}.cx'] {
			assert os.exists(os.join_path(dir, 'train', f)), 'scripts/cli_order/train/${f} is missing: the kit\'s order is not trained on the table\'s ${name} (https://github.com/cx-home/cx-core-code/issues/268)'
		}
		assert src.contains('"${name}.run.cx'), 'scripts/cli_order/order.cx does not build ${name}.run.cx from scripts/cli_order/train'
	}
	mk := os.read_file(os.join_path(vcx, 'Makefile')) or { panic(err) }
	assert mk.contains('scripts/cli_order/train'), 'vcx/Makefile\'s cli-order does not hand order.cx the train directory'
}

// the kit's hot literals and data order (vcx/kit.strings.c, vcx/kit.data.order, `make kit-strings`) are trained on the
// same programs: the graded n-body's OUT read 15 of its 22 pages of literals where the floor's read 7 (a first-touch
// trace of __TEXT, box-2 arm64, native-268/trainx a73cc5a4), the literals laid out where the kit's objects first name them
fn test_kit_strings_trains_the_table_s_programs() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	mk := os.read_file(os.join_path(vcx, 'Makefile')) or {
		println('skip: no vcx/Makefile (a cx outside its tree)')
		return
	}
	i := mk.index('kit-strings:') or { -1 }
	assert i >= 0, 'vcx/Makefile has no kit-strings rule'
	rule := mk[i..]
	end := rule.index('\nelse') or { rule.len }
	body := rule[..end]
	assert body.contains('cd \$(KIT_STRINGS_TRAIN)') && !body.contains('bench/game'), "vcx/Makefile's kit-strings builds bench/game's programs, not the table's (KIT_STRINGS_TRAIN; https://github.com/cx-home/cx-core-code/issues/268)"
	assert mk.contains('KIT_STRINGS_TRAIN := \$(CURDIR)/../scripts/cli_order/train'), "vcx/Makefile's KIT_STRINGS_TRAIN is not scripts/cli_order/train"
	assert mk.contains('k-nucleotide.run.cx:0') && mk.contains('regex-redux.run.cx:0'), "vcx/Makefile's kit-strings does not train the stdin programs (k-nucleotide, regex-redux) on a fasta"
	// reverse-complement, the table's tenth program, as cx-examples main ports it (it streams stdin a chunk at a
	// time): never trained, its OUT touched 156 pages of code with the run-time native tier off where n-body's
	// touched 89 with it on (a first-touch trace of __TEXT, box-2 arm64, core acccd6ace)
	assert mk.contains('reverse-complement.run.cx:0'), "vcx/Makefile's kit-strings does not train reverse-complement, the table's tenth program (https://github.com/cx-home/cx-core-code/issues/268)"
}
