@[has_globals]
module cxstore

// active_log_file_cap_226.v — https://github.com/cx-home/cx-platform-store/issues/226: the
// active log's FILE is bounded, not only its live bytes. Under steady appends a store's runs are
// sealed by background jobs, and each install takes its prefix out of the log's live bytes
// (runs_sealed_prefix), but the records stay in the file until the log rotates; a log whose every
// install finds a rest of one seal bound or more never rotates, and a 48 M-record append-all left
// a 9 GB log the reopen refused (CXER1120, the #223 2 GiB guard). A log whose file reaches
// pack_active_file_cap is due, whatever its live bytes (DESIGN-226 point 1).

// pack_active_file_cap — the active log's file length past which the log is due to rotate:
// 512 MiB, a quarter of the #223 2 GiB view guard (the file is bounded at two caps plus one
// flush: store/journal_run_seal_bg.v, store_jrun_seal_flushed)
pub const pack_active_file_cap = i64(512 * 1024 * 1024)

__global (
	// tests: the cap (0: pack_active_file_cap)
	g_pack_active_file_cap = i64(0)
	// READ: the log's rotations (seal_rotate), the largest log end a flush left, and the bytes
	// a seal's run blobs wrote through the log (stage_through)
	g_pack_active_rotations    = u64(0)
	g_pack_active_log_max      = i64(0)
	g_pack_active_through_bytes = u64(0)
)

// pack_active_file_cap_now — the cap in force (a test's, else pack_active_file_cap)
pub fn pack_active_file_cap_now() i64 {
	return if g_pack_active_file_cap > 0 { g_pack_active_file_cap } else { pack_active_file_cap }
}

// pack_active_file_cap_set — tests: the cap (0: the default)
pub fn pack_active_file_cap_set(n i64) {
	g_pack_active_file_cap = n
}

// log_file_over — the active log's file has reached the cap
pub fn (b &PackObjectBackend) log_file_over() bool {
	return b.active_on() && b.log_end() >= pack_active_file_cap_now()
}

// log_file_over_hard — the file has reached the hard backstop, two caps (1 GiB at the default cap:
// cx-platform-store#226 S6): past it the appending thread seals whatever the rest
pub fn (b &PackObjectBackend) log_file_over_hard() bool {
	return b.active_on() && b.log_end() >= 2 * pack_active_file_cap_now()
}

// pack_active_log_note — a flush's end: the largest log end is read for the row (READ)
pub fn (b &PackObjectBackend) pack_active_log_note() {
	e := b.log_end()
	if e > g_pack_active_log_max {
		g_pack_active_log_max = e
	}
}

// pack_active_226_counts — READ: rotations, the largest log end, the bytes written through
pub fn pack_active_226_counts() (u64, i64, u64) {
	return g_pack_active_rotations, g_pack_active_log_max, g_pack_active_through_bytes
}

// pack_active_226_reset — tests and rows: the counts from zero
pub fn pack_active_226_reset() {
	g_pack_active_rotations = 0
	g_pack_active_log_max = 0
	g_pack_active_through_bytes = 0
}
