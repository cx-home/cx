module store

// cx-platform-store#191: store_journal_live_flat_2037_test read 742 B a touch (cap 64) once in
// six runs in the test-v pool's first wave on box-p. A -d vgc_rootdiag run (box-p 12-11,
// release-store191 t191r wave 2) read the data root g_jrun_bg_jobs+56 reaching 27,641,640 B in
// 250,992 objects at every forced collection of the run (16 MB of live set read 43 MB): the
// background run-seal registry is a map, and V's map delete zeroes the key but leaves the value
// word in the dense array, so the last finished job of a store (its blobs, its streams, its
// filter keys) stayed reachable from the global until the slot was used again; the journal
// registry's release (cx-platform-store#87's) and the store registry's close leave a closed
// journal or store the same way. A job the registry has let go, and a released journal, must
// be garbage: with a dropped 1 MiB block reachable only from such a
// job, two full collections reclaim the block. The control drops the same job with no
// registry step.

const jb191_mask = u64(0x5a5a000000000000)
const jb191_block = 1 << 20

fn jb191_key() &MemStore {
	return unsafe { &MemStore(voidptr(usize(0x19100000))) }
}

// jb191_drop makes a job whose filter-key buffer is a 1 MiB block, sets it as the store's job
// in flight and lets it go (when `reg`), and answers the block's address masked, so no frame
// keeps it
@[noinline]
fn jb191_drop(reg bool) u64 {
	mut j := &JrunBgJob{}
	j.side = []u8{len: jb191_block}
	a := u64(usize(j.side.data)) ^ jb191_mask
	if reg {
		jrun_bg_set(jb191_key(), j)
		jrun_bg_set(jb191_key(), unsafe { nil })
	}
	return a
}

// jb191_drop_journal makes a journal whose tenant is a 1 MiB block, holds it in the journal
// registry and releases it (journal_release, a close's step), and answers the block masked
@[noinline]
fn jb191_drop_journal() u64 {
	mut j := &Journal{}
	j.tenant = 'x'.repeat(jb191_block)
	a := u64(usize(j.tenant.str)) ^ jb191_mask
	mut l := unsafe { g_journal_reg_lock }
	l.@lock()
	mut reg := journal_reg()
	reg.next_id++
	id := reg.next_id
	reg.journals[id] = j
	l.unlock()
	journal_release(id)
	return a
}

// jb191_held: true when the block survives two full collections (kind 0: a job never set,
// 1: a job set and let go, 2: a journal released)
fn jb191_held(kind int) bool {
	$if vgc ? {
		m := if kind == 2 { jb191_drop_journal() } else { jb191_drop(kind == 1) }
		gc_collect()
		gc_collect()
		return vgc_addr_status(voidptr(usize(m ^ jb191_mask))) & 1 == 1
	}
	return false
}

fn test_a_released_run_seal_job_is_garbage_191() {
	$if vgc ? {
		assert !jb191_held(0), 'control: a dropped job never set in the registry still held its 1 MiB block after two full collections — this test cannot read a release'
		assert jrun_bg_get(jb191_key()) == unsafe { nil }
		mut held := 0
		for _ in 0 .. 3 {
			if jb191_held(1) {
				held++
			}
		}
		mut jheld := 0
		for _ in 0 .. 3 {
			if jb191_held(2) {
				jheld++
			}
		}
		assert held == 0, 'a run-seal job the registry let go (jrun_bg_set(ms, nil)) kept its 1 MiB block alive after two full collections, ${held} of 3 times: the map delete left its value word in g_jrun_bg_jobs'
		assert jheld == 0, 'a journal the registry released (journal_release) kept its 1 MiB block alive after two full collections, ${jheld} of 3 times: the map delete left its value word in the journal registry'
	} $else {
		eprintln('journal_run_bg_reg_191_test: no vgc collector in this build — skipped')
	}
}
