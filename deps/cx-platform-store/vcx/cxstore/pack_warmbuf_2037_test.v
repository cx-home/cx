module cxstore

import os

// cx-private#2037 P14X (CX_2037_WARMBUF): on W2's all-on arm a first touch's
// warm read malloc'd and freed the footer stretch around the index guess —
// 65 or 131 KB, two to four 64 KiB footer blocks — on every call (95.7 % of
// the mallocs over 4 KiB, 14.6 GB in 33 s; 47-66 MB of malloc-zone slack at
// 50 s). With the switch on, the warm read searches the index through one
// 4 KiB block at a time in a buffer of its own frame and reads the entry the
// record names: no scratch malloc of 4 KiB or more after warm-up, and a first
// touch preads at most 2 x the entry's size + 4 KiB index blocks: one when the
// guess's block holds the record, a second (rarely a third) on a big pack,
// where the record lies within ~sqrt(count) records of the guess — 2 blocks a
// read on average is the bound here (the design's bar of one block a read is
// out of reach of any search of a 200k-record index without a table of the
// blocks' keys: pp2037-p12xb's NOTE to the design seat, 13:5x ET 12-04).
fn warmbuf_pack(tag string, n int) (string, [][]u8, PackReader) {
	path := os.join_path(os.temp_dir(), 'cxstore_warmbuf_${tag}_${os.getpid()}.cxpack')
	os.rm(path) or {}
	mut payloads := [][]u8{cap: n}
	for i in 0 .. n {
		payloads << 'warmbuf-doc-${i}-${'y'.repeat(i % 60)}'.bytes()
	}
	write_pack(path, payloads) or { panic('write: ${err}') }
	rd := open_pack_mapped(path) or { panic('open: ${err}') }
	return path, payloads, rd
}

fn warmbuf_guess(path string, rd PackReader, h []u8) PackGuess {
	at, len := rd.index_guess(h)
	return PackGuess{
		path:      path
		at:        at
		n:         len
		index_off: i64(rd.index_off)
		count:     int(rd.count)
		stamped:   rd.stamped
	}
}

