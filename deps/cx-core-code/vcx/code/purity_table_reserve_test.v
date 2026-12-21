module code

import cx

// purity_table_reserve_test.v — cx-private#2052: the builtin purity table is
// made at its row count, once, and the capability-gated rows are folded into
// it without a map of their own.
// builtin_purity_table() grew its map from 8 slots by doubling and built
// capability_gated_prims() — a whole name → capability map — only to walk its
// keys and drop it; the collector does not free a store abandoned at its
// realloc, and no collection runs before a small program's first output. A
// built fasta's first classified callee allocated 63 KB for a table that
// holds about 15 (allocation histogram, box-2 arm64: builtin_purity_table
// 40,328 B, capability_gated_prims 23,339 B): three 16 KB pages of a program
// whose whole peak is graded against Go's (peak 1.08 of Go, bar 1.05).
// Needs V's map.reserve to size the store (cx-home/v native-fable-g/map-reserve);
// the store's size is read through the map's layout, as
// module_scope_reserve_test does.

struct PtrDenseLayout {
	key_bytes   int
	value_bytes int
mut:
	cap         int
	len         int
	deletes     u32
	all_deleted &u8 = unsafe { nil }
	keys        &u8 = unsafe { nil }
	values      &u8 = unsafe { nil }
}

struct PtrMapLayout {
	key_bytes   int
	value_bytes int
mut:
	even_index      u32
	cached_hashbits u8
	shift           u8
	key_values      PtrDenseLayout
}

// a map passed by value is its header: the store it names is the caller's
fn ptr_purity_cap(m map[string]cx.Purity) int {
	return unsafe { &PtrMapLayout(&m) }.key_values.cap
}

// the spare slots a table made at its count may hold: the count is a constant
// beside the rows, raised when rows are added
const ptr_spare_max = 16

fn test_the_purity_table_is_made_at_its_row_count() {
	t := builtin_purity_table()
	got := ptr_purity_cap(t)
	assert t.len > 100, 'the table holds the builtins (${t.len} rows)'
	assert got >= t.len && got - t.len <= ptr_spare_max, 'the purity table holds ${t.len} rows in a store of ${got} slots — made at its row count it holds at most ${
		t.len + ptr_spare_max} (raise builtin_purity_rows_n to the row count when rows are added)'
}

fn test_the_shared_table_is_the_built_one() {
	t := builtin_purity_table()
	s := builtin_purity_rows_map()
	assert s.len == t.len, 'the shared table has the rows of the built one'
	got := ptr_purity_cap(s)
	assert got >= s.len && got - s.len <= ptr_spare_max, 'the shared purity table holds ${s.len} rows in a store of ${got} slots'
}

fn test_every_gated_primitive_is_an_impure_row() {
	// the fold's answer is the one the map of gated primitives gives
	t := builtin_purity_table()
	gated := capability_gated_prims()
	assert gated.len > 50, 'the gated primitives are listed (${gated.len})'
	for name, cap in gated {
		assert cap != '', '`${name}` names its capability'
		p := t[name] or { panic('`${name}` is gated under `${cap}` and has no purity row') }
		assert p == cx.Purity.impure_, '`${name}` is gated under `${cap}`: its row is impure'
	}
	assert (t['count'] or { cx.Purity.impure_ }) == cx.Purity.pure_, 'a pure row reads as before'
	assert 'no-such-builtin' !in t
}
