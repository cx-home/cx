@[has_globals]
module cx

import sync
import sync.stdatomic

// parser_json_scratch.v — the strict JSON parser's per-parse scratch, pooled
// (cx-private#1869 json-codec rows / #1910 the echo server's garbage).
//
// A parse of a 765-byte document used to allocate ~21.7 KB, 13 KB of it
// SCRATCH that never reached the result: the value and entry stacks
// parse_array / parse_object gather on (grown from empty by doubling, then
// copied out exactly-sized by take_items / take_entries) and the key-intern
// map parse_string_k dedupes a document's keys through (42 inserts of growth
// for the echo body). Under the echo server that scratch was 60 % of the
// 36 KB each request left for the collector, and the k=12 ceiling of
// cx-private#1910 is GC cycle frequency x stop-the-world cost — so the
// scratch is kept, not rebuilt: a parse acquires a JsonScratch from a
// process-wide pool and gives it back when the value is out.
//
// The pool is a REGULAR global behind mutexes (the regex_re2_cache.v shape:
// a regular global is in the collector's root set; a @[thread_local] holder
// is NOT scanned under -gc e and the first re2 cache was collected out from
// under a live borrow). The mutexes are heap-initialised in the module's one
// `fn init()` (regex_re2_cache.v), beside re2_cache_mu.
//
// STRIPED (cx-private#1910): one pool behind one mutex was the echo server's
// hottest lock at k=12 — every request's parse took it twice, and a CPU
// sample of 12 executors serving 106k req/s read 790 samples waiting in
// json_parse_strict_value's acquire. The pool is json_scratch_stripes pools,
// each behind its own mutex; a thread takes the stripe it was handed
// round-robin on its first parse (cx-private#1923: the stack-address hash put
// several of 28 [par] workers on one stripe — 2,146 samples waiting in this
// acquire/release at k=28 — while round-robin keeps up to
// json_scratch_stripes live threads apart; an int in a @[thread_local] holds
// no pointer, so the collector-root rule above does not reach it), so a
// scratch is reused by the thread that parked it and the locks are
// uncontended. The bound is unchanged: json_scratch_pool_cap scratches in all.
//
// What a pooled scratch may keep alive, and why it is bounded:
//   - the stacks' buffers: trimmed to len 0 by every successful parse, but
//     the bytes past len still hold the Nodes of the last document, which a
//     conservative scan would keep alive — release zeroes the buffer up to
//     its capacity; a scratch whose buffers passed json_scratch_max_bytes
//     (a deep or wide document) is dropped rather than parked, and its
//     buffers are freed at the drop (cx-core-data#72);
//   - the key-intern map: KEPT across parses on purpose — a stream of
//     documents with the same keys (a page of records, the echo server's
//     requests) then shares one string per distinct key across the whole
//     stream and allocates no key at all after the first document. Strings
//     are immutable, and the parser already shares a key across the records
//     of ONE document (#1869), so sharing across documents changes nothing a
//     reader can observe. parse_string_k stops inserting at 4096 keys; a
//     scratch holding json_scratch_max_keys or more is dropped at release so
//     a document-shaped key space (ids as keys) cannot pin the map's growth.

// json_scratch_pool_cap: parses in flight beyond it build a scratch of their
// own and drop it at release (the pool never grows past it) — split evenly
// over the stripes.
const json_scratch_pool_cap = 64

// json_scratch_stripes: the number of pools, each behind its own mutex.
const json_scratch_stripes = 32

const json_scratch_stripe_cap = json_scratch_pool_cap / json_scratch_stripes

// json_scratch_max_bytes: a scratch whose stack buffers grew past this many
// bytes is dropped at release rather than parked (256 KB — a document wider
// or deeper than the common request/record shape).
const json_scratch_max_bytes = 256 * 1024

// json_scratch_max_keys: a scratch whose intern map holds this many keys is
// dropped at release (half of parse_string_k's 4096 insert cap).
const json_scratch_max_keys = 2048

@[heap]
pub struct JsonScratch {
pub mut:
	vstack []Node
	estack []MapEntry
	keys   map[string]string // the keys read so far (parse_string_k); kept across parses
	// recent: the key last read at each (depth, position-in-object) slot
	// (json_key_slot), one of `keys`' strings — a page of records repeats its
	// keys in order, so the slot answers before the map is hashed
	// (cx-private#1869: the intern map's probe was ~5 % of a 1 KB parse)
	recent [64]string
	// shapes — the record shapes made on this scratch (cx-private#1925,
	// JsonParser.object_node), kept across parses like `keys`: they hold
	// only canonical key strings `keys` already holds, at most json_shape_max.
	shapes []&MapShape
	// last_shape — the shape the last object hit (a page alternates between
	// one or two): probed before the list
	last_shape &MapShape = unsafe { nil }
	// cands — the key sets seen ONCE in THIS parse, each the entries of the
	// plain map built for it; emptied at release (its slots zeroed: a slot
	// past len would hold that document's values alive like the stacks)
	cands [][]MapEntry
}