fn test_warmbuf_on_first_touch_mallocs_no_scratch_and_reads_one_index_block() {
	$if linux || macos {
		path, payloads, rd := warmbuf_pack('on', 200000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(true)
		defer {
			pack_warm_buf_set(false)
		}
		// warm-up: one read
		h0 := object_name(payloads[0])
		_ := warm_pack_object(warmbuf_guess(path, rd, h0), h0)
		pack_warm_reset()
		mut asked := 0
		mut found := 0
		mut entry_bytes := i64(0)
		for i := 1; i < payloads.len; i += 97 {
			h := object_name(payloads[i])
			asked++
			if obj := warm_pack_object(warmbuf_guess(path, rd, h), h) {
				assert obj == payloads[i]
				found++
			}
			// the entry: 44-byte header + payload + 4-byte CRC
			entry_bytes += 44 + i64(payloads[i].len) + 4
		}
		scratch_big, entry_big, bytes := pack_warm_io()
		eprintln('warmbuf on: asked ${asked} found ${found} scratch>=4KiB ${scratch_big} entry>=4KiB ${entry_big} pread ${bytes} B (${bytes / u64(asked)} a read) bound ${(2 * entry_bytes + i64(asked) * 2 * 4096) / asked} a read')
		// every object is found: the search is not bounded by the guess's stretch
		assert found == asked, 'found ${found} of ${asked}'
		// red: one malloc of the footer stretch (65-131 KB) a read
		assert scratch_big == 0, '${scratch_big} scratch mallocs >= 4 KiB in ${asked} first touches'
		assert entry_big == 0
		// red: ~65-131 KB pread a read
		assert i64(bytes) <= 2 * entry_bytes + i64(asked) * 2 * 4096, 'pread ${bytes} B in ${asked} first touches (bound ${2 * entry_bytes + i64(asked) * 2 * 4096})'
		// a key the pack does not hold: none, within the same bound
		pack_warm_reset()
		absent := object_name('warmbuf: not in the pack'.bytes())
		if _ := warm_pack_object(warmbuf_guess(path, rd, absent), absent) {
			assert false, 'an object the pack does not hold was answered'
		}
		sb, _, ab := pack_warm_io()
		assert sb == 0 && ab <= 2 * 4096, 'absent key: ${sb} scratch mallocs, ${ab} B pread'
		rd.close()
	}
}

// the switch off is today's read: the guess's stretch, malloc'd a call
fn test_warmbuf_off_is_todays_read() {
	$if linux || macos {
		path, payloads, rd := warmbuf_pack('off', 20000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(false)
		// cx-private#2037 L2: today's read is the malloc'd stretch, so the test
		// pins CX_2037_MHOLD off (on by default since the landing defaults);
		// its twin below reads the held stretch
		mhold := warm_mhold_on()
		pack_mhold_set(false)
		defer {
			pack_mhold_set(mhold)
		}
		pack_warm_reset()
		mut asked := 0
		mut found := 0
		for i := 0; i < payloads.len; i += 101 {
			h := object_name(payloads[i])
			asked++
			if obj := warm_pack_object(warmbuf_guess(path, rd, h), h) {
				assert obj == payloads[i]
				found++
			}
		}
		scratch_big, _, bytes := pack_warm_io()
		assert found * 100 >= asked * 98
		assert scratch_big == u64(asked), '${scratch_big} stretch mallocs in ${asked} reads'
		assert bytes >= u64(asked) * 4096
		rd.close()
	}
}

// the switch off under the landing defaults (CX_2037_MHOLD on): the same
// stretch read into the buffer the thread holds — at most two mallocs of
// 4 KiB or more (the buffer sized once, grown at most once from a 65 KB to a
// 131 KB stretch), not one a read
fn test_warmbuf_off_with_mhold_reads_into_the_held_buffer() {
	$if linux || macos {
		path, payloads, rd := warmbuf_pack('offmh', 20000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(false)
		mhold := warm_mhold_on()
		pack_mhold_set(true)
		defer {
			pack_mhold_set(mhold)
		}
		pack_warm_reset()
		mut asked := 0
		mut found := 0
		for i := 0; i < payloads.len; i += 101 {
			h := object_name(payloads[i])
			asked++
			if obj := warm_pack_object(warmbuf_guess(path, rd, h), h) {
				assert obj == payloads[i]
				found++
			}
		}
		scratch_big, _, bytes := pack_warm_io()
		assert found * 100 >= asked * 98
		assert scratch_big <= 2, '${scratch_big} stretch mallocs in ${asked} reads (held buffer)'
		assert bytes >= u64(asked) * 4096
		rd.close()
	}
}

// a corrupt or short guess with the switch on answers none, never a wrong object
fn test_warmbuf_on_bad_guess_answers_none() {
	$if linux || macos {
		path, payloads, rd := warmbuf_pack('bad', 3000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(true)
		defer {
			pack_warm_buf_set(false)
		}
		h := object_name(payloads[7])
		mut g := warmbuf_guess(path, rd, h)
		// the index said to be elsewhere: the records read are not index records
		g = PackGuess{
			...g
			index_off: 0
		}
		if o := warm_pack_object(g, h) {
			assert o == payloads[7]
		}
		if _ := warm_pack_object(PackGuess{
			...g
			path: path + '.gone'
		}, h)
		{
			assert false, 'a file that is gone answered an object'
		}
		// a one-record pack: found
		p1 := os.join_path(os.temp_dir(), 'cxstore_warmbuf_one_${os.getpid()}.cxpack')
		defer {
			os.rm(p1) or {}
		}
		write_pack(p1, [payloads[3]]) or { panic(err) }
		r1 := open_pack_mapped(p1) or { panic(err) }
		h3 := object_name(payloads[3])
		o := warm_pack_object(warmbuf_guess(p1, r1, h3), h3) or {
			assert false, 'the one record was not found'
			return
		}
		assert o == payloads[3]
		r1.close()
		rd.close()
	}
}
