@[has_globals]
module cxstore

// active_log_view_limit_226.v — https://github.com/cx-home/cx-platform-store/issues/226 S4: the
// active log is read as one []u8 view (active_log_map), whose length is an int, so a log past
// max_int bytes is refused at the next seal and at every reopen (CXER1120, the #223 guard). The
// limit is one place, and a test lowers it.

__global (
	// tests: the view limit in bytes (0: max_int)
	g_active_log_view_max = i64(0)
	// READ: the commits refused because they would take the log past the view limit
	g_active_log_view_refusals = u64(0)
)

// active_log_view_reserve — the room under the view limit kept for the store's own writes (a
// seal's run blobs written through the log, at most jrun_steady_max() of runs after #226 S1):
// 256 MiB, an eighth of a smaller (test) limit
pub fn active_log_view_reserve(lim i64) i64 {
	r := lim / 8
	return if r < 256 * 1024 * 1024 { r } else { 256 * 1024 * 1024 }
}

// view_room_check — https://github.com/cx-home/cx-platform-store/issues/226 S4: a commit of
// the staged objects, `nrun` staged runs and the refs / lineage records refused (typed by the
// caller: a journal batch E_JOURNAL_OPEN_FAILED, a store write E_STORE_WRITE_FAILED) when it
// would take the active log past the view limit; a caller's commit has the limit less the
// reserve, a seal's through-write (part_through) the whole limit. The bytes are summed in i64
// (a page of 2 GiB passes an int).
fn (b &PackObjectBackend) view_room_check(nrun int, refs string, lin string) ! {
	mut need := i64(0)
	if refs != '' {
		need += 12 + refs.len
	}
	if lin != '' {
		need += 13 + lin.len
	}
	for p in b.pending {
		need += i64(12 + p.key.len) + p.blob.len
	}
	for i in 0 .. nrun {
		need += 13 + i64(b.run_pending[i].len)
	}
	lim := active_log_view_max()
	room := if b.part_through { lim } else { lim - active_log_view_reserve(lim) }
	at := b.active_log.size
	if at + need > room {
		g_active_log_view_refusals++
		return error('cxstore: active log: a commit of ${need} B at ${at} B would pass the view limit (${lim} B; ${room} B for a caller\'s commit): refused before its write (page the append)')
	}
}

// active_log_view_max — the largest active log read as one view (a test's limit, else max_int)
pub fn active_log_view_max() i64 {
	return if g_active_log_view_max > 0 { g_active_log_view_max } else { i64(max_int) }
}

// active_log_view_max_set — tests: the view limit (0: max_int)
pub fn active_log_view_max_set(n i64) {
	g_active_log_view_max = n
}
