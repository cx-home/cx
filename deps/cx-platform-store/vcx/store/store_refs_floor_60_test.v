module store

// store_refs_floor_60_test.v — cx-platform-store#60: the refs checkpoint was due every
// cxpack_checkpoint_floor (4,096) manifest records whatever the store held — every 2,048 puts
// of a document and its alias. Each one costs the writers three or four writes over 0.8 ms on
// a 1,000,000-document store: its freeze on the op-lock (about 3 ms), the job's file sync, its
// adoption (about 2 ms), with the text index's segment seal at the same cadence (traced w60,
// 10,000 single puts: bin/store-write-j/p60/r5.err) — 15 to 20 of the 23 to 27 a writer that
// leave the four-writer p99 at the bar with no margin (box-p-swj1). The floor follows the store:
// one part in cxpack_checkpoint_live_share (128) of its live refs, never under 4,096 and never
// over cxpack_checkpoint_floor_max (16,384) — the freeze is O(the delta) on the op-lock, so the
// delta stays bounded — and the records an open replays stay under 1 % of a large store's refs.

fn test_the_floor_follows_the_live_refs_between_its_bounds() {
	assert cxpack_floor_for(0) == cxpack_checkpoint_floor
	assert cxpack_floor_for(100_000) == cxpack_checkpoint_floor, 'a small store checkpoints every ${cxpack_floor_for(100_000)} records'
	assert cxpack_floor_for(cxpack_checkpoint_floor * cxpack_checkpoint_live_share) == cxpack_checkpoint_floor
	assert cxpack_floor_for(1_000_000) == 1_000_000 / cxpack_checkpoint_live_share
	// the write rows' store: 1,000,000 documents, each under an alias
	assert cxpack_floor_for(2_000_000) == 15_625
	assert cxpack_floor_for(2_100_000) == cxpack_checkpoint_floor_max
	assert cxpack_floor_for(500_000_000) == cxpack_checkpoint_floor_max, 'the freeze holds the op-lock for its delta: the floor is bounded'
	assert cxpack_checkpoint_floor_max == 4 * cxpack_checkpoint_floor
}

fn test_a_stores_floor_is_its_own_when_set_and_the_rule_otherwise() {
	// cx-private#2037 L2 (landing defaults): the rule here is cx-platform-store#60's
	// (cxpack_floor_for); CX_2037_W1LEAN, on by default since L2, takes a
	// quarter of it for a small store — pinned off here, its rule read in the
	// twin below
	w1 := w1lean_set(false)
	defer {
		w1lean_set(w1)
	}
	mut ms := &MemStore{}
	assert store_refs_floor(ms) == cxpack_checkpoint_floor, 'an empty store'
	ms.refs_floor = 12
	assert store_refs_floor(ms) == 12, 'a floor a test sets stands'
	ms.refs_floor = 0
	// due is the delta past the floor
	ms.refs_delta = cxpack_checkpoint_floor
	assert !store_cxpack_refs_due(ms)
	ms.refs_delta = cxpack_checkpoint_floor + 1
	assert store_cxpack_refs_due(ms)
}

// the twin under the landing defaults (CX_2037_W1LEAN on): an empty store's
// floor is the lean quarter (cxpack_floor_for_lean), a floor a test sets
// still stands
fn test_a_stores_floor_under_w1lean_is_the_lean_rule() {
	w1 := w1lean_set(true)
	defer {
		w1lean_set(w1)
	}
	mut ms := &MemStore{}
	assert store_refs_floor(ms) == cxpack_checkpoint_floor_lean, 'an empty store'
	assert cxpack_checkpoint_floor_lean == cxpack_checkpoint_floor / 4
	ms.refs_floor = 12
	assert store_refs_floor(ms) == 12, 'a floor a test sets stands'
}
