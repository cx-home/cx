@[has_globals]
module cxstore

import sync.stdatomic

// load_wide — a load's width, known before its children are read
// (https://github.com/cx-home/cx-platform-store/issues/174 piece (2), DECIDE-1 scan-resistance):
// load_seq collects a seq's child refs before it loads them, so a seq of more children than
// the reader's page cache should take (set_load_wide_at, the store's) loads WIDE on this
// thread: load_wide() answers true while its children load, and the reader keeps none of
// their pages — a big one-shot get neither evicts the hot set nor pays for pages it will not
// read again. 0 (the default) never loads wide. Admit on second sight (option (c),
// store-write46 08:28: (b) alone cost a repeated get-doc of the 12,000 index +28.5 % warm): a
// wide seq whose root is in the recent ring (load_wide_ring entries, every thread's) is read
// again — no one-shot scan — and fills; a wide seq not in it reads through and enters it.
@[thread_local]
__global (
	g_load_wide  int
	g_load_depth int
)

const load_wide_ring = 16

__global (
	g_load_wide_at   int
	g_load_wide_seen [16]u64
	g_load_wide_next u64
)

// set_load_wide_at sets the child count above which a seq loads wide (0: never), and forgets
// the seqs seen
pub fn set_load_wide_at(n int) {
	g_load_wide_at = n
	for i in 0 .. load_wide_ring {
		stdatomic.store_u64(&g_load_wide_seen[i], 0)
	}
}

// load_wide_key — a seq root's first 8 bytes, never 0 (0 is an empty ring entry)
fn load_wide_key(h []u8) u64 {
	mut k := u64(0)
	for i in 0 .. 8 {
		if i < h.len {
			k = (k << 8) | u64(h[i])
		}
	}
	return k | 1
}

// load_wide answers whether this thread is loading the children of a wide seq
pub fn load_wide() bool {
	return g_load_wide > 0
}

fn load_wide_enter(seq_root []u8, n int) bool {
	if g_load_wide_at <= 0 || n <= g_load_wide_at {
		return false
	}
	k := load_wide_key(seq_root)
	for i in 0 .. load_wide_ring {
		if stdatomic.load_u64(&g_load_wide_seen[i]) == k {
			return false
		}
	}
	slot := int(stdatomic.add_u64(&g_load_wide_next, 1) % u64(load_wide_ring))
	stdatomic.store_u64(&g_load_wide_seen[slot], k)
	g_load_wide++
	return true
}

fn load_wide_exit(entered bool) {
	if entered && g_load_wide > 0 {
		g_load_wide--
	}
}

// load_depth — how many object reads of this thread's load hold their payload while the
// reads under them run (https://github.com/cx-home/cx-platform-store/issues/174): a getter
// answering a read into a buffer it reuses keeps one a depth, so a payload the loader still
// walks is never overwritten by a read beneath it
pub fn load_depth() int {
	return g_load_depth
}

@[inline]
fn load_depth_in() {
	g_load_depth++
}

@[inline]
fn load_depth_out() {
	if g_load_depth > 0 {
		g_load_depth--
	}
}
