@[has_globals]
module code

import cx

// map_put_valued_permanent_461_test.v — https://github.com/cx-home/cx-core-code/issues/461
// (keeper read, core-seat-12131515q): a map:put into a wide string map that
// lives in the VALUED chunked store (cx-core-data map_chunk_store.v ValChunk)
// whose store the collector holds PERMANENT. The member's value Node is
// written into its ValChunk by a plain V store, and so is the partial chunk a
// grow copies; a permanent object is never traced again unless a barrier
// dirtied its span (the class of https://github.com/cx-home/cx-core-code/issues/460).
// An epoch is taken on purpose with the store built, then:
//   a — map:puts of fresh heap keys and values into the same permanent store,
//       crossing into a chunk the epoch never saw; collections; the value of
//       the last member is still allocated and every member reads its value
//   b — map:puts past the store's chunk array (the store grows: full chunks
//       are shared by pointer, the partial one copied); collections; the value
//       of a member of the copied partial chunk and of the last member are
//       still allocated and every member reads its value

const mvp_mask = usize(0x5a5a_5a5a_5a5a_5a5a)

fn mvp_put(m cx.Node, i int) cx.Node {
	return map_native_put([m, cx.mk_string('k${i}'), cx.mk_string('value-${i}-${i * 7}')])
}

@[noinline]
fn mvp_grow(m cx.Node, from int, to int) cx.Node {
	mut acc := m
	for i in from .. to {
		acc = mvp_put(acc, i)
	}
	return acc
}

@[noinline]
fn mvp_scrub(depth int) int {
	mut pad := [64]u64{}
	for i in 0 .. pad.len {
		pad[i] = u64(i)
	}
	if depth == 0 {
		return int(pad[3])
	}
	return mvp_scrub(depth - 1) + int(pad[5])
}

@[noinline]
fn mvp_collect(rounds int) {
	for _ in 0 .. rounds {
		mvp_scrub(64)
		gc_collect()
	}
}

// mvp_val_ptr answers member i's value string's address, masked (a test local
// holding it would keep it alive by itself)
@[noinline]
fn mvp_val_ptr(m cx.Node, i int) usize {
	e := cx.map_valued_entry_at(m, i) or { return 0 }
	return usize(e.value.string_value().str) ^ mvp_mask
}

fn mvp_alive(hidden usize) bool {
	$if vgc ? {
		st := vgc_addr_status(voidptr(hidden ^ mvp_mask))
		return st != 0xff && st & 1 == 1
	}
	return true
}

// The map is held by a heap box a global names, never by a test local: a
// promotion leaves young every object a stack or register word names
// (cx-home/v#113), and a young store is traced whole at every cycle.
@[heap]
struct MvpBox {
mut:
	m cx.Node
}

__global mvp_box = &MvpBox(unsafe { nil })

@[noinline]
fn mvp_box_set(n int) bool {
	mvp_box = &MvpBox{
		m: mvp_grow(cx.mk_map([]cx.MapEntry{}), 0, n)
	}
	return cx.map_is_valued_chunked(mvp_box.m)
}

// mvp_box_grow puts members from .. to into the boxed map; answers whether
// the store stayed the same one (an append, not a grow or a copy)
@[noinline]
fn mvp_box_grow(from int, to int) bool {
	ix := mvp_box.m.map_node().idx
	mvp_box.m = mvp_grow(mvp_box.m, from, to)
	return mvp_box.m.map_node().idx == ix
}

// mvp_box_older appends member n to the boxed map, then puts the same member
// from the value before it (its claim is lost: the store grows) and boxes that
@[noinline]
fn mvp_box_older(n int) {
	older := mvp_box.m
	mvp_box.m = mvp_put(mvp_box.m, n)
	ix := mvp_box.m.map_node().idx
	mvp_box.m = mvp_put(older, n)
	assert mvp_box.m.map_node().idx != ix, 'b1: the put from the older value did not grow the store'
}

@[noinline]
fn mvp_box_ptr(i int) usize {
	return mvp_val_ptr(mvp_box.m, i)
}

@[noinline]
fn mvp_box_wrong(n int) []string {
	mut bad := []string{}
	for i in 0 .. n {
		e := cx.map_valued_entry_at(mvp_box.m, i) or {
			bad << '${i}: none'
			continue
		}
		if e.key_value.string_value() != 'k${i}' || e.value.string_value() != 'value-${i}-${i * 7}' {
			bad << '${i}'
		}
		if bad.len >= 5 {
			break
		}
	}
	got := map_native_get([mvp_box.m, cx.mk_string('k${n - 1}')])
	if got.string_value() != 'value-${n - 1}-${(n - 1) * 7}' {
		bad << 'map:get k${n - 1}'
	}
	return bad
}

fn test_461_a_put_into_a_new_chunk_of_a_permanent_valued_store_keeps_its_values() {
	// a fold of 3,000 puts: the valued store forms at the full copy of the
	// 2,226-entry buffer, with room for 6,144 members (three 2,048-member
	// chunks, cx-core-data map_chunk_shift 11); the epoch sees chunks 0 and 1
	n0 := 3000
	assert mvp_box_set(n0), 'the fold did not move into a valued chunked store'
	$if vgc ? {
		vgc_set_permanent()
	}
	mvp_collect(1)
	// into the third chunk (members 4,096 ..), in the same permanent store
	n1 := 4096 + 50
	assert mvp_box_grow(n0, n1), 'the members left the store (a grow or a copy, not an append): the test reads nothing'
	hidden := mvp_box_ptr(n1 - 1)
	assert hidden != 0
	mvp_collect(3)
	assert mvp_alive(hidden), 'the value of member ${n1 - 1}, stored into a ValChunk of a permanent store, was swept'
	bad := mvp_box_wrong(n1)
	assert bad.len == 0, 'a: members read wrong: ${bad}'
	// b1 — a put from an older value of the permanent store loses its claim:
	// the store grows, sharing the two full chunks by pointer and copying the
	// partial third (members 4,096 .. 4,145) into a fresh chunk
	mvp_box_older(n1)
	assert cx.map_is_valued_chunked(mvp_box.m), 'b1: the grown map left the valued store'
	part := mvp_box_ptr(4096 + 10)
	assert part != 0
	mvp_collect(3)
	assert mvp_alive(part), 'b1: the value of member ${4096 + 10}, in the partial chunk the grow copied, was swept'
	bad1 := mvp_box_wrong(n1 + 1)
	assert bad1.len == 0, 'b1: members read wrong: ${bad1}'
	// b2 — past the grown store's chunk array (8,294 asked: 10,240 slots):
	// the store grows again, every chunk shared by pointer
	n2 := 10240 + 300
	assert !mvp_box_grow(n1 + 1, n2), 'b2: the store did not grow past its chunk array'
	assert cx.map_is_valued_chunked(mvp_box.m), 'b2: the grown map left the valued store'
	last := mvp_box_ptr(n2 - 1)
	early := mvp_box_ptr(2500)
	assert last != 0 && early != 0
	mvp_collect(3)
	assert mvp_alive(last), 'b2: the value of member ${n2 - 1} was swept'
	assert mvp_alive(early), 'b2: the value of member 2500 (a chunk the epoch saw, shared twice) was swept'
	bad2 := mvp_box_wrong(n2)
	assert bad2.len == 0, 'b2: members read wrong: ${bad2}'
}
