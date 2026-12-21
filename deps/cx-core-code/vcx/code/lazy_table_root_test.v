module code

// lazy_table_root_test.v — cx-core-code#291: the stdlib tables built on first
// use (the cx-core-code#63 pattern) are published once through a global and
// reached through nothing else. The global is the table's only root. Held in a
// pointer-free word (u64) it stopped being a root when the fork's data-segment
// scan left pointer-free consts and globals out (cx-home/v#75, V 35ece14faa):
// the next collection freed the table under the global, and locale currency
// lookups ('unknown ISO 4217 code "USD"'), mime-007, ft-014 and html-021..023
// read empty in code_eval_fixtures_shards_test.v.
//
// The test builds every such table, drops every other reference, forces
// collections with allocation between them, then asks the collector whether
// each table's block is still allocated. It reads the globals only after the
// collections, so the only roots are the globals themselves.

@[noinline]
fn ltr_build() int {
	mut n := 0
	n += loc_currency_table().len
	n += loc_language_display().len
	n += loc_region_display().len
	n += html_default_allowed_tags().len
	n += html_global_attrs().len
	n += html_default_url_schemes().len
	n += html_default_data_mimes().len
	n += html_css_allowed_props().len
	n += mime_builtin_types().len
	n += ft_stopwords_en_set().len
	n += impure_dirs_ro().len
	n += pure_flow_dirs_ro().len
	n += time_builtin_arity().len
	n += html_named_entity_map().len
	n += pdf_extra_glyphs().len
	n += stdlib_prim_prefix_owners().len
	n += mime_type_primary_ext().len
	n += effect_point_min_arity().len
	return n
}

@[noinline]
fn ltr_churn() int {
	mut total := 0
	for r in 0 .. 32 {
		mut m := map[string]string{}
		for i in 0 .. 256 {
			m['k${r}_${i}'] = 'v${i}'
		}
		total += m.len
	}
	return total
}

@[noinline]
fn ltr_collect() {
	for _ in 0 .. 3 {
		_ = ltr_churn()
		gc_collect()
	}
}

// ltr_freed names every table whose block the collector no longer counts as
// allocated (bit 0 of vgc_addr_status; 0xff = not a heap address).
@[noinline]
fn ltr_freed() []string {
	addrs := {
		'g_loc_currency_table':        voidptr(g_loc_currency_table)
		'g_loc_language_display':      voidptr(g_loc_language_display)
		'g_loc_region_display':        voidptr(g_loc_region_display)
		'g_html_default_allowed_tags': voidptr(g_html_default_allowed_tags)
		'g_html_global_attrs':         voidptr(g_html_global_attrs)
		'g_html_default_url_schemes':  voidptr(g_html_default_url_schemes)
		'g_html_default_data_mimes':   voidptr(g_html_default_data_mimes)
		'g_html_css_allowed_props':    voidptr(g_html_css_allowed_props)
		'g_mime_builtin_types':        voidptr(g_mime_builtin_types)
		'g_ft_stopwords_en':           voidptr(g_ft_stopwords_en)
		'g_impure_dirs':               voidptr(g_impure_dirs)
		'g_pure_flow_dirs':            voidptr(g_pure_flow_dirs)
		'g_time_builtin_arity':        voidptr(g_time_builtin_arity)
		'g_html_named_entity_map':     voidptr(g_html_named_entity_map)
		'g_pdf_extra_glyphs':          voidptr(g_pdf_extra_glyphs)
		'g_stdlib_prim_prefix_owners': voidptr(g_stdlib_prim_prefix_owners)
		'g_mime_type_primary_ext':     voidptr(g_mime_type_primary_ext)
		'g_effect_point_min_arity':    voidptr(g_effect_point_min_arity)
	}
	mut freed := []string{}
	$if vgc ? {
		for name, p in addrs {
			st := vgc_addr_status(p)
			if st == 0xff || st & 1 == 0 {
				freed << '${name} (status 0x${st.hex()})'
			}
		}
	} $else {
		_ = addrs.len
	}
	return freed
}

fn test_lazy_stdlib_tables_survive_collection() {
	assert ltr_build() > 0
	ltr_collect()
	freed := ltr_freed()
	assert freed.len == 0, 'tables freed while their global still points at them: ${freed}'
	// and the lookups the fixtures make still answer
	assert 'USD' in loc_currency_table()
	assert 'text/html' in mime_builtin_types().values()
	assert 'the' in *ft_stopwords_en_set()
	assert 'p' in html_default_allowed_tags()
	assert html_named_entity_map()['amp'] == '&'
	assert time_builtin_arity()['time-add'] == 2
}
