module store

import os
import time

// store_group_rewrite_live_test.v — cx-platform-store#77: the group log's
// rewrite (GroupHost.maybe_rewrite, distributed_store.md §5.2 Compaction)
// replaces the log by its live records once a compaction has left it at
// least rewrite_at bytes and twice its live bytes. The live bytes it compares
// with must be what the log holds live NOW, not what it held at the last
// rewrite: a rewrite taken while the log held many entries the voter had not
// compacted yet (compaction trails the applied index under load) recorded
// that whole image as live, and once the next compaction dropped those
// entries the log kept them on media until it grew to twice that stale
// figure. Under a parallel make check the compacted group's log read
// 17,300,867 bytes against its 16 MiB bound (store_group_compact_test.v),
// about twice a resident-sized rewrite image. One voter, its own log on disk,
// no image function: the test drives the cuts itself (GroupHost.compact), so
// the state the rewrite sees is the same on every run.

struct RwNoLink {}

fn (mut t RwNoLink) send(to u32, payload []u8) {}

@[heap]
struct RwApplied {
mut:
	n int
}

fn rw_dir() string {
	return os.join_path(os.temp_dir(), 'cx_grp_rewrite_live_${os.getpid()}')
}

fn rw_data(i int) []u8 {
	mut b := 'e-${i:06}-'.bytes()
	b << []u8{len: 400, init: u8(`a` + index % 26)}
	return b
}

fn rw_propose(mut h GroupHost, from int, n int) {
	for i in from .. from + n {
		h.propose('g', rw_data(i), 10 * time.second) or { panic('propose ${i}: ${err.msg()}') }
	}
}

fn rw_compact(mut h GroupHost, index u64) {
	for _ in 0 .. 500 {
		h.compact('g', index) or {
			time.sleep(10 * time.millisecond)
			continue
		}
		return
	}
	panic('compact ${index} refused for 5 s')
}

fn rw_wait_rewrites(mut h GroupHost, want int, secs int) int {
	for _ in 0 .. secs * 100 {
		if h.rewrites >= want {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	return h.rewrites
}

fn test_a_rewrite_after_a_compaction_compares_the_log_with_its_live_bytes_now() {
	dir := rw_dir()
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	mut a := &RwApplied{}
	mut h := group_host_open_flushed(1, dir, GrpCfg{}, .nosync, RwNoLink{}, fn [mut a] (group string, e GrpEntry) string {
		a.n++
		return 'applied'
	}) or { panic(err) }
	h.quiet = true
	// no rewrite while the uncompacted entries pile up (the load's pace)
	h.rewrite_at = i64(1) << 40
	h.add_group('g', [u32(1)], 0)
	h.start()
	for _ in 0 .. 500 {
		st := h.status('g') or { GroupStatus{} }
		if st.leaseholder {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert (h.status('g') or { GroupStatus{} }).leaseholder, 'no leaseholder in 5 s'
	// a first cut: 1,000 entries, all but 10 compacted (~420 KB dead)
	rw_propose(mut h, 0, 1000)
	first := h.applied_index('g')
	rw_compact(mut h, first - 10)
	// then 600 entries (~250 KB) the voter has not compacted yet
	rw_propose(mut h, 1000, 600)
	// the rewrite runs now (the log is past twice its live bytes), over a
	// log whose live records are those 610 entries: its image is what the
	// log holds live at this moment
	h.rewrite_at = 64 << 10
	assert rw_wait_rewrites(mut h, 1, 5) == 1, 'the first rewrite did not run'
	big := i64(os.file_size(h.log_path))
	assert big > 200 << 10, 'the first rewrite kept ${big} bytes: the 610 entries are its live records'
	// the next compaction leaves 5 entries live: all but ~3 KB of the log is dead
	last := h.applied_index('g')
	rw_compact(mut h, last - 5)
	rw_propose(mut h, 1600, 1)
	got := rw_wait_rewrites(mut h, 2, 3)
	size := i64(os.file_size(h.log_path))
	eprintln('  log ${size} bytes after the cut to the last 5 entries (${big} before it; rewrites ${got})')
	assert got == 2 && size < 64 << 10, 'the compacted log keeps ${size} bytes (rewrites ${got}): its live bytes are ~3 KB, but the rewrite still waits for twice the ${big}-byte image of the last rewrite'
	h.stop()
	// the rewritten log reads back whole
	mut h2 := group_host_open_flushed(1, dir, GrpCfg{}, .nosync, RwNoLink{}, fn (group string, e GrpEntry) string {
		return 'applied'
	}) or { panic('the rewritten log does not reopen: ${err.msg()}') }
	h2.stop()
}
