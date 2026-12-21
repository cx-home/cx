module store

// cx-private#2037 row W2: a first touch reads the store's cold stack with NO
// lock held (cold_free_read_enter .. cold_free_read_exit), and an image's
// close waits for those readers before it lets go of what they read — but
// only for an image that is MAPPED. A level a checkpoint built in memory
// (cold_image_mem, #784 S2b) is replaced by its landed file at the adopt and
// closed there: its close freed the block-check table (okp) at once, under a
// reader in the middle of a lookup, and the reader's next block check read
// address 0x14d (block 333 of a nil table) — SIGSEGV in ColdImage.ensure under
// jrn_first_touch_warm > ColdStack.doc_root_blob, twice on box-2 12-01 (W2,
// 64 writers, 10 M aggregates: ~/Library/Logs/DiagnosticReports/
// w2s-2026-12-01-154719.ips, w2s-2026-12-01-184533.ips). Every close now
// waits for the free readers, mapped or not.
import time

fn cmc_image() &ColdImage {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. 2_000 {
		docs << ColdDoc{
			key:  'ref/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${i:08}'
			value: 'ref/${i:08}'
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	return cold_image_mem(img, 'cmc-mem') or { panic(err) }
}

fn cmc_close(mut im ColdImage, mut done &u64) {
	im.close()
	unsafe {
		*done = 1
	}
}

fn test_a_mem_image_close_waits_for_the_free_readers_2037() {
	mut im := cmc_image()
	assert im.mem && im.map_len == 0
	assert im.okp != unsafe { nil }
	// a reader off the lock is inside (it registered under the op-lock)
	assert cold_free_read_enter()
	mut done := &u64(unsafe { nil })
	unsafe {
		done = &u64(malloc(8))
		*done = 0
	}
	th := spawn cmc_close(mut im, mut done)
	time.sleep(50 * time.millisecond)
	// the close has not let go of what the reader reads
	assert unsafe { *done } == 0, 'a mem image was closed under a free reader'
	assert im.okp != unsafe { nil }, 'a mem image freed its block table under a free reader'
	im.ensure(0, 64)
	// the reader leaves: the close goes on
	cold_free_read_exit()
	th.wait()
	assert unsafe { *done } == 1
	assert im.okp == unsafe { nil }
}
