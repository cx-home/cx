module main

import os
import testenv

// native_fma_test.v — RULING (OPERATOR) FMA-1 (a), cx-private#2051 LEVER 4:
// a product written as an operand of + / - is ONE fused operation with one
// rounding in EVERY tier — the walker, the compiled tree and the executable
// `cx build --native` writes — so the bits are the same from each (the
// operator: interpreted and native differ in speed and memory, nothing
// else). The fixture (testdata/native_unboxed/fma.cx) is the shape by shape
// answer: 0.1 * 10.0 rounds to exactly 1.0 on its own, so a*b + c with
// c = -1.0 is 0 under separate rounding and 2^-54 = 5.551115123125783e-17
// fused; a product bound by [?let] stays its own rounding. The Benchmarks
// Game rows keep their expected outputs: n-body's energies at 1000 and
// mandelbrot's bitmap at 200 are the game's files, byte for byte.

const fixtures = os.join_path(@VMODROOT, 'tests', 'testdata', 'native_unboxed')

// the fixture's answers after N rounds: f (a*b + c fused), g (the let-bound
// product: not fused), h (c - a*b), k (three factors: the last multiply
// fuses), t (two products: the later fuses into the earlier's rounded
// value), m (an int factor widened), z ([+ -0.0e0 -0.0e0] is IEEE's -0.0),
// and the loop's sum of 3000 fused f's (3000 * 2^-54, exact)
const fma_expected = '(5.551115123125783e-17, 0.0e0, -5.551115123125783e-17, 5.551115123125783e-17, -5.551115123125783e-17, 5.551115123125783e-17, -0.0e0, 1.6653345369377348e-13)\n'

fn fix_dir(name string, files []string, driver string) string {
	dir := os.join_path(os.temp_dir(), 'cx-fma-${name}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	for f in files {
		os.cp(os.join_path(fixtures, f), os.join_path(dir, f)) or { panic(err) }
	}
	os.cp(os.join_path(fixtures, driver), os.join_path(dir, 'run.cx')) or { panic(err) }
	return dir
}

fn kit_present() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn run_in(dir string, env string, cmd string) os.Result {
	return os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} ${env} ${cmd}')
}

fn test_the_walker_fuses_a_product_written_as_an_operand_of_an_add() {
	cx := testenv.cx_bin()
	dir := fix_dir('walker', ['fma.cx'], 'fma-run.cx')
	defer {
		os.rmdir_all(dir) or {}
	}
	// every def on the walker: no compiled tree, no native code
	w := run_in(dir, 'CX_NATIVE=0 CX_COMPILED_DEFS=0', '${os.quoted_path(cx)} --allow-all run.cx 3000')
	assert w.exit_code == 0, 'the walker: ${w.exit_code} ${w.output}'
	assert w.output == fma_expected, 'the walker fuses a*b + c and its shapes: ${w.output} vs ${fma_expected}'
}

fn test_the_compiled_tree_fuses_as_the_walker() {
	cx := testenv.cx_bin()
	dir := fix_dir('ctree', ['fma.cx'], 'fma-run.cx')
	defer {
		os.rmdir_all(dir) or {}
	}
	// the defs compile after their first rounds; 3000 rounds run them on
	// the compiled tree (its inline float lane and its n-ary fold)
	c := run_in(dir, 'CX_NATIVE=0', '${os.quoted_path(cx)} --allow-all run.cx 3000')
	assert c.exit_code == 0, 'the compiled tree: ${c.exit_code} ${c.output}'
	assert c.output == fma_expected, 'the compiled tree fuses as the walker: ${c.output} vs ${fma_expected}'
}

fn test_the_executable_fuses_as_the_walker_with_one_fma_per_shape() {
	if !kit_present() {
		return
	}
	cx := testenv.cx_bin()
	dir := fix_dir('native', ['fma.cx'], 'fma-run.cx')
	defer {
		os.rmdir_all(dir) or {}
	}
	emit := os.join_path(dir, 'emit')
	// the training run of `cx build --native`: every def signed at its
	// first call, each generated source written to the emit directory
	tr := run_in(dir, 'CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)}', '${os.quoted_path(cx)} --allow-all run.cx 3000')
	assert tr.exit_code == 0, 'the training run: ${tr.exit_code} ${tr.output}'
	b := run_in(dir, 'CX_NATIVE_STRICT=list', '${os.quoted_path(cx)} build --native --native-only --allow-all run.cx -o fma -- 3000')
	assert b.exit_code == 0, 'fma.cx builds --native-only: ${b.exit_code} ${b.output}'
	assert !b.output.contains('fell back'), 'no def fell back: ${b.output}'
	o := run_in(dir, 'CX_NATIVE_STRICT=1', './fma 3000')
	assert o.exit_code == 0, 'the executable under the strict check: ${o.exit_code} ${o.output}'
	assert o.output == fma_expected, 'the executable fuses as the walker: ${o.output} vs ${fma_expected}'
	// the generated C: f's unit is one __builtin_fma and no separate add;
	// g's (the let-bound product) multiplies, then adds — no fma; the
	// units are compiled with -ffp-contract=off, so clang neither adds a
	// fusion to g nor drops f's
	f := unit_of(emit, 'f/3')
	assert f.count('__builtin_fma(') == 1, 'f: one fused multiply-add in its unit:\n${f}'
	assert arith_ops(f, ' + ') == 0, 'f: no separate add beside the fma:\n${f}'
	g := unit_of(emit, 'g/3')
	assert !g.contains('__builtin_fma('), 'g: a let-bound product is not fused:\n${g}'
	assert arith_ops(g, ' * ') == 1 && arith_ops(g, ' + ') == 1, 'g: a multiply, then an add:\n${g}'
	h := unit_of(emit, 'h/3')
	assert h.contains('__builtin_fma(-('), 'h: c - a*b is fma(-a, b, c):\n${h}'
	k := unit_of(emit, 'k/3')
	assert k.count('__builtin_fma(') == 1 && arith_ops(k, ' * ') >= 1, 'k: the prefix rounds, the last multiply fuses:\n${k}'
}

