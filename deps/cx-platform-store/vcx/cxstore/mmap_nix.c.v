module cxstore

import os
import sync.stdatomic

// mmap-backed pack reader (POSIX; issue #88). open_pack reads the whole file
// into RAM via read_bytes; open_pack_mapped maps it instead, so large packs are
// not fully resident. The mapped bytes are wrapped as a `.nofree` []u8 view (V
// must not free the mapping) and released by PackReader.close() → munmap. Any
// failure falls back to open_pack, so callers always get a working reader.

#include <sys/mman.h>
#include "@DIR/warm_hold.h"

fn C.cx_warm_hold_buf(n usize, fresh &int) voidptr

fn C.munmap(addr voidptr, length usize) int

pub fn open_pack_mapped(path string) !PackReader {
	mut f := os.open(path) or { return open_pack(path) }
	size := os.file_size(path)
	if size == 0 {
		f.close()
		return open_pack(path)
	}
	if size > u64(max_int) {
		// a map is one []u8 whose length is an int: past max_int it would wrap
		// (https://github.com/cx-home/cx-platform-store/issues/223)
		f.close()
		return error('cxstore: pack over 2 GiB needs the descriptor reader: ${path} (${size} B)')
	}
	ptr := unsafe { C.mmap(voidptr(0), usize(size), C.PROT_READ, C.MAP_PRIVATE, i32(f.fd), 0) }
	f.close()
	if isnil(ptr) || ptr == voidptr(C.MAP_FAILED) {
		return open_pack(path)
	}
	mut data := []u8{}
	unsafe {
		data.data = ptr
		data.len = int(size)
		data.cap = int(size)
		data.flags = .nofree // V must not free the mapping; munmap owns it
	}
	mut r := parse_pack(data) or {
		unsafe { C.munmap(ptr, usize(size)) }
		return err
	}
	r.map_ptr = ptr
	r.map_len = usize(size)
	pack_fd_note_mapped(i64(size))
	return r
}

// renew maps the pack at `path` afresh over its mapping (MAP_FIXED): the same
// bytes at the same addresses, so a reader on another thread reads on and the
// footer blocks' CRC state stays, while the pages the old mapping had faulted
// in — the footer index and fingerprints the put path's dedup probes walk —
// leave the process's resident set (cx-platform-store#58, store.md §10.1
// Resident memory). A pack read whole into memory, or a file that no longer
// maps at its size, is left as it is; a refused map keeps the old mapping on
// XNU, and on Linux (which may already have removed it) stops the process
// rather than leave a hole a reader would fault on.
fn (r &PackReader) renew(path string) {
	if r.map_len == 0 || os.file_size(path) != u64(r.map_len) {
		return
	}
	mut f := os.open(path) or { return }
	p := unsafe { C.mmap(r.map_ptr, r.map_len, C.PROT_READ, C.MAP_PRIVATE | C.MAP_FIXED, i32(f.fd), 0) }
	f.close()
	if p != r.map_ptr {
		$if linux {
			panic('cx store: pack ${os.base(path)}: its renewed mapping was refused and the old one may be gone; restart the process')
		}
	}
}

fn C.memcmp(a voidptr, b voidptr, n usize) int

// PackWarmCounts — warm_pack_object calls, and the ones that found the key's
// record in the stretch they read and went on to read its entry (tests read
// them through pack_warm_counts; this module is built without globals)
@[heap]
struct PackWarmCounts {
mut:
	reads u64
	found u64
	// CX_2037_WARMBUF counters: the warm read's scratch mallocs of 4 KiB or
	// more (the footer stretch's buffer), its entry buffers of 4 KiB or more,
	// and the bytes it preads (index and entry)
	scratch_big u64
	entry_big   u64
	pread_bytes u64
	// the switch: 0 not read yet, 1 off, 2 on
	warmbuf u64
	// CX_2037_MHOLD (cx-private#2037 P19X), the same states
	mhold u64
}

const pack_warm = unsafe { &PackWarmCounts(counter_struct_noscan(sizeof(PackWarmCounts))) }

// pack_warm_counts — (calls, calls that found and read the entry) so far
pub fn pack_warm_counts() (u64, u64) {
	unsafe {
		return stdatomic.load_u64(&pack_warm.reads), stdatomic.load_u64(&pack_warm.found)
	}
}

// pack_warm_io — (scratch mallocs >= 4 KiB, entry buffers >= 4 KiB, bytes
// pread) of the warm reads so far (cx-private#2037 P14X)
pub fn pack_warm_io() (u64, u64, u64) {
	unsafe {
		return stdatomic.load_u64(&pack_warm.scratch_big), stdatomic.load_u64(&pack_warm.entry_big), stdatomic.load_u64(&pack_warm.pread_bytes)
	}
}

