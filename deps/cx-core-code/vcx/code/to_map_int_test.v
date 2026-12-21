module code

// to_map_int_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): [?to-map] over pairs
// keyed by ints builds each entry from the int's value (g_to_map_int_entries) and answers what it
// answered before: the same map (rendered, read by $map:get, compared), a duplicate int key refused
// with the same W014, an int key and the text of its digits two keys, a float key not an int one.
// TPC-H q21's two [?to-map]s over a grouping's ($key, [$count [$distinct …]]) pairs (150,000 int
// keys at SF0.1) spent 61 of their 67 ms per map building the entries through the key's image text
// and a text marker per pair (q18's $big and q22's buyers are the same shape).

fn tmi_eval(prog string) string {
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_to_map_over_int_keyed_pairs_builds_entries_from_the_int_and_answers_the_same_map() {
	caps_set_all()
	effects_trace_disable()
	lib := "[?lib 'cx-stdlib/map' as=map]\n"
	before := g_to_map_int_entries
	// a grouping's pairs, keyed by ints, read back by $map:get and rendered
	grp := lib + '[?let [= \$m [?to-map [?for [in \$x [\$range 1 3001]] [group-by [% \$x 7]] [yield (\$key, \$count)]]]] ([\$map:get \$m 0], [\$map:get \$m 6], [\$count [\$map:keys \$m]], [\$map:get \$m 3])]'
	assert tmi_eval(grp) == '(428, 428, 7, 429)', tmi_eval(grp)
	assert g_to_map_int_entries >= before + 7, 'the int keys were not built from their values'
	lit := '[?to-map ((3, "c"), (1, "a"), (2, "b"))]'
	assert tmi_eval(lit) == tmi_eval('{3: "c", 1: "a", 2: "b"}'), tmi_eval(lit)
	assert tmi_eval('[= ${lit} {3: "c", 1: "a", 2: "b"}]') == 'true'
	// negative ints and zero
	assert tmi_eval(lib + '[\$map:get [?to-map ((-5, 1), (0, 2), (9223372036854775807, 3))] -5]') == '1'
	// a duplicate int key is refused as before
	dup := tmi_eval('[?to-map ((1, "a"), (2, "b"), (1, "c"))]')
	assert dup.contains('W014: duplicate map key `1` from [?to-map]') && dup.contains('CXERMAP-DUPKEY'), dup
	// an int key and the text of its digits are two keys; so are an int and a float
	assert tmi_eval(lib + '[\$count [\$map:keys [?to-map ((1, "a"), ("1", "b"), (1.0e0, "c"))]]]') == '3'
	// a duplicate found across the two paths: an int pair and an int pair in an array
	dup2 := tmi_eval('[?to-map ((7, "a"), [7, "b"])]')
	assert dup2.contains('W014: duplicate map key `7`'), dup2
}
