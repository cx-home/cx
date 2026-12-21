module cxstore

// counter_struct_noscan answers n zeroed bytes the collector never reads as pointers
// (cx-platform-store#157): a counter struct holds integers only, and an ordinary heap
// object is read word by word as pointers, so a byte counter whose value grew into the
// heap's address range (box-p: ~4.5 GB) kept whatever object it landed in, and all that
// object reached, alive — store_journal_live_flat_2037_test's +20-24 MB readings.
// The const that points at the struct keeps it allocated; only its words go unread.
fn counter_struct_noscan(n usize) voidptr {
	return unsafe { vcalloc_noscan(isize(n)) }
}