// pack_warm_reset zeroes the counts (tests)
pub fn pack_warm_reset() {
	unsafe {
		stdatomic.store_u64(&pack_warm.reads, 0)
		stdatomic.store_u64(&pack_warm.found, 0)
		stdatomic.store_u64(&pack_warm.scratch_big, 0)
		stdatomic.store_u64(&pack_warm.entry_big, 0)
		stdatomic.store_u64(&pack_warm.pread_bytes, 0)
	}
}

// warm_buf_on — CX_2037_WARMBUF (cx-private#2037 P14X): off unless set to 1,
// read once a process
fn warm_buf_on() bool {
	mut st := unsafe { stdatomic.load_u64(&pack_warm.warmbuf) }
	if st == 0 {
		st = if os.getenv('CX_2037_WARMBUF') == '1' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&pack_warm.warmbuf, st) }
	}
	return st == 2
}

// pack_warm_buf_set sets CX_2037_WARMBUF for this process (tests)
pub fn pack_warm_buf_set(on bool) {
	unsafe { stdatomic.store_u64(&pack_warm.warmbuf, if on { u64(2) } else { u64(1) }) }
}

// warm_mhold_on — CX_2037_MHOLD (cx-private#2037 P19X): on unless set to 0 (landing default),
// read once a process: the warm read's footer stretch read into a buffer its
// thread holds and reuses, not one malloc'd and freed a call
fn warm_mhold_on() bool {
	mut st := unsafe { stdatomic.load_u64(&pack_warm.mhold) }
	if st == 0 {
		st = if os.getenv('CX_2037_MHOLD') != '0' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&pack_warm.mhold, st) }
	}
	return st == 2
}

// pack_mhold_set sets CX_2037_MHOLD for this process (tests)
pub fn pack_mhold_set(on bool) {
	unsafe { stdatomic.store_u64(&pack_warm.mhold, if on { u64(2) } else { u64(1) }) }
}

const warm_entry_cap = i64(1 << 20)

// warm_pack_object reads, through a descriptor of its own, what a lookup of
// `key` in the pack of guess `g` reads from the pack's mapping — the footer
// blocks around the index search's first guess and, when the key's record is
// in them, the entry it names — and answers the object: the entry's payload,
// decoded and verified against `key` exactly as the reader's own lookup
// verifies it (cx-private#2037 W2). It holds nothing of the store — no lock,
// no reader, no mapping — so any number of threads run it side by side, and
// what it answers is the object under `key` or nothing: a file that is gone,
// shorter, another file by now, or an entry that does not hash to the key
// answers none. The caller may keep the object as the store's own read of it
// (it is content-addressed), and the pages read are in the page cache the
// pack's mapping shares.
pub fn warm_pack_object(g PackGuess, key []u8) ?[]u8 {
	unsafe { stdatomic.add_u64(&pack_warm.reads, 1) }
	if g.path == '' || g.n < 44 || g.at < 0 || key.len != 32 {
		return none
	}
	// CX_2037_PACKFD: the held pack's own descriptor, referenced for this read
	held_fd := pack_fd_take(g.fdev, g.fino)
	fd := if held_fd >= 0 { held_fd } else { C.open(&char(g.path.str), C.O_RDONLY) }
	if held_fd < 0 {
		pack_fd_note_open()
	}
	if fd < 0 {
		return none
	}
	defer {
		if held_fd >= 0 {
			pack_fd_give(held_fd)
		} else {
			C.close(fd)
		}
	}
	mut entry_off := i64(-1)
	if warm_buf_on() {
		// CX_2037_WARMBUF: the index searched one 4 KiB block at a time in
		// this frame's buffer — no stretch malloc'd, one block read a first
		// touch for a uniformly named key
		entry_off = warm_index_find(fd, g, key)
		if entry_off < 0 {
			return none
		}
	} else {
		entry_off = warm_stretch_find(fd, g, key)
	}
	if entry_off < 0 {
		return none
	}
	entry := read_entry_fd(fd, entry_off)
	warm_note_entry(entry.len)
	if entry.len < 44 {
		return none
	}
	// decoded and verified by the reader's own code, over these bytes alone
	rd := PackReader{
		data:    entry
		stamped: g.stamped
	}
	obj := rd.entry_payload(0) or { return none }
	if entry[5] & 4 != 0 || !object_name_is(obj, key) {
		// a keyed entry's bytes do not hash to its key: the owning layer
		// verifies those, under the store's lock as before
		return none
	}
	unsafe { stdatomic.add_u64(&pack_warm.found, 1) }
	return obj
}

const warm_index_block = 4096

// warm_rec_key — the first 8 bytes of the index record at `p`, big-endian
// (pack_key_u64 over a pointer)
@[inline]
fn warm_rec_key(p &u8) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(unsafe { p[i] })
	}
	return v
}

