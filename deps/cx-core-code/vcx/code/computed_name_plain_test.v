module code

// computed_name_plain_test.v — https://github.com/cx-home/cx-core-code/issues/471
// (a ten-attribute record cost 86,000 instructions a turn; each `[?attr 'name'
// …]` paid a trimmed copy of its name and a new string node for it, on every
// build, though the name was already a valid plain name). A computed element or
// attribute name that needs no change is used as it is; every other name — an
// edge space to trim, a non-NCName, true / false / null, a number, () — takes
// the coercion it took before, with the same answer.

fn cnp_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

fn cnp_build_bytes(n int) u64 {
	caps_set_all()
	effects_trace_disable()
	prog := "[?let [= \$ps [?to-sequence [?for [in \$k [\$range 1 ${n}]] [yield [?element 'audit' [?attr 'module' 'connector'] [?attr 'actor' 'principal:bus-operator'] [?attr 'subject' 'cx.orders.*'] [?attr 'a4' 'v'] [?attr 'a5' 'v'] [?attr 'a6' 'v'] [?attr 'a7' 'v'] [?attr 'a8' 'v'] [?attr 'a9' 'v'] [?attr 'a10' 'v']]]]]] [\$count \$ps]]"
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	assert got.trim_space() == '${n}', got
	return a
}

// the names a build takes unchanged and the ones it coerces answer as before
fn test_computed_names_answer_as_before() {
	for prog, want in {
		"[?element 'audit' [?attr 'module' 'connector']]":    "[audit module=connector]"
		"[?element 'a-b_c1' [?attr 'x-y' 1]]":                '[a-b_c1 x-y=1]'
		"[?element ' audit ' [?attr ' module ' 'c']]":        "[audit module=c]"
		"[?element :audit [?attr :module 'c']]":              "[audit module=c]"
		"[?element 'audit' [?attr () 'c']]":                  '[audit]'
		"[?element () [?attr 'module' 'c']]":                 '()'
		"[?element 'audit' [?attr 'module' 'a'] [?attr 'module' 'b']]": 'E214'
		"[?element 'audit' [?attr 'true' 'c']]":              'CXER0236'
		"[?element 'null' [?attr 'm' 'c']]":                  'CXER0236'
		"[?element 'audit' [?attr '1a' 'c']]":                'CXER0236'
		"[?element 'audit' [?attr 'a b' 'c']]":               'CXER0236'
		"[?element 'audit' [?attr '' 'c']]":                  'CXER0236'
		"[?element 'audit' [?attr 7 'c']]":                   'CXER0236'
		"[?element 'a:b' [?attr 'm' 'c']]":                   'CXER0236'
	} {
		got := cnp_eval(prog)
		assert got.contains(want), '${prog} -> ${got} (want ${want})'
	}
}

// bar: a build of an element with ten constant [?attr] names coerces no name —
// no trimmed copy and no new string node for one (coerce_computed_name ran
// eleven times a build: the element's name and ten attribute names)
fn test_constant_names_are_not_coerced() {
	g_cname_probe = true
	defer {
		g_cname_probe = false
	}
	cnp_build_bytes(10)
	c0 := g_cname_coerced
	bytes := cnp_build_bytes(1000)
	coerced := g_cname_coerced - c0
	println('471 read: 1,000 builds of a ten-attribute element coerced ${coerced} names (${bytes / 1000} B a build)')
	assert coerced == 0
	// a name that needs the coercion still takes it
	c1 := g_cname_coerced
	assert cnp_eval("[?element ' audit ' [?attr ' m ' 'c']]").contains('[audit m=c]')
	assert g_cname_coerced - c1 == 2
}
