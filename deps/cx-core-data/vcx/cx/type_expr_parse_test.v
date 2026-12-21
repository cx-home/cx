module cx

// type_expr_parse_test.v — what a def head's parameter types cost to parse
// (cx-private#1934, the start-up profile: 14 % of an imports-only start-up is
// parsing each def's parameter types, half of it a collection the parse
// triggers). The module loader reads every bundled def's head at start-up, so
// each annotation is parsed once, and a bare kind (`int`, `string`, the common
// annotation) is parsed without allocating.

fn test_a_def_head_parses_each_parameter_annotation_once() {
	before := type_expr_parses
	d := parse_def_head('[?def f pure (\$a::int \$b::[sequence float] \$c::Order \$d::string=\'x\' *\$r::any) \$a]') or {
		panic(err.msg())
	}
	parses := type_expr_parses - before
	assert d.params.len == 5
	assert parses == 5, 'a head of 5 annotated parameters parsed ${parses} type expressions'
	// the structural slot is still set for each
	for p in d.params {
		assert p.type_expr != none, 'parameter ${p.name} lost its structural type'
	}
}

fn test_an_unknown_kind_annotation_still_refuses_once_parsed() {
	parse_def_head('[?def f (\$x::nubmer) \$x]') or {
		assert err.msg().contains('unknown kind name'), err.msg()
		return
	}
	assert false, '::nubmer loaded'
}

fn type_parse_bytes(src string) f64 {
	n := 2000
	mut least := f64(-1)
	for _ in 0 .. 3 {
		before := gc_total_allocated()
		for _ in 0 .. n {
			_ = parse_type_expr(src) or { panic(err.msg()) }
		}
		per := f64(gc_total_allocated() - before) / f64(n)
		if least < 0 || per < least {
			least = per
		}
	}
	return least
}

fn test_a_bare_kind_parses_without_allocating() {
	assert gc_total_allocated() > 0, 'no collector meters allocation'
	for src in ['int', 'string', 'any', 'Order'] {
		t := parse_type_expr(src) or { panic(err.msg()) }
		assert t.source == src
		assert t.name or { '' } == src
		per := type_parse_bytes(src)
		eprintln('type_expr_parse: ${per:.1f} B a parse of `${src}`')
		assert per == 0.0, 'a parse of `${src}` allocated ${per:.1f} B'
	}
}

fn test_a_padded_bare_kind_keeps_its_trimmed_source() {
	t := parse_type_expr('  int ') or { panic(err.msg()) }
	assert t.source == 'int'
	assert t.name or { '' } == 'int'
	assert t.loc or { TypeLoc{} } == TypeLoc{
		start: 0
		end:   6
	}
}
