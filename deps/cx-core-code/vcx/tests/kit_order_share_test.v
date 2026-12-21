// kit_order_share_test.v — https://github.com/cx-home/cx-core-code/issues/268 (idle memory at parity with the Go
// twin, 5 %): the kit's order (vcx/kit.order, `make cli-order`, scripts/cli_order/order.cx) places a built
// program's function by the programs that enter it (scripts/cli_order/share.cx, by-share).
//
// `cx build --native` links every built program in the kit's order, and a program keeps resident every 16 KB page
// of code it enters one function of. The order was the union of the training programs' first entries, one program
// after the other, so a function two programs share lay in the block of the program trained first, among
// functions the second never enters: the graded reverse-complement entered 10 of the 26 pages 57-82 of the
// ordered region (a first-touch trace of __TEXT, core main ccb9697ae, box-2 arm64). by-share: what every program
// enters first (the floor's order), the rest of the floor's, then the others — the most shared first, one set of
// programs' functions side by side.
module main

import os
import testenv

fn test_the_order_trainer_places_a_function_by_the_programs_that_enter_it() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	dir := os.join_path(os.dir(vcx), 'scripts', 'cli_order')
	trainer := os.join_path(dir, 'order.cx')
	if !os.exists(trainer) {
		println('skip: no ${trainer} (a cx outside its tree)')
		return
	}
	share := os.join_path(dir, 'share.cx')
	assert os.exists(share), 'scripts/cli_order/share.cx is missing: the kit\'s order is the union of the programs\' first entries, one program after the other, and a later program enters the earlier blocks sparsely (https://github.com/cx-home/cx-core-code/issues/268)'
	src := os.read_file(trainer) or { panic(err) }
	assert src.contains("[?lib './share.cx' as=sh]") && src.contains('[\$sh:by-share ('), 'scripts/cli_order/order.cx does not order the built programs\' functions through share.cx\'s by-share'
	// the floor f, then programs a, b, c: f1 and f3 are every program's; f2 the floor's alone; abc three programs';
	// ab and bc two programs' (a's set first); a1 a2, b1, c1 c2 one program's
	work := os.join_path(os.temp_dir(), 'kit_order_share_${os.getpid()}')
	os.mkdir_all(work) or { panic(err) }
	defer {
		os.rmdir_all(work) or {}
	}
	prog := os.join_path(work, 'p.cx')
	os.write_file(prog, "[?lib '${share}' as=sh]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/env' as=env]\n[?do [\$io:write-file \"/dev/stdout\" [?str \"{[\$str:join [\$sh:by-share ((\"f1\", \"f2\", \"f3\"), (\"f1\", \"a1\", \"ab\", \"f3\", \"abc\", \"a2\"), (\"b1\", \"f1\", \"f3\", \"ab\", \"abc\", \"bc\"), (\"f3\", \"c1\", \"abc\", \"f1\", \"bc\", \"c2\"))] \" \"]}\\n\"]] [\$env:exit 0]]\n") or {
		panic(err)
	}
	res := os.execute('${os.quoted_path(testenv.cx_bin())} --allow-all ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'by-share on four lists: exit ${res.exit_code}: ${res.output}'
	assert res.output.trim_space().all_before('\n') == 'f1 f3 f2 abc ab bc a1 a2 b1 c1 c2', 'by-share laid four programs\' functions out as "${res.output.trim_space()}"; want every program\'s first (f1 f3), the floor\'s rest (f2), then the most shared first with one set of programs\' side by side (abc ab bc a1 a2 b1 c1 c2)'
}
