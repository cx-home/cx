module cxstore

// cx-private#2037 LEVERS P10X: no held pack is read by pread here (packs are
// read whole, open_pack_ref); these answer for the pread reader's calls in
// pack.v, which a reader with fd < 0 never makes.

fn pack_fd_let_go(fd int) {}

fn pack_pread_full(fd int, mut buf []u8, off i64) bool {
	return false
}

fn (r &PackReader) fd_block_ok(b int, lo i64, hi i64) bool {
	return false
}

fn (r &PackReader) fd_rec(rec_off i64) []u8 {
	return []u8{}
}

fn (r &PackReader) fd_entry(off i64) ?PackReader {
	return none
}

fn (r &PackReader) fd_block_ok_held(b int, lo i64, hi i64, mut blk []u8) bool {
	return false
}

fn (r &PackReader) fd_entry_held(off i64, mut held []u8) ?PackReader {
	return none
}
