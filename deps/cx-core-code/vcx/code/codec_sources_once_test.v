module code

import sync.stdatomic

// codec_sources_once_test.v — the five synthesized codec module sources
// (cx-stdlib/cx, xml, yaml, toml, md) are built once per process, not once
// per seeded module table (cx-private#1934, the start-up floor): the empty
// program seeded two tables and synthesized every codec surface twice —
// 37 KB of start-up allocation, the largest cx-core-code item after the
// builtin purity table. The sources are process-wide, so this file holds
// this one test: it runs in a fresh process.

fn test_two_seeded_module_tables_synthesize_each_codec_source_once() {
	n := u64(bundled_codec_module_names().len)
	t1 := new_seeded_module_table()
	t2 := new_seeded_module_table()
	built := stdatomic.load_u64(&g_codec_src_built)
	assert built == n, 'two seeded module tables synthesized the codec sources ${built} times for ${n} codecs'
	// both tables hold the same, complete source for every codec
	for fmt in bundled_codec_module_names() {
		key := 'cx-stdlib/${fmt}'
		s1 := t1.registered_sources[key] or { panic('table 1 lacks ${key}') }
		s2 := t2.registered_sources[key] or { panic('table 2 lacks ${key}') }
		assert s1 == s2
		assert s1 == codec_module_source(fmt), '${key}: the shared source differs from its synthesis'
		assert s1.contains('[?def parse ')
	}
}
