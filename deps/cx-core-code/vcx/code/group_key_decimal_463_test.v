module code

import cx

// group_key_decimal_463_test.v — cx-core-code#463: a [group-by] on a decimal key
// compared each row's key with every group found so far (group_key_fast_image
// answered none for a decimal or bigint, so the partition fell to nodes_equal's
// scan: rows x groups). A decimal or bigint key now has an image, as an int key
// does, and the image is nodes_equal's partition: equal values of every numeric
// kind share one image (1 = 1.0 = 1.00 = 1.0e0 = bigint 1; 0.5 = 0.50 = 5.0e-1;
// 0 = -0.0 = -0.0e0), unequal ones never do (decimal 0.1 is not the float
// 1.0e-1, whose exact value is 0.1000000000000000055…).

fn k463_dec(neg bool, mant u64, scale int) cx.Node {
	return cx.mk_decimal_fix(cx.DecFix{
		neg:   neg
		mant:  mant
		scale: i32(scale)
	})
}

fn k463_dec_img(img string) cx.Node {
	return cx.mk_scalar(.decimal_type, cx.sv_of(img))
}

fn k463_big_img(img string) cx.Node {
	return cx.mk_scalar(.bigint_type, cx.sv_of(img))
}

// k463_exact: decimal and bigint keys of every form within the image's range
// (|value| <= 2^53 when integral) — each must have an image.
fn k463_exact() []cx.Node {
	return [
		k463_dec(false, 0, 2), // 0.00
		k463_dec(false, 10, 1), // 1.0
		k463_dec(false, 100, 2), // 1.00
		k463_dec(true, 10, 1), // -1.0
		k463_dec(false, 11, 1), // 1.1
		k463_dec(false, 110, 2), // 1.10
		k463_dec(false, 5, 1), // 0.5
		k463_dec(false, 50, 2), // 0.50
		k463_dec(true, 5, 1), // -0.5
		k463_dec(false, 1, 1), // 0.1
		k463_dec(false, 1500, 1), // 150.0
		k463_dec(false, 25, 2), // 0.25
		k463_dec(false, 123425, 2), // 1234.25 (the issue's key form)
		k463_dec(false, 9007199254740992, 0), // 2^53
		k463_dec_img('1.10'),
		k463_dec_img('-0.0'),
		k463_dec_img('0'),
		k463_dec_img('+1.000'),
		k463_dec_img('150.000'),
		k463_dec_img('0.250'),
		k463_dec_img('-1'),
		// float 1.0e-1's exact value: the same number as that float
		k463_dec_img('0.1000000000000000055511151231257827021181583404541015625'),
		k463_dec_img('0.10000000000000000555'),
		k463_dec_img('0.000000000000000000000000000001'),
		k463_dec_img('0.0000000000000000000000000000010'),
		k463_dec_img('1234.25'),
		k463_big_img('99'),
		k463_big_img('-1'),
		k463_big_img('150'),
		k463_big_img('9007199254740992'),
	]
}

fn k463_others() []cx.Node {
	return [
		cx.mk_int(0),
		cx.mk_int(1),
		cx.mk_int(-1),
		cx.mk_int(99),
		cx.mk_int(150),
		cx.mk_int(9007199254740992),
		cx.mk_float(0.0),
		cx.mk_float(-0.0),
		cx.mk_float(1.0),
		cx.mk_float(-1.0),
		cx.mk_float(0.5),
		cx.mk_float(-0.5),
		cx.mk_float(0.25),
		cx.mk_float(0.1),
		cx.mk_float(1.1),
		cx.mk_float(150.0),
		cx.mk_float(1234.25),
		cx.mk_string('1.1'),
		cx.mk_string('0.5'),
		cx.mk_string('1'),
	]
}

// A decimal or bigint key has an image as an int key does (red before #463: none,
// and the whole column took the structural scan).
fn test_a_decimal_or_bigint_key_has_an_image() {
	for k in k463_exact() {
		im := group_key_fast_image(k) or {
			assert false, 'no image for ${k.scalar_kind()} ${k.scalar_value().string_value()}'
			continue
		}
		assert im.len > 0
	}
	// a tuple key of decimals images too (group_key_image_cls's sequence arm)
	mut g := GroupKeyCls{}
	tup := cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: [k463_dec(false, 25, 2), k463_big_img('7'), cx.mk_string('a')]
	})
	assert (group_key_image_cls(tup, mut g) or { '' }) != ''
}

// Two keys share an image exactly when nodes_equal says they are equal, over
// every pair of numeric kinds and forms (and strings, which equal no number).
fn test_images_are_nodes_equals_partition() {
	mut keys := k463_exact()
	keys << k463_others()
	mut pairs := 0
	for a in keys {
		ia := group_key_fast_image(a) or { continue }
		for b in keys {
			ib := group_key_fast_image(b) or { continue }
			eq := nodes_equal(a, b)
			if (ia == ib) != eq {
				assert false, 'image ${ia} vs ${ib}: nodes_equal ${eq}'
			}
			pairs++
		}
	}
	assert pairs == keys.len * keys.len
}

