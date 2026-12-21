module code

import cx

// group_index_alloc_test.v — cx-home/cx-core-code#225 (group 2): a group-by's
// key index is read in place. Every new key missed an if-guard read first, and
// the missed read built a heap error value the generated code freed again —
// one per distinct key, so on high-cardinality data one per row.

// ref_fused_group is fused_group as it read before the fix (the reference).
fn ref_fused_group(mut part FusedPart, k string, off i64, row int, nsum int) int {
	if g := part.tindex[k] {
		return g
	}
	g := part.keys.len
	ks := k.clone()
	part.tindex[ks] = g
	part.keys << ks
	part.counts << 0
	part.first << off
	part.frow << row
	for _ in 0 .. nsum {
		part.sums << 0
		part.dsums << cx.DecFix{}
	}
	return g
}

fn test_fused_group_answers_as_before() {
	mut a := FusedPart{}
	mut b := FusedPart{}
	for i, k in ['x', 'y', 'x', 'z', 'y', 'x', '', 'w'] {
		ga := fused_group(mut a, k, i64(i * 10), i, 2)
		gb := ref_fused_group(mut b, k, i64(i * 10), i, 2)
		assert ga == gb, 'group of ${k}'
	}
	assert a.keys == b.keys
	assert a.first == b.first
	assert a.frow == b.frow
	assert a.sums.len == b.sums.len
}

fn group_allocated(f fn () int) (u64, int) {
	gc_collect()
	before := gc_total_allocated()
	n := f()
	after := gc_total_allocated()
	return u64(after - before), n
}

fn test_fused_group_new_keys_allocate_no_error_value() {
	keys := []string{len: 5_000, init: 'key-${index}'}
	rbytes, rn := group_allocated(fn [keys] () int {
		mut p := FusedPart{}
		for i, k in keys {
			ref_fused_group(mut p, k, i64(i), i, 0)
		}
		return p.keys.len
	})
	nbytes, nn := group_allocated(fn [keys] () int {
		mut p := FusedPart{}
		for i, k in keys {
			fused_group(mut p, k, i64(i), i, 0)
		}
		return p.keys.len
	})
	assert rn == 5_000 && nn == rn
	// each new key's missed read built a 24-byte error value
	assert nbytes + u64(20 * keys.len) <= rbytes, 'new keys allocated ${nbytes} bytes, before ${rbytes}'
}

// The `m[k] or { default }` spelling is the same codegen: a miss builds an
// error value and frees it. The per-row group reads that spell it that way
// (eval_for_comp_fused, fl_groups_of, table_pivot, table_asof_join) read in
// place; this pins the mechanism they rely on — an or-default read of a
// missing key allocates, a value_ptr read does not.
fn test_or_default_read_allocates_on_miss_and_value_ptr_does_not() {
	m := {
		'present': 1
	}
	mut keys := []string{len: 5_000, init: 'absent-${index}'}
	obytes, on := group_allocated(fn [m, keys] () int {
		mut t := 0
		for k in keys {
			gi := m[k] or { -1 }
			t += gi
		}
		return t
	})
	pbytes, pn := group_allocated(fn [m, keys] () int {
		mut t := 0
		for k in keys {
			gp := unsafe { &int(m.value_ptr(k)) }
			gi := if isnil(gp) { -1 } else { *gp }
			t += gi
		}
		return t
	})
	assert on == -5_000 && pn == on
	assert obytes >= u64(20 * keys.len), 'an or-default miss allocated ${obytes} bytes over ${keys.len} reads'
	assert pbytes < 4096, 'value_ptr reads allocated ${pbytes} bytes'
}

// The shared registries (state_locks.v) read `if k in m { v := m[k] }`: the
// membership test allocates nothing on a miss and the read cannot miss — the
// form the if-guard read is rewritten to there (cx-core-code#225; the #209
// crash was this free under concurrent mark).
fn test_in_then_index_read_allocates_nothing_on_a_miss() {
	m := {
		'present': 7
	}
	keys := []string{len: 5_000, init: 'absent-${index}'}
	bytes, n := group_allocated(fn [m, keys] () int {
		mut t := 0
		for k in keys {
			if k in m {
				t += m[k]
			}
		}
		if 'present' in m {
			t += m['present']
		}
		return t
	})
	assert n == 7
	assert bytes < 4096, 'in-then-index reads allocated ${bytes} bytes'
}
