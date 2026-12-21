module cxstore

import os

// cx-private#2037 P19X (CX_2037_MHOLD): on W2's arm the warm read of a first
// touch malloc'd and freed the footer stretch around the index guess (65-131
// KB) on every call — 113,424 in 20 s, the malloc zone's fragmentation
// growing through the run (pp2037-p12xb2's census, site
// cxstore__warm_stretch_find + 52). With the switch on, the stretch is read
// into a buffer its thread holds and reuses, sized once: after a thread's
// first read no scratch malloc of 4 KiB or more, the same objects answered.
fn mhold_pack(tag string, n int) (string, [][]u8, PackReader) {
	path := os.join_path(os.temp_dir(), 'cxstore_mhold_${tag}_${os.getpid()}.cxpack')
	os.rm(path) or {}
	mut payloads := [][]u8{cap: n}
	for i in 0 .. n {
		payloads << 'mhold-doc-${i}-${'z'.repeat(i % 50)}'.bytes()
	}
	write_pack(path, payloads) or { panic('write: ${err}') }
	rd := open_pack_mapped(path) or { panic('open: ${err}') }
	return path, payloads, rd
}

fn mhold_guess(path string, rd PackReader, h []u8) PackGuess {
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

// reads every `step`-th object from `from` on; (asked, found)
fn mhold_reads(path string, payloads [][]u8, rd PackReader, from int, step int) (int, int) {
	mut asked := 0
	mut found := 0
	for i := from; i < payloads.len; i += step {
		h := object_name(payloads[i])
		asked++
		if obj := warm_pack_object(mhold_guess(path, rd, h), h) {
			if obj == payloads[i] {
				found++
			}
		}
	}
	return asked, found
}

fn test_mhold_on_a_thread_reuses_its_stretch_buffer() {
	$if linux || macos {
		path, payloads, rd := mhold_pack('one', 200000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(false)
		pack_mhold_set(true)
		defer {
			pack_mhold_set(false)
		}
		// warm-up: this thread's first read sizes its buffer
		mhold_reads(path, payloads, rd, 0, payloads.len)
		pack_warm_reset()
		asked, found := mhold_reads(path, payloads, rd, 1, 97)
		scratch_big, _, bytes := pack_warm_io()
		eprintln('mhold on: asked ${asked} found ${found} scratch>=4KiB ${scratch_big} pread ${bytes} B')
		assert found == asked, 'found ${found} of ${asked}'
		// red: one malloc of the footer stretch (65-131 KB) a read
		assert scratch_big == 0, '${scratch_big} stretch mallocs in ${asked} first touches on one thread'
		rd.close()
	}
}

fn mhold_thread(path string, payloads [][]u8, rd PackReader, from int) int {
	_, found := mhold_reads(path, payloads, rd, from, 211)
	return found
}

// eight threads: each mallocs its buffer once at most, every object answered
fn test_mhold_on_threads_malloc_once_each() {
	$if linux || macos {
		path, payloads, rd := mhold_pack('thr', 100000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(false)
		pack_mhold_set(true)
		defer {
			pack_mhold_set(false)
		}
		pack_warm_reset()
		mut ths := []thread int{}
		for t in 0 .. 8 {
			ths << spawn mhold_thread(path, payloads, rd, t)
		}
		found := ths.wait()
		mut want := 0
		for t in 0 .. 8 {
			for i := t; i < payloads.len; i += 211 {
				want++
			}
		}
		mut got := 0
		for f in found {
			got += f
		}
		scratch_big, _, _ := pack_warm_io()
		eprintln('mhold on, 8 threads: ${got} of ${want} found, scratch>=4KiB ${scratch_big}')
		assert got == want
		// red: ~3,800 (one a read)
		assert scratch_big <= 8, '${scratch_big} stretch mallocs over 8 threads'
		rd.close()
	}
}

// the switch off is today's read: one stretch malloc a call
fn test_mhold_off_is_todays_read() {
	$if linux || macos {
		path, payloads, rd := mhold_pack('off', 20000)
		defer {
			os.rm(path) or {}
		}
		pack_warm_buf_set(false)
		pack_mhold_set(false)
		pack_warm_reset()
		asked, found := mhold_reads(path, payloads, rd, 0, 101)
		scratch_big, _, _ := pack_warm_io()
		assert found * 100 >= asked * 98
		assert scratch_big == u64(asked), '${scratch_big} stretch mallocs in ${asked} reads'
		rd.close()
	}
}