// json_key_slot is the recent-key slot of the key at position `ord` of an
// object at nesting `depth`, or -1 past the sixteenth key.
@[inline]
fn json_key_slot(depth int, ord int) int {
	if ord >= 16 {
		return -1
	}
	return (depth & 3) * 16 + ord
}

__global (
	json_scratch_mus  []&sync.Mutex // one per stripe (heap-initialised in init())
	json_scratch_pool [][]&JsonScratch // one pool per stripe, under its mutex
)

// json_scratch_init builds the stripes (called from the module's init()).
fn json_scratch_init() {
	json_scratch_mus = []&sync.Mutex{cap: json_scratch_stripes}
	json_scratch_pool = [][]&JsonScratch{cap: json_scratch_stripes}
	for _ in 0 .. json_scratch_stripes {
		json_scratch_mus << sync.new_mutex()
		json_scratch_pool << []&JsonScratch{cap: json_scratch_stripe_cap}
	}
}

// json_scratch_next_tid hands out stripes round-robin; json_scratch_my_stripe
// is the calling thread's stripe + 1 (0 = not handed one yet).
__global json_scratch_next_tid = u64(0)

@[thread_local]
__global json_scratch_my_stripe = 0

// json_scratch_stripe answers the calling thread's stripe, handing it the next
// one round-robin on its first parse.
@[inline]
fn json_scratch_stripe() int {
	if json_scratch_my_stripe == 0 {
		n := stdatomic.add_u64(&json_scratch_next_tid, 1)
		json_scratch_my_stripe = int(n % u64(json_scratch_stripes)) + 1
	}
	return json_scratch_my_stripe - 1
}

// json_scratch_acquire hands a parser its scratch: the most recently parked
// one on the thread's stripe, or a fresh one when that pool is empty. EVERY
// acquire is paired with json_scratch_release when the parse is out (success
// or refusal).
fn json_scratch_acquire() &JsonScratch {
	k := json_scratch_stripe()
	mut mu := json_scratch_mus[k]
	mu.lock()
	n := json_scratch_pool[k].len
	if n > 0 {
		sc := json_scratch_pool[k][n - 1]
		json_scratch_pool[k].trim(n - 1)
		mu.unlock()
		return sc
	}
	mu.unlock()
	return &JsonScratch{}
}

// json_scratch_release parks a scratch for the next parse — or drops it when
// its buffers outgrew the bounds, or the pool is full. The stack buffers are
// zeroed to their capacity first: a refused parse leaves its partial Nodes on
// them, a successful one its last document's Nodes past len, and either would
// hold that document's values alive from a root for as long as the scratch
// sits parked.
fn json_scratch_release(sc &JsonScratch) {
	mut s := unsafe { sc }
	vbytes := s.vstack.cap * int(sizeof(Node))
	ebytes := s.estack.cap * int(sizeof(MapEntry))
	if vbytes + ebytes > json_scratch_max_bytes || s.keys.len >= json_scratch_max_keys {
		// a dropped scratch takes its stack buffers with it, now (cx-core-data#72):
		// the value stack of a 300k-record array is 524,288 slots (12.6 MB),
		// emptied by take_items but still the dead scratch's, and under the
		// conservative collector one stale word in a later frame that points at
		// the scratch holds the buffer through several collections
		// (cx-private#1910: +12 MB marked, +64 MB peak on convert.json_300k).
		// Sound: take_items / take_entries copy the values out, so nothing else
		// holds the stacks. The key map is left as is: its strings are the
		// result's keys, and it is bounded by parse_string_k's insert cap.
		unsafe {
			s.vstack.free()
			s.estack.free()
		}
		return
	}
	if vbytes > 0 {
		unsafe { vmemset(s.vstack.data, 0, vbytes) }
	}
	if ebytes > 0 {
		unsafe { vmemset(s.estack.data, 0, ebytes) }
	}
	s.vstack.clear()
	s.estack.clear()
	if s.cands.cap > 0 {
		unsafe { vmemset(s.cands.data, 0, s.cands.cap * int(sizeof([]MapEntry))) }
		s.cands.clear()
	}
	k := json_scratch_stripe()
	mut mu := json_scratch_mus[k]
	mu.lock()
	if json_scratch_pool[k].len < json_scratch_stripe_cap {
		json_scratch_pool[k] << s
	}
	mu.unlock()
}

// json_scratch_pool_len answers the pools' total size (tests).
fn json_scratch_pool_len() int {
	mut n := 0
	for k in 0 .. json_scratch_stripes {
		mut mu := json_scratch_mus[k]
		mu.lock()
		n += json_scratch_pool[k].len
		mu.unlock()
	}
	return n
}
