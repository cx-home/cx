// cli_order_trainer_test.v — cx-private#2063: the cli's training order
// (`make cli-order`, scripts/cli_order/order.cx) lists the functions a built
// program enters at its start, not only the cli's.
//
// The kit carries vcx/cli.order and `cx build --native` links OUT in that
// order (cx-private#1934); a function the order does not name keeps the
// compiler's place, one 16 KB page each. Every OUT enters ~75 functions on
// its way to the first def that the cli's own training runs never do (the
// payload read, the binary program parse, the ring fills, the grants), so a
// regeneration that ran the cli only dropped them, and the floor's
// kit-order row in cli_umbrella_test went red (fixed once by hand: core
// 389280ad). This test regenerates the order from scratch into a scratch
// file and reads OUT's own start there, first entry first.
//
// It builds the cli twice more with coverage (the cli and its link kit), a
// few minutes of cc at -O2, so it runs only when asked (CX_CLI_ORDER_TRAIN=1).
// In a cx-private tree (vcx is deps/cx-core-code/vcx) make gets the variables
// cx-private's build-vcx passes, so the cli it depends on stays up to date.
// Mach-O only (ld64 -order_file).
module main

import os
import testenv

// the functions every OUT enters at its start, in their first-entry order
// (lldb's first-entry trace of the floor's OUT, cx-private#1934)
const out_start = ['_cx_ring1_fill', '_code__set_payload_program', '_cx__pbr_program',
	'_main__embedded_run_grants', '_code__codec_module_sources_once']

// tree_make_vars answers cx-private build-vcx's variables when vcx is a
// cx-private tree's deps/cx-core-code/vcx, else none (core's own checkout).
fn tree_make_vars(vcx string) string {
	root := os.dir(os.dir(os.dir(vcx)))
	if os.base(os.dir(vcx)) != 'cx-core-code' || !os.exists(os.join_path(root, 'deps.cxd')) {
		return ''
	}
	mut v := 'DEPS_CXD_PATH=${os.quoted_path(os.join_path(root, 'deps.cxd'))} DEPS_ROOT_PATH=${os.quoted_path(os.join_path(root,
		'deps'))} CX_V_PIN=${os.quoted_path(os.join_path(root, 'third_party', 'v', 'v'))} DEPS_THIRD_PARTY_PATH=${os.quoted_path(root)} CX_STAMP_ROOT=${os.quoted_path(root)} DEPS_EXTRA_VPATH=${os.quoted_path(os.join_path(root,
		'vcx'))}'
	// the SQLite archive cx-private's Makefile hands build-vcx: CX_SQLITE_A from the
	// environment (make reads it there), else the tree's devbox archive, else the
	// main checkout's (a worktree has no .devbox of its own). Without it vcx's
	// Makefile falls through to Homebrew's sqlite, the build identity changes and
	// `make cli-order`'s cli prerequisite relinks the cx under test (box-2 13:52 ET
	// 11-18: 'cx: relinking (build identity changed: … cx_sqlite_static=/opt/homebrew/…').
	if os.getenv('CX_SQLITE_A') == '' {
		mut cands := [
			os.join_path(root, '.devbox', 'nix', 'profile', 'default', 'lib', 'libsqlite3.a'),
		]
		common :=
			os.execute('git -C ${os.quoted_path(root)} rev-parse --path-format=absolute --git-common-dir')
		if common.exit_code == 0 {
			main_tree := os.dir(common.output.trim_space())
			cands << os.join_path(main_tree, '.devbox', 'nix', 'profile', 'default', 'lib',
				'libsqlite3.a')
		}
		for a in cands {
			if os.exists(a) {
				v += ' CX_SQLITE_A=${os.quoted_path(a)}'
				break
			}
		}
	}
	tool := os.join_path(root, 'vcx', 'target', 'tool-cx')
	if os.exists(tool) {
		v += ' TOOL_CX=${os.quoted_path(tool)}'
	}
	return v
}

