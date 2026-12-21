@[has_globals]
module cxstore

// cx-platform-store#224 S1 (DESIGN-224 correction, issuecomment-7880692208): a fold's held
// buffers grow to the largest entry it copies (fd_entry_held reads one entry into `entry`,
// digest_unpack_into one entry's packed payload into `unpacked`). On a journal's row that
// entry was a stream's whole run list. READ only: the largest `entry.cap + unpacked.cap` a
// fold through fold_perform_held ended with, and the folds counted.
__global (
	g_fold_held_peak  = u64(0)
	g_fold_held_folds = u64(0)
)

fn fold_held_note(sc &FoldScratch) {
	n := u64(sc.entry.cap) + u64(sc.unpacked.cap)
	if n > g_fold_held_peak {
		g_fold_held_peak = n
	}
	g_fold_held_folds++
}

// fold_held_peak — READ: the largest held buffers a fold ended with since the last reset
pub fn fold_held_peak() u64 {
	return g_fold_held_peak
}

// fold_held_folds — READ: the folds through fold_perform_held
pub fn fold_held_folds() u64 {
	return g_fold_held_folds
}

// fold_held_reset — READ: the peak set back to 0 (tests)
pub fn fold_held_reset() {
	g_fold_held_peak = 0
}
