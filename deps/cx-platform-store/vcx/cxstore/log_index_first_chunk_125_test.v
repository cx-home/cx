// vtest retry: 0
module cxstore

// log_index_first_chunk_125_test.v — https://github.com/cx-home/v/issues/125 S2: a log index of
// a few dozen objects (the reopen of a small active log) keeps its keys in a 4 KiB chunk, not a
// 64 KiB one; a larger index still reaches 64 KiB chunks, and every key reads back.
import crypto.sha256

fn test_a_small_log_index_keeps_a_small_key_chunk() {
	mut x := LogIndex{}
	for i in 0 .. 40 {
		k := sha256.sum('k${i}'.bytes())
		assert x.add(k, ActiveLoc{ off: i64(i * 100), len: 100 })
	}
	assert x.kchunks.len == 1
	assert x.kchunks[0].cap == 4 * 1024, 'first key chunk ${x.kchunks[0].cap} B'
}

fn test_a_large_log_index_reaches_full_chunks() {
	mut x := LogIndex{}
	n := 6000
	for i in 0 .. n {
		k := sha256.sum('k${i}'.bytes())
		assert x.add(k, ActiveLoc{ off: i64(i * 100), len: 100 })
	}
	assert x.kchunks[0].cap == 4 * 1024 && x.kchunks[1].cap == 16 * 1024
	assert x.kchunks[2].cap == 64 * 1024 && x.kchunks.last().cap == 64 * 1024
	for i in 0 .. n {
		k := sha256.sum('k${i}'.bytes())
		assert x.has(k), 'key ${i}'
		assert x.key(i) == k, 'key ${i} bytes'
	}
}
