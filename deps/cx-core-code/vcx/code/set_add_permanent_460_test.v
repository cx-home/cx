@[has_globals]
module code

import cx

// set_add_permanent_460_test.v — https://github.com/cx-home/cx-core-code/issues/460:
// [$set:add] onto a grown string set (the key-only chunked store, cx-core-data
// map_chunk_store.v) whose store the collector holds PERMANENT. Past a chunk
// boundary the store's next chunk is allocated and stored into its chunk array
// by a C atomic store that codegen's write barrier never sees; a permanent
// object is never traced again (only the spans a barrier dirtied are
// re-scanned), so the chunk — and the members' key strings only it holds —
// were swept while the set still named them, and the next read of a member
// took reused memory: signal 11 in mk_element_packed_at, malloc_noscan of a
// negative size, in cx-platform/sync's staged run (7 of 12 runs). A store
// becomes permanent at an epoch (the interpreter's start-up, the loader site),
// or by landing in a slot that was dead but not yet swept when the epoch was
// taken (vgc_set_permanent's own caveat), so in that run it was a matter of
// timing; here an epoch is taken on purpose with the store built.
//
// The members are added by set:add's native (set_native_add_remove). After
// the epoch the test adds members into a new chunk, runs collections, and asks
// the collector whether the key string of a member only that chunk holds is
// still allocated (vgc_addr_status bit 0), then reads every member back.

const sap_mask = usize(0x5a5a_5a5a_5a5a_5a5a)

fn sap_add(s cx.Node, i int) cx.Node {
	return set_native_add_remove([s, cx.mk_string('m${i}')], 'add')
}

@[noinline]
fn sap_grow(s cx.Node, from int, to int) cx.Node {
	mut acc := s
	for i in from .. to {
		acc = sap_add(acc, i)
	}
	return acc
}

@[noinline]
fn sap_scrub(depth int) int {
	mut pad := [64]u64{}
	for i in 0 .. pad.len {
		pad[i] = u64(i)
	}
	if depth == 0 {
		return int(pad[3])
	}
	return sap_scrub(depth - 1) + int(pad[5])
}

@[noinline]
fn sap_collect(rounds int) {
	for _ in 0 .. rounds {
		sap_scrub(64)
		gc_collect()
	}
}

// sap_key_ptr answers member i's key string's address, masked (a test local
// holding it would keep it alive by itself)
@[noinline]
fn sap_key_ptr(s cx.Node, i int) usize {
	k := cx.map_set_member_key_at(s, i) or { return 0 }
	return usize(k.key_value.string_value().str) ^ sap_mask
}

fn sap_alive(hidden usize) bool {
	$if vgc ? {
		st := vgc_addr_status(voidptr(hidden ^ sap_mask))
		return st != 0xff && st & 1 == 1
	}
	return true
}

// The set is held by a heap box a global names, never by a test local: a
// promotion leaves young every object a stack or register word names
// (cx-home/v#113), and a young store is traced whole at every cycle.
@[heap]
struct SapBox {
mut:
	s cx.Node
}

__global sap_box = &SapBox(unsafe { nil })

@[noinline]
fn sap_box_set(n int) bool {
	sap_box = &SapBox{
		s: sap_grow(cx.mk_map([]cx.MapEntry{}), 0, n)
	}
	return cx.map_set_is_chunked(sap_box.s)
}

// sap_box_grow adds members from .. to by set:add to the boxed set; answers
// the masked address of the key of member to-1, or 0 when the members left
// the store (a copy, not an append: the test would read nothing)
@[noinline]
fn sap_box_grow(from int, to int) usize {
	ix := sap_box.s.map_node().idx
	sap_box.s = sap_grow(sap_box.s, from, to)
	if sap_box.s.map_node().idx != ix {
		return 0
	}
	return sap_key_ptr(sap_box.s, to - 1)
}

@[noinline]
fn sap_box_wrong(n int) []string {
	mut bad := []string{}
	for i in 0 .. n {
		k := cx.map_set_member_key_at(sap_box.s, i) or {
			bad << '${i}: none'
			continue
		}
		if k.key_type != .string_type || k.key_value.string_value() != 'm${i}' {
			bad << '${i}'
		}
		if bad.len >= 5 {
			break
		}
	}
	if !set_native_contains([sap_box.s, cx.mk_string('m4104')]).str().contains('true') {
		bad << 'set:contains m4104'
	}
	return bad
}

fn test_460_set_add_into_a_new_chunk_of_a_permanent_string_set_keeps_its_members() {
	// past the first 2,048-member chunk (cx-core-data map_chunk_shift 11): the
	// store in hand has room for two more (6,144 slots)
	n0 := 2100
	assert sap_box_set(n0), 'set:add did not grow a chunked store'
	$if vgc ? {
		vgc_set_permanent()
	}
	sap_collect(1)
	// into the third chunk (members 4,096 ..), in the same permanent store
	n1 := 4096 + 50
	hidden := sap_box_grow(n0, n1)
	assert hidden != 0, 'the members left the store (a copy, not an append): the test reads nothing'
	sap_collect(3)
	assert sap_alive(hidden), 'the key of member ${n1 - 1}, held by a chunk set:add stored into a permanent store, was swept'
	bad := sap_box_wrong(n1)
	assert bad.len == 0, 'members read wrong: ${bad}'
}
