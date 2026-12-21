@[has_globals]
module cxstore

// https://github.com/cx-home/cx-platform-store/issues/213 piece B, tests: the next append to an
// active log (flush_with_refs_lin, the one a group-commit leader and store_bg1_commit both make)
// answers an error with nothing written, so a test reads a failed write the same way in both
__global g_pack_fail_write = int(0)

// fail_next_log_write — tests: the next active-log append answers an error, nothing written
pub fn fail_next_log_write() {
	g_pack_fail_write = 1
}
