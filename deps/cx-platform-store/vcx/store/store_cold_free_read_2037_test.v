module store

// cx-private#2037 row W2: a stream's first touch reads the store's cold stack —
// the head alias's record, then its doc's — and on a store of 10 M streams each
// is a page of a mapped refs image the device has to bring; under the store's
// op-lock, one writer at a time. A reader may now read the cold images with the
// lock let go, once it has registered under it (cold_free_read_enter): an
// image's close waits for those readers before it unmaps, and a reader that
// finds a close under way reads nothing off the lock.
import os
import sync.stdatomic
import time

fn cfr_level(dir string, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		docs << ColdDoc{
			key:  'ref/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${i:08}'
			value: 'ref/${i:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'cfr-level')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

fn cfr_close(mut l ColdRefs, done &u64) {
	l.close()
	stdatomic.store_u64(done, 1)
}

fn test_an_images_close_waits_for_the_readers_off_the_lock() {
	dir := os.join_path(os.temp_dir(), 'cx_cold_free_read_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut l := cfr_level(dir, 2000)
	st := cold_stack_of([l], ['cfr-level'], ['x'])
	// the filters alone answer whether a name may be there
	assert st.alias_maybe('a/00000007')
	mut ruled_out := 0
	for i in 0 .. 200 {
		if !st.alias_maybe('no-such-stream/${i}') {
			ruled_out++
		}
	}
	assert ruled_out >= 180, 'the filters ruled out ${ruled_out} of 200 names the level does not hold'
	// a reader registered for a read off the lock: the close does not unmap
	// under it
	assert cold_free_read_enter()
	mut done := u64(0)
	t := spawn cfr_close(mut l, &done)
	time.sleep(60 * time.millisecond)
	assert stdatomic.load_u64(&done) == 0, 'the image was closed under a reader registered off the lock'
	// the reader still reads the image it took
	v := st.alias_value('a/00001999') or { panic('the alias is gone under the reader') }
	assert v == 'ref/00001999'
	// while the close waits, a new reader is told not to read
	assert !cold_free_read_enter(), 'a reader was admitted while an image was being closed'
	cold_free_read_exit()
	t.wait()
	assert stdatomic.load_u64(&done) == 1
	// with no close under way readers are admitted again, and both counts are back to none
	assert cold_free_read_enter()
	cold_free_read_exit()
	assert stdatomic.load_u64(&g_cold_free_readers) == 0 && stdatomic.load_u64(&g_cold_closing) == 0
}
