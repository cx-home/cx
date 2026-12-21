@[has_globals]
module cxstore

import os
import sync.stdatomic

// HeldMap — [from, to) of the log's file mapped; let go at the last hold's release
@[heap]
pub struct HeldMap {
	base &u8 = unsafe { nil }
	from i64
	to   i64
mut:
	refs u64 = 1
}

// takes — the append goes through the map: it lies in the map and in ONE pack_active_blk block
// of the file, and is written from one buffer. A longer one, or one across a block's edge, is a
// write call's: part of it could reach the device in one block and not in the next, with its
// first 8 bytes there and nothing to show that the rest never was.
fn (m &HeldMap) takes(off i64, buf []u8, cuts []AppendCut) bool {
	n := i64(buf.len)
	return cuts.len == 0 && n >= 8 && off / pack_active_blk == (off + n - 1) / pack_active_blk
		&& m.covers(off, n)
}

// covers — the `n` bytes at `off` lie in the map
fn (m &HeldMap) covers(off i64, n i64) bool {
	return off >= m.from && off + n <= m.to
}

fn (m &HeldMap) hold() {
	C.atomic_fetch_add_u64(voidptr(&m.refs), 1)
}

// READ (tests): the appends made through a map
__global g_held_map_puts = u64(0)

// held_append_at writes an append at its place: through `m` when it has one that takes it
fn held_append_at(m &HeldMap, fd int, off i64, buf []u8, cuts []AppendCut) ! {
	if m != unsafe { nil } && off >= 0 && m.takes(off, buf, cuts) {
		m.put(off, buf)
		stdatomic.add_u64(&g_held_map_puts, 1)
		return
	}
	held_write_parts_at(fd, off, buf, cuts)!
}

// map_now — the map the next append may go through: at a level that asks no flush of its own
fn (h &HeldAppend) map_now() &HeldMap {
	return if h.level == .background || h.level == .nosync { h.map } else { unsafe { &HeldMap(nil) } }
}

// map_settle — the appends made through the map handed to the file system, under the owner's
// lock: before a flush that is not the flusher's, and before the log is closed
fn (mut h HeldAppend) map_settle() ! {
	if h.map == unsafe { nil } || h.synced >= h.size {
		return
	}
	if !h.map.sync(h.synced, h.size) {
		return error('cxstore: ${h.path}: msync failed: ${os.posix_get_error_msg(C.errno)}')
	}
	h.synced = h.size
}

// map_drop lets go of the map (map_settle first)
fn (mut h HeldAppend) map_drop() {
	if h.map != unsafe { nil } {
		h.map.release()
		h.map = unsafe { nil }
	}
}

// MapDue — what a flusher's pass hands to the file system before its device flush
pub struct MapDue {
	map &HeldMap = unsafe { nil }
	lo  i64
	ino u64
pub:
	hi i64
}

// log_map_due — the mapped appends no flush has covered, held for a sync off the lock (the
// caller calls run, then log_map_done under the lock). The owner's lock is held.
pub fn (mut b PackObjectBackend) log_map_due() MapDue {
	if b.active_log.map == unsafe { nil } {
		return MapDue{}
	}
	b.leadio_settle() or {}
	h := b.active_log
	if h.map == unsafe { nil } || h.synced >= h.size {
		return MapDue{}
	}
	h.map.hold()
	return MapDue{
		map: h.map
		lo:  h.synced
		hi:  h.size
		ino: h.ino
	}
}

// run syncs the due range and lets the map go; false when it failed
pub fn (d MapDue) run() bool {
	if d.map == unsafe { nil } {
		return true
	}
	ok := d.map.sync(d.lo, d.hi)
	d.map.release()
	return ok
}

pub fn (mut b PackObjectBackend) log_map_done(d MapDue) {
	if d.ino == b.active_log.ino && b.active_log.map != unsafe { nil } && d.hi > b.active_log.synced
		&& d.hi <= b.active_log.size {
		b.active_log.synced = d.hi
	}
}

// log_map_settle — map_settle for the owner's own flushes of the log. A leader's append may
// still be being copied, off the lock: it is settled first, as log_map_due does, or a part of it
// would count as handed over, with no flush after this one to cover the rest.
pub fn (mut b PackObjectBackend) log_map_settle() {
	b.leadio_settle() or {}
	b.active_log.map_settle() or { eprintln(err.msg()) }
}

// held_map_puts — READ (tests): the appends made through a map so far
pub fn held_map_puts() u64 {
	return stdatomic.load_u64(&g_held_map_puts)
}

// set_map_ahead — background appends go through a map of the zeroed space (the zeroing makes it)
pub fn (mut b PackObjectBackend) set_map_ahead(on bool) {
	b.active_log.map_on = on
}
