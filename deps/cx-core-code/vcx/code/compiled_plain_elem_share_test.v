module code

import cx

// compiled_plain_elem_share_test.v — https://github.com/cx-home/cx-platform-connector/issues/61
// (DESIGN-61 (9) addendum 2, slice S11): a planned element's constant subtree is
// laid out once and named by every row, not copied into each row's block.
//
// a — the page row `[row [id $i] [at '…']]` lays out a block of 264 B a row
//     (vgc's 288 B class) — row 144 + id 120; the constant [at] (120 B) is the
//     one element of its own plan's block.
// b — the rows read back as before: equal text, the [at] child equal in each
//     row, and the [id] part of each row its own.
//
// RED on core 24e266402: a reads 384 B (the [at] subtree copied into each row).

fn pes_walk(n &CN, mut out []&CN) {
	if isnil(n) {
		return
	}
	out << n
	for k in n.kids {
		pes_walk(k, mut out)
	}
}

fn pes_flat_bytes(body string) int {
	p := cx.parse_program(body) or { panic('parse failed: ${err}') }
	mut ds := &Scope{}
	cd := compile_def(['i'], []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the body did not compile'
	mut all := []&CN{}
	pes_walk(cd.root, mut all)
	for n in all {
		if cn_pel_flat(n) {
			return n.c.pel.flat.bytes
		}
	}
	return -1
}

fn test_a_constant_subtree_is_not_copied_into_each_row() {
	got := pes_flat_bytes("[row [id \$i] [at '2026-01-01T00:00:00Z']]")
	assert got == 264, 'flat block ${got} B a row (base: 384)'
	// a level holding an expression is still the row's own
	two := pes_flat_bytes('[row [id \$i] [at \$i]]')
	assert two == 384, 'flat block ${two} B with no constant level'
}

fn test_b_rows_read_back_as_before() {
	caps_set_all()
	prog := "[?def mk (\$i) [row [id \$i] [at 'c' [z 1]]]]\n[?for [in \$i [\$range 1 3]] [yield [\$mk \$i]]]"
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	for i in 1 .. 4 {
		assert got.contains('[row [id ${i}] [at'), got
	}
	assert got.count('[z 1]') == 3, got
}
