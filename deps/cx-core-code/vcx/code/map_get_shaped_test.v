module code

// map_get_shaped_test.v — https://github.com/cx-home/cx-core-code/issues/373:
// a one-key read of a shape-shared map (cx-core-data#91: the records a decode
// makes share one key shape) allocates nothing per call. `[$map:get]`,
// `[$map:contains]` and `[$map:size]` took their operand through
// map_node(), which for a shaped map builds a fresh MapNode and the whole
// entry list (ShapedMap.materialized) on EVERY call: a record read with six
// `$map-get` copied its map six times (~17 % of the cx-platform-db#18
// walk-record write, pdb18-w1's box-p profile).
//   a — the answers: every key, an absent key, contains, size — the same as
//       the plain map of the same entries
//   b — bytes allocated per get: flat in the map's width (6 keys vs 60 keys)
//       and under 64 bytes a call
import cx

fn mgs_names(n int) []string {
	mut out := []string{cap: n}
	for i in 0 .. n {
		out << 'k${i}'
	}
	out[0] = 'id'
	return out
}

// mgs_maps — the shaped map of `names` bound to 'v<i>' and the plain map of
// the same entries
fn mgs_maps(names []string) (cx.Node, cx.Node) {
	sh := cx.mk_map_shape_strings(names) or { panic('shape') }
	mut vals := []cx.Node{cap: names.len}
	mut es := []cx.MapEntry{cap: names.len}
	for i, nm in names {
		vals << cx.mk_string('v${i}')
		es << cx.mk_entry(nm, cx.mk_string('v${i}'))
	}
	shaped := cx.mk_shaped_map(sh, vals)
	assert shaped.map_is_shaped(), 'the test map is not shape-shared'
	return shaped, cx.mk_map(es)
}

fn mgs_render(n cx.Node) string {
	return render_canonical(n)
}

fn test_a_shaped_reads_answer_as_the_plain_map() {
	for width in [6, 60] {
		names := mgs_names(width)
		shaped, plain := mgs_maps(names)
		for k in names {
			got := map_native_get([shaped, cx.mk_string(k)])
			want := map_native_get([plain, cx.mk_string(k)])
			assert mgs_render(got) == mgs_render(want), 'a: get ${k} of ${width}: ${mgs_render(got)} vs ${mgs_render(want)}'
			assert mgs_render(map_native_contains([shaped, cx.mk_string(k)])) == 'true', 'a: contains ${k}'
		}
		for k in ['nope', 'K0', ''] {
			got := map_native_get([shaped, cx.mk_string(k)])
			want := map_native_get([plain, cx.mk_string(k)])
			assert mgs_render(got) == mgs_render(want), 'a: absent ${k} of ${width}: ${mgs_render(got)} vs ${mgs_render(want)}'
			assert mgs_render(map_native_contains([shaped, cx.mk_string(k)])) == mgs_render(map_native_contains([plain, cx.mk_string(k)])), 'a: contains ${k}'
		}
		// an int key against string keys: the plain map's answer
		assert mgs_render(map_native_get([shaped, cx.mk_int(0)])) == mgs_render(map_native_get([plain, cx.mk_int(0)])), 'a: int key of ${width}'
		assert mgs_render(map_native_size([shaped])) == '${width}', 'a: size ${width}'
	}
}

// mgs_bytes_per_get — bytes allocated per [$map:get] of key `id` on `m`
fn mgs_bytes_per_get(m cx.Node) u64 {
	key := cx.mk_string('id')
	args := [m, key]
	_ := map_native_get(args) // the first read may build what a map keeps
	calls := 1000
	before := gc_total_allocated()
	for _ in 0 .. calls {
		_ := map_native_get(args)
	}
	return (gc_total_allocated() - before) / u64(calls)
}

fn test_b_a_shaped_get_allocates_nothing_per_call() {
	s6, _ := mgs_maps(mgs_names(6))
	s60, _ := mgs_maps(mgs_names(60))
	b6 := mgs_bytes_per_get(s6)
	b60 := mgs_bytes_per_get(s60)
	assert b6 < 64 && b60 < 64, 'b: a get of a shaped map allocates ${b6} bytes a call at 6 keys, ${b60} at 60 (the map is copied per read)'
}
