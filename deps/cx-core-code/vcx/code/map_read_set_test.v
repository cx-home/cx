module code

// map_read_set_test.v — https://github.com/cx-home/cx-core-code/issues/397:
// a read of a set — `[$map:contains $s $k]`, `[$map:size $s]`, `[$map:get $s $k]`
// on a map whose every member is bound to true — costs the same whatever the
// set's size. Such a map lives in the key-only set store (cx-core-data
// map_chunk_store.v), which builds its entry list once per NODE, and every put
// answers a new node; contains / size / get read entries() before their probe,
// so the first read of each new node materialized the whole set (72 B a
// member). mchain-b.cx (a fold of 200 true puts a round, each round's map read
// by 200 contains) paid it once a round: 3.5x mchain-f.cx (false values) at
// 12,000 keys on x86-64, against #375's bar of 2x.
//   a — bytes allocated by the first contains / size / get of a fresh set node
//       at 12,000 members within 2x of those at 2,000, and under 4 KB
//   b — the answers: present, absent, size and value as before
import cx

fn mrs_fold(n int) cx.Node {
	mut m := cx.mk_empty_map()
	for i in 0 .. n {
		m = map_native_put([m, cx.mk_string('k-${i}'), cx.mk_bool(true)])
	}
	return m
}

// mrs_bytes_first_read — bytes allocated by `read` on a node no read has
// touched (a put of one fresh key makes it), averaged over 20 such nodes
fn mrs_bytes_first_read(m_ cx.Node, tag string, read fn (cx.Node) cx.Node) u64 {
	mut m := m_
	mut total := u64(0)
	for i in 0 .. 20 {
		m = map_native_put([m, cx.mk_string('${tag}-${i}'), cx.mk_bool(true)])
		before := gc_total_allocated()
		_ := read(m)
		total += gc_total_allocated() - before
	}
	return total / 20
}

fn mrs_contains(m cx.Node) cx.Node {
	return map_native_contains([m, cx.mk_string('k-1')])
}

fn mrs_size(m cx.Node) cx.Node {
	return map_native_size([m])
}

fn mrs_get(m cx.Node) cx.Node {
	return map_native_get([m, cx.mk_string('k-1')])
}

fn test_a_a_set_read_costs_the_same_at_any_size() {
	small := mrs_fold(2000)
	big := mrs_fold(12000)
	assert cx.map_set_is_chunked(big), 'a: the fold of true puts is not in the key-only set store'
	for name in ['contains', 'size', 'get'] {
		read := match name {
			'contains' { mrs_contains }
			'size' { mrs_size }
			else { mrs_get }
		}
		b2 := mrs_bytes_first_read(small, 's${name}', read)
		b12 := mrs_bytes_first_read(big, 'b${name}', read)
		assert b12 < 4096 && b12 <= 2 * b2 + 512, 'a: the first ${name} of a set node allocates ${b2} bytes at 2,000 members and ${b12} at 12,000 (the set is materialized per node)'
	}
}

fn test_b_set_reads_answer_as_before() {
	m := map_native_put([mrs_fold(3000), cx.mk_string('x'), cx.mk_bool(true)])
	assert render_canonical(map_native_size([m])) == '3001', 'b: size'
	for k in ['k-0', 'k-1499', 'k-2999', 'x'] {
		assert render_canonical(map_native_contains([m, cx.mk_string(k)])) == 'true', 'b: contains ${k}'
		assert render_canonical(map_native_get([m, cx.mk_string(k)])) == 'true', 'b: get ${k}'
	}
	assert render_canonical(map_native_contains([m, cx.mk_string('k-3000')])) == 'false', 'b: absent contains'
	assert render_canonical(map_native_get([m, cx.mk_string('k-3000')])) == render_canonical(map_absent), 'b: absent get'
	assert render_canonical(map_native_contains([m, cx.mk_int(7)])) == 'false', 'b: another kind is absent'
}
