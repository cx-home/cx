module code

import cx
import math

// native_rec_shape_test.v — cx-core-code#341: the native tier answered a record as a PLAIN map
// (from_native's .rec arm, cx.mk_map) where the compiled tree's literal builds a shape-shared
// one over the key list's shared MapShape (exec_map_lit, crun_literal_shape; cx-examples#249).
// A record a native unit built — prof-049's [$mk], once its unit is in ~/.cache/cx-native or
// its compile finished — then missed every field site's shape cache (CN.phit) and CRun.fexpr's
// inline float read, and each field read scanned the entries: prof-049 read 1.67-1.70 on box-2
// (bar 0.75) with the builder's unit cached, 0.45 under CX_NATIVE=0; on Linux arm64 [$mki]'s
// unit made the int step 1.9 ms against 0.55 ms. The record from_native answers is shaped,
// over the same MapShape the tree's literal of those keys takes, and answers the same values.

fn nrs_rec(keys []string, fts []&NTy) &NTy {
	return &NTy{
		k:    .rec
		keys: keys
		fts:  fts
	}
}

fn test_a_native_record_answer_is_shaped_over_one_shape() {
	ft := &NTy{
		k: .f64_
	}
	it := &NTy{
		k: .i64_
	}
	keys := ['x', 'y', 'mass']
	t := nrs_rec(keys, [ft, ft, it])
	block := [math.f64_bits(1.5), math.f64_bits(-2.25), u64(6)]
	ni := NIn{}
	m := ni.from_native(u64(voidptr(block.data)), t)
	assert m.map_is_shaped(), 'a native record answer is a plain map (cx-core-code#341)'
	m2 := ni.from_native(u64(voidptr(block.data)), t)
	assert voidptr(m2.map_shape_or_nil()) == voidptr(m.map_shape_or_nil()), 'two native record answers of one key list take two shapes'
	assert render_canonical(m) == render_canonical(cx.mk_map([
		cx.mk_entry('x', cx.mk_float(1.5)),
		cx.mk_entry('y', cx.mk_float(-2.25)),
		cx.mk_entry('mass', cx.mk_int(6)),
	]))
}

fn test_a_native_record_of_one_key_is_a_plain_map_as_before() {
	ft := &NTy{
		k: .f64_
	}
	t := nrs_rec(['x'], [ft])
	block := [math.f64_bits(0.5)]
	ni := NIn{}
	m := ni.from_native(u64(voidptr(block.data)), t)
	assert !m.map_is_shaped()
	assert render_canonical(m) == render_canonical(cx.mk_map([
		cx.mk_entry('x', cx.mk_float(0.5)),
	]))
}
