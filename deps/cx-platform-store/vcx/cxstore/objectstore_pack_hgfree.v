module cxstore

import sync.stdatomic

// objectstore_pack_hgfree.v — cx-private#2037 P26X (design-private2037x 09:45;
// CX_2037_PREANS): a journal first touch's held_guesses — the stream head's
// object asked of every held pack's membership filter (W2: 48.4 packs walked a
// call, 5.5 us an append under the store lock) — made before the take on the
// root the first touch's cold read-ahead answered, inside the off-lock probers'
// read section (olp_readers, the shape of OLPROBE's: every change of b.packs
// waits for the section to empty and bumps G, olp_gen), with the G it read
// there. Under the take the guesses stand when the store's root is the same
// key and G is still the backend's (hg_take): one compare; else held_guesses
// walks the packs under the lock as before. Guesses are hints only either way
// (warm_pack_object reads and verifies after the lock).

// HgPre — guesses made off the lock for `key` against pack-set generation `gen`
pub struct HgPre {
pub:
	ok      bool
	key     []u8
	gen     u64
	guesses []PackGuess
	asked   int // the held packs' filters asked
}

// held_guesses_free — held_guesses of `key` with no store lock held, in the
// probers' read section; ok false when a change of b.packs is under way (or
// the set is released): the caller walks under the lock as before
pub fn (mut b PackObjectBackend) held_guesses_free(key []u8) HgPre {
	if key.len == 0 {
		return HgPre{}
	}
	stdatomic.add_u64(&b.olp_readers, 1)
	if stdatomic.load_u64(&b.olp_closing) > 0 || b.released {
		stdatomic.sub_u64(&b.olp_readers, 1)
		return HgPre{}
	}
	gen := stdatomic.load_u64(&b.olp_gen)
	g, n := b.held_guesses_n(key)
	stdatomic.sub_u64(&b.olp_readers, 1)
	return HgPre{
		ok:      true
		key:     key
		gen:     gen
		guesses: g
		asked:   n
	}
}

// hg_take — under the store lock: `p`'s guesses stand for `key` (the same key,
// read against the pack set the backend holds now)
pub fn (b &PackObjectBackend) hg_take(p &HgPre, key []u8) bool {
	return p.ok && !b.released && p.gen == stdatomic.load_u64(&b.olp_gen) && p.key == key
}
