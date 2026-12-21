module store

// cx-private#2037 row W2 (10 M aggregates, a store whose cold stack keeps 136
// levels): an append to a stream not touched since the open read its head
// alias through the stack six to ten times under the store's op-lock — the
// first touch's own reads, the head load, two head refreshes, the head
// alias's put — each a walk of the levels' filters and a search of one, and
// the op-lock was busy 91 % of the time, ~475 us an append. The first touch
// reads the alias and its doc's root once, off the lock, and leaves the
// answers with the store (store_cold_memo_put): while the stack they were
// read on is the store's, the lookups under the lock answer from them.
import os

fn cmm_level(dir string, name string, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		docs << ColdDoc{
			key:  'ref/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${i:08}'
			value: 'ref/${i:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, name)
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

fn test_the_lookups_under_the_lock_answer_from_what_the_first_touch_read_2037() {
	dir := os.join_path(os.temp_dir(), 'cx_cold_memo_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	l := cmm_level(dir, 'cmm-a', 500)
	st := cold_stack_of([l], ['cmm-a'], ['x'])
	mut ms := &MemStore{
		cold: st
	}
	name := 'a/00000007'
	key := 'ref/00000007'
	// as before: every lookup walks the stack
	w0 := cold_stack_walks()
	assert (store_alias(ms, name) or { '' }) == key
	assert store_has_alias(ms, name)
	root := store_root(ms, key) or { panic('no root') }
	assert root.len == 32 && root[0] == 7
	assert !store_root_is_blob(ms, key)
	assert cold_stack_walks() - w0 == 4
	// the first touch's answers, read on this stack: no walk from then on
	store_cold_memo_put(mut ms, st, name, key, root, false)
	w1 := cold_stack_walks()
	assert (store_alias(ms, name) or { '' }) == key
	assert store_has_alias(ms, name)
	assert (store_root(ms, key) or { []u8{} }) == root
	assert !store_root_is_blob(ms, key)
	assert cold_stack_walks() == w1, 'the lookups walked the cold stack again'
	// another name is read from the stack as ever
	assert (store_alias(ms, 'a/00000008') or { '' }) == 'ref/00000008'
	assert cold_stack_walks() == w1 + 1
	// what the store holds above the stack still answers first: a hot alias,
	// a dropped one, a dropped doc
	ms.aliases[name] = 'ref/00000099'
	assert (store_alias(ms, name) or { '' }) == 'ref/00000099'
	ms.aliases.delete(name)
	ms.cold_alias_dead[name] = true
	assert store_alias(ms, name) == none
	assert !store_has_alias(ms, name)
	ms.cold_alias_dead.delete(name)
	ms.cold_dead[key] = true
	assert store_root(ms, key) == none
	ms.cold_dead.delete(key)
	// answers read on a stack that is not the store's are not kept …
	l2 := cmm_level(dir, 'cmm-b', 500)
	st2 := cold_stack_of([l2], ['cmm-b'], ['y'])
	store_cold_memo_put(mut ms, st2, 'a/00000009', 'ref/somewhere-else', root, false)
	assert (store_alias(ms, 'a/00000009') or { '' }) == 'ref/00000009'
	// … and the ones kept do not outlive their stack
	ms.cold = st2
	w2 := cold_stack_walks()
	assert (store_alias(ms, name) or { '' }) == key
	assert cold_stack_walks() == w2 + 1, 'an answer read on the stack before was used on the new one'
	// the kept answers are bounded
	for i in 0 .. cold_memo_cap + 50 {
		store_cold_memo_put(mut ms, st2, 'm/${i}', 'ref/00000001', root, false)
	}
	assert cold_memo_len(ms) <= cold_memo_cap
	assert (store_alias(ms, 'm/${cold_memo_cap + 49}') or { '' }) == 'ref/00000001'
}

// the same for the lineage stack: an alias's put advances its stream, whose
// sealed head was a walk of the kept segments under the op-lock — two an
// append. The append reads both heads off the lock and leaves them with the
// store (store_lin_memo_put).
fn test_a_streams_sealed_head_answers_from_what_the_append_read_2037() {
	st := lin_stack_of([]&LinCold{}, []string{}, []string{})
	mut ms := &MemStore{
		lin_cold: st
	}
	w0 := cold_stack_walks()
	assert store_adv_head(ms, 'aliases/x') == 0
	assert cold_stack_walks() == w0 + 1
	store_lin_memo_put(mut ms, st, 'aliases/x', 7)
	assert store_adv_head(ms, 'aliases/x') == 7
	assert cold_stack_walks() == w0 + 1, 'the head was read from the lineage stack again'
	// a head advanced since answers first
	ms.adv_pos['aliases/x'] = 9
	assert store_adv_head(ms, 'aliases/x') == 9
	ms.adv_pos.delete('aliases/x')
	// a head read on another stack is not kept, and none outlives its stack
	st2 := lin_stack_of([]&LinCold{}, []string{}, []string{})
	store_lin_memo_put(mut ms, st2, 'aliases/y', 5)
	assert store_adv_head(ms, 'aliases/y') == 0
	ms.lin_cold = st2
	assert store_adv_head(ms, 'aliases/x') == 0
}

// P7X C4 (CX_2037_ULMEMO): an ABSENT answer read off the lock is kept too — no
// live alias of a name, no live record of a doc key on the stack — so the
// hold's new-key probes and its reads of aliases a stream does not have walk
// no level; what the store holds above the stack still answers first, and no
// answer outlives its stack.
fn test_absent_answers_read_off_the_lock_are_kept_for_their_stack_2037() {
	dir := os.join_path(os.temp_dir(), 'cx_cold_memo_abs_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	l := cmm_level(dir, 'cma-a', 300)
	st := cold_stack_of([l], ['cma-a'], ['x'])
	mut ms := &MemStore{
		cold: st
	}
	mut p := ColdPre{}
	assert cold_pre_refs(ms, mut p)
	p.alias('a/00000003')
	p.alias('no/such')
	p.doc('ref/00000004')
	p.doc('ref/absent')
	cold_free_read_exit()
	assert p.targets == ['ref/00000003', '']
	assert p.nodocs == ['ref/absent'], 'only an absent doc is kept'
	store_cold_pre_keep(mut ms, p)
	w0 := cold_stack_walks()
	assert (store_alias(ms, 'a/00000003') or { '' }) == 'ref/00000003'
	assert store_alias(ms, 'no/such') == none
	assert !store_has_alias(ms, 'no/such')
	assert !store_cold_doc_has_k(ms, 'ref/absent', ColdKnown{})
	assert store_root(ms, 'ref/absent') == none
	assert cold_stack_walks() == w0, 'a kept answer walked the stack'
	// a new alias of an absent name is new (not an override in a cold place)
	assert store_alias_put(mut ms, 'no/such', 'ref/00000001')
	assert cold_stack_walks() == w0
	assert (store_alias(ms, 'no/such') or { '' }) == 'ref/00000001', 'the hot alias answers before the kept absence'
	// another stack: nothing kept is used
	l2 := cmm_level(dir, 'cma-b', 300)
	st2 := cold_stack_of([l2], ['cma-b'], ['y'])
	ms.cold = st2
	w1 := cold_stack_walks()
	assert !store_cold_doc_has_k(ms, 'ref/absent', ColdKnown{})
	assert cold_stack_walks() == w1 + 1, 'an absence read on the stack before was used on the new one'
	// a ColdPre of the old stack is not kept on the new one
	store_cold_pre_keep(mut ms, p)
	assert store_has_alias(ms, 'a/00000003')
	assert cold_stack_walks() == w1 + 2
}
