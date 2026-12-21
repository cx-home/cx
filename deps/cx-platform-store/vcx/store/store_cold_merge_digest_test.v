module store

// store.md §10.1 ("Digests are stored as 32 bytes"; Refs images): a doc key,
// an alias value or any u16-length field that holds a sha2-256 address is
// stored as its 32 bytes. A level merge reads those digests as stored and
// writes them as they are (cx-platform-store#17): the merged image is the one
// encoding the same records from their text writes, byte for byte, and it
// answers every key and alias of the pair from the upper level first.

fn cmd_addr(i int) string {
	return 'sha2-256:' + '${u64(i + 7) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn cmd_root(i int, salt int) []u8 {
	return []u8{len: 32, init: u8(i * 31 + salt)}
}

fn cmd_lower() &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. 300 {
		docs << ColdDoc{
			key:  cmd_addr(i)
			root: cmd_root(i, 1)
			blob: i % 9 == 0
		}
		if i % 10 == 0 {
			docs << ColdDoc{
				key:  'ref/${i}'
				root: cmd_root(i, 2)
			}
		}
		als << ColdAlias{
			name:  'orders/${i}'
			value: cmd_addr(i)
		}
		if i % 7 == 0 {
			als << ColdAlias{
				name:  'names/${i}'
				value: 'plain text ${i}'
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, 'lower') or { panic(err) }
}

fn cmd_upper() &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 300 .. 400 {
		docs << ColdDoc{
			key:  cmd_addr(i)
			root: cmd_root(i, 3)
		}
		als << ColdAlias{
			name:  'orders/${i}'
			value: cmd_addr(i)
		}
	}
	// overrides of the lower level's records, keeping their positions
	for i in 0 .. 50 {
		docs << ColdDoc{
			key:  cmd_addr(i)
			root: cmd_root(i, 4)
			blob: i % 2 == 0
			over: true
		}
		als << ColdAlias{
			name:  'orders/${i}'
			value: cmd_addr(1000 + i)
			over:  true
		}
	}
	docs << ColdDoc{
		key:  'ref/20'
		root: cmd_root(20, 5)
		over: true
	}
	als << ColdAlias{
		name:  'names/14'
		value: 'other text'
		over:  true
	}
	img := cold_refs_encode_level(docs, als, [['sha2-256:' + 'ab'.repeat(32), 'tomb']],
		[cmd_addr(60), cmd_addr(61)], ['orders/70'], 410, 400)
	return cold_refs_mem(img, 'upper') or { panic(err) }
}

fn test_a_merged_level_stores_the_digests_it_read_byte_for_byte() {
	mut s := cold_stack_of([cmd_lower(), cmd_upper()], ['lower', 'upper'], ['1', '2'])
	defer {
		s.close()
	}
	x := cold_merge_top(s) or { panic(err) }
	m := cold_refs_mem(x, 'merged') or { panic(err) }
	// the same records, written from their text alone
	mut drecs := []int{cap: m.ndocs}
	for i in 0 .. m.ndocs {
		drecs << m.doc_sorted_rec(i)
	}
	drecs.sort()
	mut docs := []ColdDoc{}
	for rec in drecs {
		docs << ColdDoc{
			key:  m.doc_key_at(rec)
			root: m.doc_root_at(rec)
			blob: m.doc_blob_at(rec)
			over: !m.doc_new_at(rec)
		}
	}
	mut arecs := []int{cap: m.nalias}
	for i in 0 .. m.nalias {
		arecs << m.alias_sorted_rec(i)
	}
	arecs.sort()
	mut als := []ColdAlias{}
	for rec in arecs {
		als << ColdAlias{
			name:  m.alias_name_at(rec)
			value: m.alias_value_at(rec)
			over:  m.alias_nlen(rec) != m.im.u32(rec)
		}
	}
	mut dd := []string{}
	for i in 0 .. m.ndd {
		dd << m.dead_doc_at(i)
	}
	mut da := []string{}
	for i in 0 .. m.nda {
		da << m.dead_alias_at(i)
	}
	y := cold_refs_encode_level(docs, als, m.erased() or { panic(err) }, dd, da, m.live_d,
		m.live_a)
	assert x.len == y.len, 'merged ${x.len} bytes, text-encoded ${y.len}'
	assert x == y, 'the merged image is the text encoding, byte for byte'
	// every address key is stored as its 32 bytes
	for rec in drecs {
		if m.doc_key_at(rec).starts_with('sha2-256:') {
			assert m.doc_kd_at(rec).len == 32
		} else {
			assert m.doc_kd_at(rec).len == 0
		}
	}
	// the upper level answers first
	// what the upper level removes is gone from the pair
	assert m.doc_find(cmd_addr(60)) == -1
	assert m.doc_find(cmd_addr(61)) == -1
	assert m.alias_find('orders/70') == -1
	for i in 0 .. 400 {
		if i in [60, 61, 70] {
			continue
		}
		rec := m.doc_find(cmd_addr(i))
		assert rec >= 0, 'doc ${i}'
		want := if i < 50 { cmd_root(i, 4) } else if i < 300 { cmd_root(i, 1) } else { cmd_root(i, 3) }
		assert m.doc_root_at(rec) == want, 'doc ${i} root'
		arec := m.alias_find('orders/${i}')
		assert arec >= 0
		assert m.alias_value_at(arec) == if i < 50 { cmd_addr(1000 + i) } else { cmd_addr(i) }
	}
	assert m.doc_root_at(m.doc_find('ref/20')) == cmd_root(20, 5)
	assert m.alias_value_at(m.alias_find('names/14')) == 'other text'
	assert m.alias_value_at(m.alias_find('names/21')) == 'plain text 21'
}