// The spec's equal forms, pair by pair (each must share one image).
fn test_equal_forms_share_one_image() {
	same := [
		[k463_dec(false, 10, 1), k463_dec(false, 100, 2), k463_dec_img('+1.000'), cx.mk_int(1),
			cx.mk_float(1.0), k463_big_img('1')], // 1.0 = 1.00 = 1 = 1.0e0 = bigint 1
		[k463_dec(false, 11, 1), k463_dec(false, 110, 2), k463_dec_img('1.10')],
		[k463_dec_img('-0.0'), k463_dec(false, 0, 2), cx.mk_int(0), cx.mk_float(-0.0),
			cx.mk_float(0.0)], // negative zero
		[k463_dec(false, 5, 1), k463_dec(false, 50, 2), cx.mk_float(0.5)],
		[k463_dec(false, 1500, 1), k463_dec_img('150.000'), cx.mk_int(150), cx.mk_float(150.0),
			k463_big_img('150')],
		[k463_dec_img('0.000000000000000000000000000001'),
			k463_dec_img('0.0000000000000000000000000000010')],
		[k463_dec_img('0.1000000000000000055511151231257827021181583404541015625'),
			cx.mk_float(0.1)],
		[k463_dec(false, 123425, 2), k463_dec_img('1234.25'), cx.mk_float(1234.25)],
	]
	for row in same {
		first := group_key_fast_image(row[0]) or { '' }
		assert first != ''
		for k in row {
			assert (group_key_fast_image(k) or { '?' }) == first
			assert nodes_equal(row[0], k)
		}
	}
	// and the near misses do not
	assert group_key_fast_image(k463_dec(false, 1, 1)) or { 'a' } != group_key_fast_image(cx.mk_float(0.1)) or {
		'b'
	}
	assert group_key_fast_image(k463_dec(false, 11, 1)) or { 'a' } != group_key_fast_image(cx.mk_float(1.1)) or {
		'b'
	}
	assert group_key_fast_image(k463_dec_img('0.10000000000000000555')) or { 'a' } != group_key_fast_image(cx.mk_float(0.1)) or {
		'b'
	}
}

// A grouping over keys of mixed kinds answers the scan's partition in the same
// group order, through the compiled run (top level) and a tuple key, with
// integral keys past 2^53 (no image: the scan from there on) last.
const k463_keys_src = '(1, 1.0, 1.00, 1.0e0, [cast 1 :bigint], 1.10, 1.1, 1.1e0, 0.5, 5.0e-1, 0.50, -0.0, 0, -0.0e0, 0.0, 0.1, 1.0e-1, "1.1", [cast 1.5e2 :decimal], 150, 150.000, -2.50, -2.5e0, -2.5, 100000000000000000000, 100000000000000000000.0)'

// k463_items: an answer's items joined by ', ' whether it renders one a line
// or as one parenthesized sequence
fn k463_items(s string) string {
	t := s.trim_space()
	if !t.contains('\n') && t.starts_with('(') && t.ends_with(')') {
		return t[1..t.len - 1]
	}
	return t.split_into_lines().map(it.trim_space()).filter(it != '').join(', ')
}

fn test_mixed_kind_grouping_answers_the_scans_partition() {
	want := '5, 2, 1, 3, 4, 1, 1, 1, 3, 3, 2'
	for prog in [
		'[?for [in \$k ${k463_keys_src}] [group-by \$k] [yield \$count]]',
		'[?to-array [?for [in \$k ${k463_keys_src}] [group-by \$k] [yield \$count]]]',
		'[?for [in \$k ${k463_keys_src}] [group-by (\$k, "t")] [yield \$count]]',
	] {
		got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		items := k463_items(got).replace('[', '').replace(']', '')
		assert items == want, '${prog} -> ${got}'
	}
	// the first key of each group, in first-appearance order
	keys := eval_code('', '[?for [in \$k ${k463_keys_src}] [group-by \$k] [yield \$key]]',
		'cx') or { 'ERR ${err.msg()}' }
	assert k463_items(keys) == "1, 1.10, 1.1e0, 0.5, -0.0, 0.1, 1.0e-1, '1.1', 150, -2.50, 100000000000000000000", keys
}

// The issue's key, many distinct values: every one its own group, answered.
fn test_many_distinct_decimal_keys_group_apart() {
	got := eval_code('', '[\$count [?to-array [?for [in \$i [\$range 1 3000]] [= \$k [cast [\$concat [cast \$i :string] ".25"] :decimal]] [group-by \$k] [yield {k: \$key, n: \$count}]]]]',
		'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '3000', got
}
