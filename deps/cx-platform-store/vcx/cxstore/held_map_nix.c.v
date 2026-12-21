module cxstore

import sync.stdatomic

// held_map — an append into the space zeroed ahead of the active log, made through a
// shared map of it (https://github.com/cx-home/cx-platform-store/issues/213, piece A). macOS,
// `background`: a 600 B append beside a device flush every 10 ms is 0.2 us, 2 to 2.7 by pwrite.
//
// The map and the file's page cache are the same pages, so a commit is what it was: its bytes
// are in the page cache before it is acknowledged, a kill loses none of them, and reads by
// descriptor (this process's or another's) see them. Two things differ from a write call:
//   - A write call puts an append's bytes into a page whole; a map's copy may be cut by the
//     page's write-out, and a power loss may then leave a part of an append before whole later
//     ones. So the append's first 8 bytes, its first record's two lengths, are stored LAST: a
//     part of an append always begins with 8 zero bytes, which no record does, and an open
//     takes it as an unfinished flush (pack_active_unborn), and only an append that lies in one
//     block of the file goes through the map (HeldMap.takes).
//   - A device flush covers only what was handed to the file system (msync): the flusher does
//     it before its flush (HeldMap.sync), and every other step that makes the log durable, or
//     stops holding it, does it first (HeldAppend.map_settle).

fn C.msync(base voidptr, len usize, flags int) int

// held_map maps [from, to) of `fd` (both multiples of zero_ahead_page); nil when it fails:
// the log is written by pwrite then
fn held_map(fd int, from i64, to i64) &HeldMap {
	if to <= from {
		return unsafe { nil }
	}
	p := C.mmap(unsafe { nil }, usize(to - from), C.PROT_READ | C.PROT_WRITE, C.MAP_SHARED,
		i32(fd), from)
	if p == voidptr(C.MAP_FAILED) {
		return unsafe { nil }
	}
	return &HeldMap{
		base: unsafe { &u8(p) }
		from: from
		to:   to
	}
}

pub fn (m &HeldMap) release() {
	if C.atomic_fetch_sub_u64(voidptr(&m.refs), 1) == 1 {
		C.munmap(m.base, usize(m.to - m.from))
	}
}

// put copies an append to the file offset `off`, its first 8 bytes last
fn (m &HeldMap) put(off i64, buf []u8) {
	unsafe {
		d := &u8(m.base) + (off - m.from)
		vmemcpy(d + 8, &u8(buf.data) + 8, buf.len - 8)
		C.atomic_thread_fence(C.memory_order_release)
		*(&u64(voidptr(d))) = *(&u64(buf.data)) // one store
	}
}

// sync hands [lo, hi)'s bytes to the file system and waits until they are written
pub fn (m &HeldMap) sync(lo i64, hi i64) bool {
	a := if lo < m.from { m.from } else { lo / zero_ahead_page * zero_ahead_page }
	b := if hi > m.to { m.to } else { hi }
	if b <= a {
		return true
	}
	return C.msync(unsafe { voidptr(m.base + (a - m.from)) }, usize(b - a), C.MS_SYNC) == 0
}