// arith_ops counts a unit's arithmetic statements on temporaries carrying
// OP (`  tN = … + …`): the unit's own arithmetic, not the prelude's
fn arith_ops(c string, op string) int {
	mut n := 0
	for line in c.split_into_lines() {
		if line.starts_with('  t') && line.contains(' = ') && line.contains(op) {
			n++
		}
	}
	return n
}

// unit_of answers the generated C of def NAME/ARITY from a CX_NATIVE_EMIT
// directory (units.txt: `key<TAB>name/arity` per unit the run generated).
fn unit_of(emit string, name string) string {
	units := os.read_file(os.join_path(emit, 'units.txt')) or {
		assert false, 'no units.txt in ${emit}: ${err}'
		return ''
	}
	for line in units.split_into_lines() {
		parts := line.split('\t')
		if parts.len == 2 && parts[1] == name {
			return os.read_file(os.join_path(emit, '${parts[0]}.c')) or {
				assert false, 'no ${parts[0]}.c for ${name}: ${err}'
				''
			}
		}
	}
	assert false, '${name} has no generated unit in ${emit}: ${units}'
	return ''
}

fn test_n_body_keeps_the_games_energies_in_every_tier() {
	if !kit_present() {
		return
	}
	cx := testenv.cx_bin()
	dir := fix_dir('nbody', ['n-body.cx'], 'run.cx')
	defer {
		os.rmdir_all(dir) or {}
	}
	expected := os.read_file(os.join_path(fixtures, 'nbody-output.txt')) or { panic(err) }
	w := run_in(dir, 'CX_NATIVE=0 CX_COMPILED_DEFS=0', '${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert w.exit_code == 0, 'the walker: ${w.output}'
	assert w.output == expected, 'the walker answers the game\'s n-body output at 1000: ${w.output} vs ${expected}'
	c := run_in(dir, 'CX_NATIVE=0', '${os.quoted_path(cx)} --allow-all run.cx 1000')
	assert c.exit_code == 0, 'the compiled tree: ${c.output}'
	assert c.output == expected, 'the compiled tree answers the game\'s output: ${c.output}'
	b := run_in(dir, '', '${os.quoted_path(cx)} build --native --allow-all run.cx -o n -- 1000')
	assert b.exit_code == 0, 'n-body builds --native: ${b.output}'
	o := run_in(dir, 'CX_NATIVE_STRICT=1', './n 1000')
	assert o.exit_code == 0, 'the executable: ${o.exit_code} ${o.output}'
	assert o.output == expected, 'the executable answers the game\'s output: ${o.output}'
}

fn test_mandelbrot_keeps_the_games_bitmap_in_every_tier() {
	if !kit_present() {
		return
	}
	cx := testenv.cx_bin()
	dir := fix_dir('mandel', ['mandelbrot.cx'], 'mb-run.cx')
	defer {
		os.rmdir_all(dir) or {}
	}
	expected := os.read_bytes(os.join_path(fixtures, 'mandelbrot-output.txt')) or { panic(err) }
	assert expected.len == 5011, 'the game\'s bitmap at 200: ${expected.len} bytes'
	w := run_in(dir, 'CX_NATIVE=0', '${os.quoted_path(cx)} --allow-all run.cx 200 > w.pbm')
	assert w.exit_code == 0, 'the walker and the compiled tree at 200: ${w.output}'
	wb := os.read_bytes(os.join_path(dir, 'w.pbm')) or { panic(err) }
	assert wb == expected, 'the walker answers the game\'s bitmap at 200: ${wb.len} bytes'
	b := run_in(dir, '', '${os.quoted_path(cx)} build --native --allow-all run.cx -o m -- 64')
	assert b.exit_code == 0, 'mandelbrot builds --native: ${b.output}'
	o := run_in(dir, 'CX_NATIVE_STRICT=1', './m 200 > o.pbm')
	assert o.exit_code == 0, 'the executable at 200 under the strict check: ${o.exit_code} ${o.output}'
	ob := os.read_bytes(os.join_path(dir, 'o.pbm')) or { panic(err) }
	assert ob == expected, 'the executable answers the game\'s bitmap at 200: ${ob.len} bytes'
}