// warm_rec_off — the entry offset an index record at `p` names (u64 LE at 32)
@[inline]
fn warm_rec_off(p &u8) i64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(unsafe { p[32 + i] }) << (8 * u32(i))
	}
	return i64(v)
}

// warm_index_find — the entry offset of `key`'s record in the footer index of
// guess `g`, read through `fd` one 4 KiB block at a time into a buffer of this
// frame (cx-private#2037 P14X, CX_2037_WARMBUF): an interpolation search over
// the records' first 8 key bytes (SHA-256 names are uniform: the first block
// read holds the record for all but a stray key), the block's first and last
// whole records narrowing the range when it does not. -1 when the index does
// not hold the key, or when a read is short.
fn warm_index_find(fd int, g PackGuess, key []u8) i64 {
	if g.count <= 0 || g.index_off < 0 {
		return -1
	}
	mut buf := [warm_index_block]u8{}
	idx_end := g.index_off + i64(g.count) * 44
	want := u64(key[0]) << 56 | u64(key[1]) << 48 | u64(key[2]) << 40 | u64(key[3]) << 32 | u64(key[4]) << 24 | u64(key[5]) << 16 | u64(key[6]) << 8 | u64(key[7])
	mut lo := i64(0)
	mut hi := i64(g.count) - 1
	mut lk := u64(0)
	mut hk := max_u64
	for _ in 0 .. 24 {
		if lo > hi {
			return -1
		}
		mut at := lo
		if hi > lo && hk > lk {
			mut frac := 0.0
			if want >= hk {
				frac = 1.0
			} else if want > lk {
				frac = f64(want - lk) / f64(hk - lk)
			}
			at = lo + i64(frac * f64(hi - lo))
			if at < lo {
				at = lo
			} else if at > hi {
				at = hi
			}
		}
		rec_off := g.index_off + at * 44
		mut start := rec_off - rec_off % warm_index_block
		if rec_off + 44 > start + warm_index_block {
			start = rec_off + 44 - warm_index_block
		}
		if start < g.index_off {
			start = g.index_off
		}
		mut end := start + warm_index_block
		if end > idx_end {
			end = idx_end
		}
		got := i64(C.pread(fd, voidptr(&buf[0]), usize(end - start), start))
		if got > 0 {
			unsafe { stdatomic.add_u64(&pack_warm.pread_bytes, int(got)) }
		}
		if got < 44 {
			return -1
		}
		end = start + got
		// the whole records this block holds: ra..rb (it holds `at`'s unless short)
		ra := (start - g.index_off + 43) / 44
		rb := (end - g.index_off) / 44 - 1
		if ra > rb || ra > at || rb < at {
			return -1
		}
		pa := unsafe { &buf[0] + int(g.index_off + ra * 44 - start) }
		ca := unsafe { C.memcmp(voidptr(pa), voidptr(key.data), usize(32)) }
		if ca > 0 {
			hi = ra - 1
			hk = warm_rec_key(pa)
			continue
		}
		pb := unsafe { &buf[0] + int(g.index_off + rb * 44 - start) }
		cb := unsafe { C.memcmp(voidptr(pb), voidptr(key.data), usize(32)) }
		if cb < 0 {
			lo = rb + 1
			lk = warm_rec_key(pb)
			continue
		}
		// in this block, if anywhere
		mut l := ra
		mut h := rb
		for l <= h {
			mid := (l + h) / 2
			rec := unsafe { &buf[0] + int(g.index_off + mid * 44 - start) }
			c := unsafe { C.memcmp(voidptr(rec), voidptr(key.data), usize(32)) }
			if c == 0 {
				return warm_rec_off(rec)
			} else if c < 0 {
				l = mid + 1
			} else {
				h = mid - 1
			}
		}
		return -1
	}
	return -1
}

