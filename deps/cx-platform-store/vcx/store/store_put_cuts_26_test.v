module store

// cx-platform-store#26 put-docs cuts: each faster form answers what the form it
// replaces answers — the refs level's sorted index (cold_sort_keyed vs a plain
// sort by key), a text field's exactness (store_text_untrimmed vs trim_space)
// and a lineage act's record (store_lineage_act_record vs the interpolation).

fn pc26_keys_sorted_plain(keys []string) []string {
	mut k := keys.clone()
	k.sort(a < b)
	return k
}

fn pc26_keys_sorted_keyed(keys []string) []string {
	mut idx := []ColdSortKey{}
	for i, k in keys {
		idx << ColdSortKey{
			key: k
			at:  i
		}
	}
	cold_sort_keyed(mut idx)
	return idx.map(keys[it.at])
}

fn test_cold_sort_keyed_orders_as_the_keys_do_26() {
	mut sets := [][]string{}
	mut sha := []string{}
	for i in 0 .. 500 {
		sha << 'sha2-256:' + '${u64(i + 7) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
	}
	sets << sha
	mut al := []string{}
	for i in 0 .. 300 {
		al << 'o-${(i * 7919) % 1000}'
	}
	sets << al
	sets << ['', 'a', 'a\x00', 'a\x00\x00', 'a\x01', 'ab', 'abcdefgh', 'abcdefghi', 'abcdefgh\x00',
		'abcdefgg\xff', 'b', '']
	sets << ['same-prefix-1', 'same-prefix-1', 'same-prefix-10', 'same-prefix-', 'same-prefix-2']
	sets << ['zz', 'z', 'zzzzzzzzzzzzzzzz', 'zzzzzzzzzzzzzzzy', 'zzzzzzzzzzzzzzz']
	sets << ['only']
	sets << []string{}
	for keys in sets {
		assert pc26_keys_sorted_keyed(keys) == pc26_keys_sorted_plain(keys), keys.str()
	}
	// ties keep their encode order (positions ascending among equal keys)
	mut idx := [ColdSortKey{
		key: 'k'
		at:  0
	}, ColdSortKey{
		key: 'j'
		at:  1
	}, ColdSortKey{
		key: 'k'
		at:  2
	}]
	cold_sort_keyed(mut idx)
	assert idx.map(it.at) == [1, 0, 2]
}

fn test_store_text_untrimmed_agrees_with_trim_space_26() {
	mut texts := ['', ' ', 'a', ' a', 'a ', '\ta', 'a\n', 'c1', 'café ✓', '\xa0x', 'x\x85',
		'a b', '\x0bq', 'q\x0c', '\rq', 'q\x00', '\x00q']
	for c in 0 .. 256 {
		texts << u8(c).ascii_str() + 'mid'
		texts << 'mid' + u8(c).ascii_str()
		texts << u8(c).ascii_str()
	}
	for t in texts {
		assert store_text_untrimmed(t) == (t.len > 0 && t.trim_space() == t), t.bytes().str()
	}
}

fn test_store_lineage_act_record_as_the_interpolation_writes_it_26() {
	acts := [
		StoreAdvance{
			plane: 'docs'
			kind:  'insert'
			hash:  'sha2-256:abc'
			root:  []u8{len: 32, init: u8(index * 37)}
			pos:   1
		},
		StoreAdvance{
			plane: 'aliases'
			kind:  'advance'
			name:  'o-17'
			hash:  'sha2-256:def'
			pos:   1234567890123
			ppos:  9876543210
		},
		StoreAdvance{
			plane: 'refs'
			kind:  'retract'
			name:  'café'
			pos:   0
		},
		StoreAdvance{
			plane: 'docs'
			kind:  'insert'
			root:  [u8(0), 0xff, 0x0f, 0xf0]
			pos:   -5
		},
		StoreAdvance{
			plane: 'aliases'
			kind:  'insert'
			name:  'n'
			pos:   9223372036854775807
			ppos:  1
		},
	]
	for a in acts {
		assert store_lineage_act_record(a) == store_lineage_act_record_text(a), a.str()
	}
}
