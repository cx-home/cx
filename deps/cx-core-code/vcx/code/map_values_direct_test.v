module code

// map_values_direct_test.v — cx-core-code#309 piece 134 (values_direct): [$map:values] reads the
// entries' values without the entries' normalized key images.
//
// map_native_values took map_native_operand's entries, each with its key's canonical image —
// the key formatted (int.str(), the Ryū renderer), coerced and NFC-normalized — and read only
// the values. TPC-H q15's [$max [$map:values $rev]] over 10,000 suppliers: map_native_values 18
// of the caller's 106 query samples, 8 in map_normalized_key_image (box-1 arm64, cx build
// --native, STREAMS/state/measure/bin/column-engine-a/prof-cea66). The values, their order
// (insertion), a declaration-only entry left out, and every refusal are as before.

fn mvd_eval(prog string) string {
	return eval_code('', "[?lib 'cx-stdlib/map' as=map]\n" + prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_map_values_reads_the_values_without_the_key_images() {
	defer {
		g_map_values_direct_off = false
	}
	progs := {
		'ints':     '[?let [= \$m [?to-map [?for [in \$i [\$range 1 3001]] [yield ([* \$i 7], [* \$i 1.5e0])]]]] [?str "{[\$count [\$map:values \$m]]} {[\$max [\$map:values \$m]]} {[\$nth [\$map:values \$m] 17]}"]]'
		'grouped':  '[?let [= \$m [?to-map [?for [in \$i [\$range 0 5000]] [group-by [% \$i 97]] [yield (\$key, [\$sum \$group])]]]] [\$map:values \$m]]'
		'texts':    '[?let [= \$m {b: 2, a: 1, "é": 3, c: [1, 2]}] [\$map:values \$m]]'
		'tuples':   '[?let [= \$m [?to-map [?for [in \$i [\$range 0 40]] [yield ((\$i, [% \$i 3]), [* \$i \$i])]]]] [\$map:values \$m]]'
		'floatkey': '[?let [= \$m [?to-map [?for [in \$i [\$range 0 30]] [yield ([* \$i 0.5e0], \$i)]]]] [\$map:values \$m]]'
		'empty':    '[\$map:values {}]'
		'notamap':  '[\$map:values [1 2 3]]'
		'arity':    '[\$map:values {a: 1} {b: 2}]'
	}
	mut direct := u64(0)
	for name, p in progs {
		g_map_values_direct_off = true
		b0 := g_map_values_direct
		want := mvd_eval(p)
		assert g_map_values_direct == b0, '${name}: the switch did not hold'
		g_map_values_direct_off = false
		b1 := g_map_values_direct
		got := mvd_eval(p)
		assert got == want, '${name}: ${got.limit(200)} differs from the entries\' read ${want.limit(200)}'
		if name !in ['notamap', 'arity'] {
			assert g_map_values_direct > b1, '${name}: the values were not read directly'
			assert !got.starts_with('ERR'), '${name}: ${got.limit(200)}'
		}
		direct += g_map_values_direct - b1
	}
	assert direct > 0
}