// warm_stretch_find — today's search (CX_2037_WARMBUF off): the guess's whole
// stretch malloc'd and pread, the record looked for in it
fn warm_stretch_find(fd int, g PackGuess, key []u8) i64 {
	// CX_2037_MHOLD (cx-private#2037 P19X): the stretch read into the buffer
	// this thread holds (sized once, freed at the thread's exit), not one
	// malloc'd and freed a call
	held := warm_mhold_on()
	mut fresh := 1
	buf := if held {
		unsafe { &u8(C.cx_warm_hold_buf(usize(g.n), &fresh)) }
	} else {
		unsafe { &u8(C.malloc(usize(g.n))) }
	}
	if buf == unsafe { nil } {
		return -1
	}
	if g.n >= 4096 && fresh != 0 {
		unsafe { stdatomic.add_u64(&pack_warm.scratch_big, 1) }
	}
	got := i64(C.pread(fd, voidptr(buf), usize(g.n), g.at))
	if got > 0 {
		unsafe { stdatomic.add_u64(&pack_warm.pread_bytes, int(got)) }
	}
	mut entry_off := i64(-1)
	if got >= 44 {
		// the index records the stretch holds whole: record i is at
		// index_off + 44 i, sorted by key
		// (a stretch that begins in the footer's head, before the index, holds record 0)
		mut lo := if g.at > g.index_off { (g.at - g.index_off + 43) / 44 } else { i64(0) }
		mut hi := (g.at + got - g.index_off) / 44 - 1
		if hi > i64(g.count) - 1 {
			hi = i64(g.count) - 1
		}
		for lo <= hi {
			mid := (lo + hi) / 2
			rec := unsafe { buf + int(g.index_off + mid * 44 - g.at) }
			c := unsafe { C.memcmp(voidptr(rec), voidptr(key.data), usize(32)) }
			if c == 0 {
				mut v := u64(0)
				for i in 0 .. 8 {
					v |= u64(unsafe { rec[32 + i] }) << (8 * u32(i))
				}
				entry_off = i64(v)
				break
			} else if c < 0 {
				lo = mid + 1
			} else {
				hi = mid - 1
			}
		}
	}
	if !held {
		unsafe { C.free(voidptr(buf)) }
	}
	return entry_off
}

// warm_note_entry counts an entry read of `n` bytes: its 44-byte header read
// first, then the whole entry
fn warm_note_entry(n int) {
	unsafe {
		stdatomic.add_u64(&pack_warm.pread_bytes, 44 + n)
		if n >= 4096 {
			stdatomic.add_u64(&pack_warm.entry_big, 1)
		}
	}
}

// read_entry_fd reads the pack entry at `off` through `fd`: its 44-byte header
// (the payload's length at 40), the payload and the CRC after it. Empty when
// the file does not hold a whole entry there, or the entry is over
// warm_entry_cap.
fn read_entry_fd(fd int, off i64) []u8 {
	return read_entry_fd_upto(fd, off, warm_entry_cap)
}

// read_entry_fd_upto is read_entry_fd for an entry whose payload is at most
// `cap` bytes (a held pack read by pread: up to its footer)
fn read_entry_fd_upto(fd int, off i64, cap i64) []u8 {
	mut head := [44]u8{}
	if C.pread(fd, voidptr(&head[0]), usize(44), off) != 44 {
		return []u8{}
	}
	plen := i64(u32(head[40]) | u32(head[41]) << 8 | u32(head[42]) << 16 | u32(head[43]) << 24)
	if plen < 0 || plen > cap {
		return []u8{}
	}
	want := int(44 + plen + 4)
	mut entry := []u8{len: want}
	mut have := 0
	for have < want {
		n := int(C.pread(fd, voidptr(unsafe { &entry[have] }), usize(want - have), off + i64(have)))
		if n <= 0 {
			break
		}
		have += n
	}
	if have < int(44 + plen) {
		return []u8{}
	}
	// an entry at the file's very end has no CRC after it: the reader checks
	// the CRC only where the entry's flags name one and the bytes are there
	if have < want {
		entry = unsafe { entry[..have] }
	}
	return entry
}

// read_entry_fd_held is read_entry_fd_upto into `held` (grown when an entry
// is longer, reused otherwise): the answer is a view of it
fn read_entry_fd_held(fd int, off i64, cap i64, mut held []u8) []u8 {
	mut head := [44]u8{}
	if C.pread(fd, voidptr(&head[0]), usize(44), off) != 44 {
		return []u8{}
	}
	plen := i64(u32(head[40]) | u32(head[41]) << 8 | u32(head[42]) << 16 | u32(head[43]) << 24)
	if plen < 0 || plen > cap {
		return []u8{}
	}
	want := int(44 + plen + 4)
	// https://github.com/cx-home/cx-platform-store/issues/207: the held buffer's room is its
	// capacity, not its length — an active-log read leaves it at that object's length
	// (active_get_held), and a compaction's walk reads both: sized by length, the first
	// pack entry past the log's object allocated a second buffer of twice the entry
	// (131 KB, zero-filled) beside the first
	if held.cap < want {
		held = []u8{len: if want > 4096 { want + want / 2 } else { 4096 }}
	} else if held.len < want {
		unsafe {
			held.len = want
		}
	}
	mut have := 0
	for have < want {
		n := int(C.pread(fd, voidptr(unsafe { &held[have] }), usize(want - have), off + i64(have)))
		if n <= 0 {
			break
		}
		have += n
	}
	if have < int(44 + plen) {
		return []u8{}
	}
	return unsafe { held[..have] }
}

fn (r &PackReader) unmap() {
	if r.map_len > 0 {
		unsafe { C.munmap(r.map_ptr, r.map_len) }
		pack_fd_note_mapped(-i64(r.map_len))
	}
}
