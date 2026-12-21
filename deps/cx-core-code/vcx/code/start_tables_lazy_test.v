module code

// start_tables_lazy_test.v — cx-private#2068: the tables below are built on their
// first use (the cx-core-code#63 pattern), never by module initialisation, so a
// program that does not reach them — a built executable's start-up — carves no
// heap for them. A fresh test process has run every module's init(); none of
// these tables is built yet. The lookups then answer as the consts did.

fn test_start_builds_none_of_the_first_use_tables() {
	built := {
		'g_impure_dirs':                 g_impure_dirs != unsafe { nil }
		'g_pure_flow_dirs':              g_pure_flow_dirs != unsafe { nil }
		'g_time_builtin_arity':          g_time_builtin_arity != unsafe { nil }
		'g_html_named_entity_map':       g_html_named_entity_map != unsafe { nil }
		'g_pdf_extra_glyphs':            g_pdf_extra_glyphs != unsafe { nil }
		'g_stdlib_prim_prefix_owners':   g_stdlib_prim_prefix_owners != unsafe { nil }
		'g_mime_type_primary_ext':       g_mime_type_primary_ext != unsafe { nil }
		'g_effect_point_min_arity':      g_effect_point_min_arity != unsafe { nil }
	}
	mut early := []string{}
	for name, b in built {
		if b {
			early << name
		}
	}
	assert early.len == 0, 'built before their first use: ${early}'
	// first use builds each once and answers the table's rows
	assert impure_dirs_ro().len > 0
	assert pure_flow_dirs_ro().len > 0
	assert time_builtin_arity()['time-add'] == 2
	assert html_named_entity_map()['amp'] == '&'
	assert pdf_extra_glyphs()['lslash'] == 'ł'
	assert stdlib_prim_prefix_owners()['str'] == 'strings'
	assert mime_type_primary_ext()['text/plain'] == '.txt'
	assert effect_point_min_arity()['env-var-bool'] == 2
	p := g_time_builtin_arity
	assert time_builtin_arity().len > 0
	assert g_time_builtin_arity == p, 'a second use reads the published table, it does not rebuild'
}
