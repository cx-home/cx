module cxstore

import os

// store.md §10.1 (cx-platform-store#17): a put's dedup probe reads the key's
// digest words once and asks each held segment's filter with them. A filter
// never rules out a key its pack holds; an fblocks pack's fingerprint blocks are
// CRC-checked before they are read — slot by slot until the whole range has
// been checked once, then directly — and a fingerprint block that fails its CRC
// rules nothing out (the index decides).

fn probe_pack(tag string, n int) (string, [][]u8) {
	path := os.join_path(os.temp_dir(), 'cxpack_words_${tag}_${os.getpid()}.cxpack')
	mut payloads := [][]u8{}
	for i in 0 .. n {
		payloads << 'held object ${tag} ${i} ${'z'.repeat(16)}'.bytes()
	}
	write_pack(path, payloads) or { panic(err) }
	return path, payloads
}

fn test_the_probe_words_answer_as_the_filter_does() {
	path, held := probe_pack('agree', 3000)
	defer {
		os.rm(path) or {}
	}
	data := os.read_bytes(path) or { panic(err) }
	assert read_u16(data, 10) & pack_flag_footer_blocks != 0
	r := parse_pack(data) or { panic(err) }
	assert r.xor.fingerprints.len > 0, 'a pack this engine writes carries an xor8 filter'
	assert r.xck.len == 2 && r.xck[1] == 0, 'no probe yet: the range is unchecked'
	// absent keys: the words probe answers exactly what the filter itself answers,
	// before and after the whole-range check
	mut fp := 0
	for i in 0 .. 20000 {
		k := object_name('absent object ${i}'.bytes())
		want := r.xor.maybe_has(k)
		got := r.maybe_has_words(xor_words(k), k)
		assert got == want, 'absent key ${i}: words probe ${got}, filter ${want}'
		if got {
			fp++
			assert !r.index_search(k), 'an absent key is not in the index'
		}
	}
	assert r.xck[1] == 1, 'past ${pack_xor_whole_after} probes the whole range is checked once'
	assert fp < 200, 'xor8 false positives stay near 0.4 % (${fp} of 20000)'
	// held keys: never ruled out, and the index finds each one
	for p in held {
		k := object_name(p)
		assert r.maybe_has_words(xor_words(k), k), 'a held key is never ruled out'
		assert r.index_search(k)
		assert r.index_has(k)
	}
}

fn test_a_corrupt_fingerprint_block_rules_nothing_out() {
	path, held := probe_pack('crc', 160000)
	defer {
		os.rm(path) or {}
	}
	mut data := os.read_bytes(path) or { panic(err) }
	r0 := parse_pack(data) or { panic(err) }
	// (footer blocks are 64 KiB, so 160,000 keys' fingerprints span four)
	// flip every byte of a footer block that lies wholly inside the fingerprint
	// range (the open checks the filter's length and trailer, in the blocks at
	// either end): a key with a slot there would read a wrong fingerprint if the
	// block were not checked
	blk := (r0.xor_at - r0.fbody) / pack_footer_block + 1
	lo := r0.fbody + blk * pack_footer_block
	hi := lo + pack_footer_block
	assert hi < r0.xor_at + r0.xor.fingerprints.len, 'the range spans whole blocks (${r0.xor.fingerprints.len} bytes)'
	for at in lo .. hi {
		data[at] = data[at] ^ 0x5a
	}
	r := parse_pack(data) or { panic('the open must not read the fingerprint blocks: ${err.msg()}') }
	// past the threshold the whole check fails and the reader stays on the
	// per-slot check; every held key is still maybe-present (no false negative)
	for p in held {
		k := object_name(p)
		assert r.maybe_has_words(xor_words(k), k), 'a held key is never ruled out under a corrupt block'
	}
	assert r.xck[1] == 2, 'a fingerprint block that fails its CRC keeps the per-slot check'
	assert !r.fchk(lo, 1)
}