fn test_make_cli_order_lists_out_s_own_start_first_entry_first() {
	$if !macos {
		println("skip: -order_file is ld64's")
		return
	}
	if os.getenv('CX_CLI_ORDER_TRAIN') != '1' {
		println('skip: CX_CLI_ORDER_TRAIN=1 runs `make cli-order` (two coverage builds; cx-private#2063)')
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	assert os.exists(os.join_path(vcx, 'Makefile')), 'no vcx Makefile above ${testenv.cx_bin()}'
	dir := os.join_path(os.temp_dir(), 'cx_cli_order_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	out := os.join_path(dir, 'cli.order')
	cli := os.join_path(vcx, 'target', 'cx')
	cli_before := os.file_last_mod_unix(cli)
	r := os.execute('make -C ${os.quoted_path(vcx)} ${tree_make_vars(vcx)} cli-order CLI_ORDER_OUT=${os.quoted_path(out)} CLI_ORDER_DIR=${os.quoted_path(os.join_path(dir,
		'work'))} 2>&1')
	// the cx under test is not relinked under it: make gets the variables its build did
	assert os.file_last_mod_unix(cli) == cli_before, 'make cli-order relinked ${cli} (the build identity it was made with differs from the one this test hands make): ${r.output#[..2000]}'
	assert r.exit_code == 0, 'make cli-order failed (${r.exit_code}): ${r.output#[-4000..]}'
	// CX_CLI_ORDER_KEEP=PATH keeps the trained order (a check installs it as vcx/cli.order and reads the kit-order rows)
	if keep := os.getenv_opt('CX_CLI_ORDER_KEEP') {
		os.cp(out, keep) or { panic(err) }
	}
	// CX_KIT_ORDER_KEEP=PATH keeps the kit's order the same training wrote beside it
	if keep := os.getenv_opt('CX_KIT_ORDER_KEEP') {
		os.cp(os.join_path(dir, 'kit.order'), keep) or { panic(err) }
	}
	names := os.read_lines(out) or { panic(err) }
	assert names.len > 500, 'the trainer wrote ${names.len} names to ${out}'
	mut at := []int{}
	for want in out_start {
		i := names.index(want)
		assert i >= 0, 'make cli-order wrote no ${want}, a function every built program enters at its start: the training runs the cli only, so OUT\'s own start keeps the compiler\'s place, one page per function (cx-private#2063)'
		at << i
	}
	// the order is the cli's runs' functions first, then those OUT enters and
	// the cli's runs never do (the trainer's 'N symbols from the cli's runs'):
	// a start-up function the cli also enters is listed in the cli's part, so
	// first entry first is read among those in OUT's own part
	cli_n := r.output.all_before(" symbols from the cli's runs").all_after_last('cli-order: ').int()
	assert cli_n > 0, 'the trainer printed no cli count: ${r.output#[-2000..]}'
	mut own := []int{}
	mut own_names := []string{}
	for k, i in at {
		if i >= cli_n {
			own << i
			own_names << out_start[k]
		}
	}
	for k in 1 .. own.len {
		assert own[k - 1] < own[k], '${own_names[k - 1]} (line ${own[k - 1] + 1}) not before ${own_names[k]} (line ${
			own[k] + 1}): OUT\'s own start is listed first entry first'
	}
	// https://github.com/cx-home/cx-private/issues/2052: the same training writes the kit's own order beside it —
	// what built programs enter first (their start, then what running native code enters), then the cli's
	kit_names := os.read_lines(os.join_path(dir, 'kit.order')) or {
		panic('make cli-order wrote no kit.order beside ${out}: ${r.output#[-2000..]}')
	}
	assert kit_names.len >= names.len, 'the kit\'s order names ${kit_names.len} functions, the cli\'s ${names.len}: it ends with the cli\'s'
	gen := kit_names.index('_code__NGen_gen_node')
	assert gen >= 0, "the kit's order does not name _code__NGen_gen_node, which the cli's runs enter"
	mut kit_at := []int{}
	for want in out_start {
		i := kit_names.index(want)
		assert i >= 0 && i < gen, 'the kit\'s order lists ${want} at line ${i + 1}, the native generator (which only the cli enters) at line ${
			gen + 1}: a built program\'s start comes first'

		kit_at << i
	}
	for k in 1 .. kit_at.len {
		assert kit_at[k - 1] < kit_at[k], '${out_start[k - 1]} (line ${kit_at[k - 1] + 1}) not before ${out_start[k]} (line ${
			kit_at[k] + 1}) in the kit\'s order: a built program\'s start is listed first entry first'
	}
	for want in ['_code__native_try_x', '_code__native_host_call_x'] {
		i := kit_names.index(want)
		assert i >= 0 && i < gen, 'the kit\'s order lists ${want} at line ${i + 1}, the native generator at line ${
			gen + 1}: what a built program enters to run native code comes before what only the cli enters'
	}
}

// cx-private#2063: the trainer's two 'warm' fannkuch-redux runs read the
// native cache the cold run filled. They ran under a HOME of their own whose
// cache was empty, so the first was a second cold run and the warm path (the
// cached native library loaded, nothing built) was trained once, not twice.
// A stand-in cli records, per native fannkuch-redux run (at 10; the
// interpreted training runs it at 8 with the tier off, b1002760), whether the cache it is
// handed already holds what an earlier run left there; the trainer stops
// after the runs (atos cannot name a shell script), which is all this reads.
fn test_cli_order_warm_runs_read_the_cache_the_cold_run_filled() {
	vcx := os.dir(os.dir(testenv.cx_bin()))
	order := os.join_path(os.dir(vcx), 'scripts', 'cli_order', 'order.cx')
	assert os.exists(order), 'no ${order}'
	dir := os.join_path(os.temp_dir(), 'cx_cli_order_warm_${os.getpid()}')
	game := os.join_path(dir, 'game')
	os.mkdir_all(game) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	log := os.join_path(dir, 'runs.log')
	cli := os.join_path(dir, 'cli')
	os.write_file(cli, '#!/bin/sh\ncase "$*" in *"fannkuch-redux.run.cx 10")\n  if [ -e "\$XDG_CACHE_HOME/filled" ]; then echo warm >> ${os.quoted_path(log)}; else echo cold >> ${os.quoted_path(log)}; fi\n  touch "\$XDG_CACHE_HOME/filled";;\nesac\nexit 0\n') or {
		panic(err)
	}
	os.chmod(cli, 0o755) or { panic(err) }
	r := os.execute('${os.quoted_path(testenv.cx_bin())} --allow-all ${os.quoted_path(order)} ${os.quoted_path(cli)} ${os.quoted_path(os.join_path(dir,
		'cli.order'))} ${os.quoted_path(os.join_path(dir, 'work'))} ${os.quoted_path(game)} ${os.quoted_path(os.join_path(dir,
		'kit'))} 2>&1')
	runs := os.read_lines(log) or {
		panic('the stand-in cli logged no fannkuch-redux run (trainer exit ${r.exit_code}): ${r.output#[..2000]}')
	}
	assert runs == ['cold', 'warm', 'warm'], 'the trainer\'s fannkuch-redux runs read ${runs} caches: each warm run must find the cache the cold run filled (cx-private#2063: the warm HOME was a fresh, empty one — a second cold run)'
}
