module store

// store_ck_scratch_keep_151_test.v — https://github.com/cx-home/cx-platform-store/issues/151
// P14 L6 (lane on live, P6 gate 6 (b)): a store keeps its freeze's encoder
// scratch — ms.ck_eb (ColdEncBuf: the refs level's offset, sort, hash and
// value lists) and ms.ck_lin (LinEncScratch: the lineage segment's offset and
// hash lists) — from one checkpoint to the next so a W1 freeze allocates none;
// a bulk freeze (a journal run seal's commit: 25,404 docs + 16,936 aliases at
// 20,000 streams) must not leave its size behind (a2: ck_eb 3,893,648 B +
// ck_lin 1,048,480 B lane on vs 575,376 + 196,512 lane off). Both ways the
// scratch comes back are read: the freeze's own encode and the background
// job's adopt (store_ckpt_scratch_back). Bound: <= 0.5 MB held after.

const cks_held_max = 512 * 1024

fn cks_eb_bytes(eb ColdEncBuf) int {
	return eb.b.cap + (eb.doc_off.cap + eb.al_off.cap) * 8 +
		(eb.didx.cap + eb.aidx.cap + eb.sort_tmp.cap) * int(sizeof(ColdSortKey)) +
		(eb.dh.cap + eb.ah.cap + eb.words.cap + eb.dvals.cap + eb.avals.cap) * 8
}

fn cks_lin_bytes(sc LinEncScratch) int {
	return sc.img.cap + (sc.act_off.cap + sc.head_off.cap) * 8 + sc.kh.cap * 8
}

fn cks_bulk_store() &MemStore {
	mut ms := &MemStore{}
	for i in 0 .. 25404 {
		k := 'doc-${i:06}'
		ms.obj_roots[k] = [u8(i & 0xff), u8(i >> 8)]
		ms.doc_order << k
	}
	for i in 0 .. 16936 {
		a := 'cx-journal/l/s${i:06}'
		ms.aliases[a] = 'doc-${i:06}'
		ms.alias_order << a
	}
	return ms
}

fn cks_tail(n int) []StoreAdvance {
	mut tail := []StoreAdvance{cap: n}
	for i in 0 .. n {
		tail << StoreAdvance{
			plane: 'aliases'
			kind:  'advance'
			name:  'cx-journal/h/s${i:06}'
			hash:  'doc-${i:06}'
			pos:   i64(i + 1)
		}
	}
	return tail
}

fn test_a_bulk_freeze_leaves_its_refs_encoder_scratch_bounded_151() {
	mut ms := cks_bulk_store()
	img := store_ck_encode_level(mut ms)
	assert img.len > 0
	held := cks_eb_bytes(ms.ck_eb)
	println('ck_scratch_keep_151 freeze: ck_eb held ${held} B (bound ${cks_held_max})')
	assert held <= cks_held_max, 'a 20 k-stream freeze held ${held} B of refs encoder scratch after (bound ${cks_held_max})'
}

fn test_a_bulk_lineage_encode_leaves_its_scratch_bounded_151() {
	mut ms := &MemStore{}
	img := store_ck_lin_encode(mut ms, cks_tail(67744))
	assert img.len > 0
	held := cks_lin_bytes(ms.ck_lin)
	println('ck_scratch_keep_151 lin: ck_lin held ${held} B (bound ${cks_held_max})')
	assert held <= cks_held_max, 'a 20 k-stream lineage tail held ${held} B of lineage encoder scratch after (bound ${cks_held_max})'
}

fn test_a_small_freeze_keeps_its_scratch_for_the_next_151() {
	mut ms := &MemStore{}
	for i in 0 .. 64 {
		k := 'doc-${i:06}'
		ms.obj_roots[k] = [u8(i)]
		ms.doc_order << k
	}
	_ := store_ck_encode_level(mut ms)
	assert ms.ck_eb.doc_off.cap >= 64, 'the W1-sized scratch is kept from freeze to freeze'
	_ := store_ck_lin_encode(mut ms, cks_tail(64))
	assert ms.ck_lin.act_off.cap >= 64 || ms.ck_lin.kh.cap > 0, 'the W1-sized lineage scratch is kept'
}

fn test_the_adopt_gives_back_no_bulk_scratch_151() {
	mut ms := &MemStore{}
	mut lvl := &ColdRefs{
		raw: &RefsRaw{
			eb: ColdEncBuf{
				doc_off: []i64{len: 25404}
				didx:    []ColdSortKey{len: 25404}
				aidx:    []ColdSortKey{len: 16936}
				dh:      []u64{len: 25404}
			}
		}
	}
	mut sg := &LinCold{
		raw: &LinRaw{
			sc: LinEncScratch{
				act_off: []i64{len: 33872}
				kh:      []u64{len: 65536}
			}
		}
	}
	job := &CkptJob{
		levels: [lvl]
		segs:   [sg]
	}
	store_ckpt_scratch_back(mut ms, job)
	held := cks_eb_bytes(ms.ck_eb) + cks_lin_bytes(ms.ck_lin)
	println('ck_scratch_keep_151 adopt: ck_eb ${cks_eb_bytes(ms.ck_eb)} B + ck_lin ${cks_lin_bytes(ms.ck_lin)} B (bound ${cks_held_max})')
	assert held <= cks_held_max, 'the adopt gave back ${held} B of encoder scratch (bound ${cks_held_max})'
}
