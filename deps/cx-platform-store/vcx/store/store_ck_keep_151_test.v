module store

// store_ck_keep_151_test.v — https://github.com/cx-home/cx-platform-store/issues/151
// P14 L4 (lane on live, P6 gate 6 (b)): a store keeps its freeze's docs /
// aliases lists (ms.ck_docs / ms.ck_als) from one checkpoint to the next so a
// W1 freeze allocates none; a bulk freeze — a journal run seal's commit puts a
// list blob, a list alias and a head move a sealed stream: 25,404 docs +
// 16,936 aliases at 20,000 streams — must not leave its size behind. Both
// ways the lists come back are read: the freeze's own encode
// (store_ck_encode_level) and the background job's adopt
// (store_ckpt_scratch_back). Bound: <= 0.5 MB held after.

const ckk_docs = 25404
const ckk_als = 16936
const ckk_held_max = 512 * 1024

fn ckk_held(ms &MemStore) int {
	return ms.ck_docs.cap * int(sizeof(ColdDoc)) + ms.ck_als.cap * int(sizeof(ColdAlias))
}

fn ckk_bulk_store() &MemStore {
	mut ms := &MemStore{}
	for i in 0 .. ckk_docs {
		k := 'doc-${i:06}'
		ms.obj_roots[k] = [u8(i & 0xff), u8(i >> 8)]
		ms.doc_order << k
	}
	for i in 0 .. ckk_als {
		a := 'cx-journal/l/s${i:06}'
		ms.aliases[a] = 'doc-${i:06}'
		ms.alias_order << a
	}
	return ms
}

fn test_a_bulk_freeze_leaves_its_lists_bounded_151() {
	mut ms := ckk_bulk_store()
	img := store_ck_encode_level(mut ms)
	assert img.len > 0
	held := ckk_held(ms)
	println('ck_keep_151 freeze: docs cap ${ms.ck_docs.cap} als cap ${ms.ck_als.cap} held ${held} B (bound ${ckk_held_max})')
	assert held <= ckk_held_max, 'a 20 k-stream freeze held ${held} B of lists after (bound ${ckk_held_max})'
}

fn test_a_small_freeze_keeps_its_lists_for_the_next_151() {
	mut ms := &MemStore{}
	for i in 0 .. 64 {
		k := 'doc-${i:06}'
		ms.obj_roots[k] = [u8(i)]
		ms.doc_order << k
	}
	_ := store_ck_encode_level(mut ms)
	assert ms.ck_docs.cap >= 64, 'the W1-sized lists are kept from freeze to freeze'
}

fn test_the_adopt_gives_back_no_bulk_lists_151() {
	mut ms := &MemStore{}
	mut lvl := &ColdRefs{
		raw: &RefsRaw{
			docs: []ColdDoc{len: ckk_docs}
			als:  []ColdAlias{len: ckk_als}
		}
	}
	job := &CkptJob{
		levels: [lvl]
	}
	store_ckpt_scratch_back(mut ms, job)
	held := ckk_held(ms)
	println('ck_keep_151 adopt: docs cap ${ms.ck_docs.cap} als cap ${ms.ck_als.cap} held ${held} B (bound ${ckk_held_max})')
	assert held <= ckk_held_max, 'the adopt gave back ${held} B of lists (bound ${ckk_held_max})'
}
