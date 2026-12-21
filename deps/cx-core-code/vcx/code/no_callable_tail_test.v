module code

// no_callable_tail_test.v — cx-core-code#233: the E_NO_CALLABLE refusal's
// tail (missing import + "did you mean", code.md §9.4's CXER0136 row) is read
// once per name and closure table pair, and read again whenever either table's
// key set changes — a key written in place, or the table replaced.

fn table_id_of_header(m map[string]&Closure) ClosureTableId {
	return closure_table_id(unsafe { &m })
}

fn test_the_map_mirror_reads_the_real_header() {
	assert sizeof(MapMirror) == sizeof(map[string]&Closure)
	mut m := map[string]&Closure{}
	m['a'] = &Closure{}
	a := closure_table_id(unsafe { &m })
	assert a.len == m.len && a.len == 1 && a.used == 1 && a.deletes == 0
	assert a.keys != unsafe { nil }
	// a second header over the same storage (a by-value parameter) names the same table
	assert table_id_of_header(m).same(a)
	c := m.clone()
	assert !closure_table_id(unsafe { &c }).same(a)
	m['b'] = &Closure{}
	assert !closure_table_id(unsafe { &m }).same(a)
	assert closure_table_id(unsafe { &m }).len == 2
	m['b'] = &Closure{ params: ['x'] } // a key rewritten: the same key set
	assert closure_table_id(unsafe { &m }).len == 2 && closure_table_id(unsafe { &m }).used == 2
}

fn test_the_tail_follows_the_tables_key_set() {
	mut sc := &Scope{}
	sc.closures['strings:split'] = &Closure{}
	mut env := MatchEnv{
		scope: sc
	}
	env.closures['parse-row'] = &Closure{}
	assert no_callable_tail('parse-rwo', &env) == ' — did you mean `parse-row`?'
	assert no_callable_tail('parse-rwo', &env) == ' — did you mean `parse-row`?' // read back
	assert no_callable_tail('strings:spilt', &env) == ' — did you mean `strings:split`?'
	// a second close candidate written in place into env.closures: a tie, so
	// no suggestion (cx.nearest_name) — the cached tail is not answered
	env.closures['parse-rew'] = &Closure{}
	assert no_callable_tail('parse-rwo', &env) == ''
	// the scope's table replaced whole (closures_put_all): read again
	mut add := map[string]&Closure{}
	add['strings:splat'] = &Closure{}
	sc.closures_put_all(add)
	assert no_callable_tail('strings:spilt', &env) == ''
	// a prefix with no module imported under it names the import
	assert no_callable_tail('nosuchmod:f', &env).contains('no module is imported as `nosuchmod`')
	// a different env with a table of the same length and other keys
	mut other := MatchEnv{
		scope: &Scope{}
	}
	other.closures['parse-roe'] = &Closure{}
	other.closures['zzz'] = &Closure{}
	assert no_callable_tail('parse-rwo', &other) == ' — did you mean `parse-roe`?'
	assert no_callable_tail('parse-rwo', &env) == ''
}
