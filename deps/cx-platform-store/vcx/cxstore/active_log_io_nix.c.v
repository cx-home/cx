module cxstore

import os

// active_log_io — the active log's payloads read back from the log file
// (cx-platform-store#17: the log's objects are not held in memory).

#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>

fn C.pread(fd int, buf voidptr, n usize, off i64) isize

// active_log_map maps the log read-only: its bytes as a `.nofree` view, and
// the mapping to release (nil, 0 for an empty file).
fn active_log_map(path string) !([]u8, voidptr, usize) {
	size := os.file_size(path)
	if size == 0 {
		return []u8{}, unsafe { nil }, usize(0)
	}
	if size > u64(active_log_view_max()) {
		// one []u8 view: its length is an int, so past max_int it would wrap
		// (https://github.com/cx-home/cx-platform-store/issues/223; #226 S4: a test lowers it)
		return error('cxstore: active log ${path} over the view limit (${size} B): unreadable as one view')
	}
	mut f := os.open(path) or { return error('cxstore: active log ${path} unreadable: ${err.msg()}') }
	ptr := unsafe { C.mmap(voidptr(0), usize(size), C.PROT_READ, C.MAP_PRIVATE, i32(f.fd), 0) }
	f.close()
	if isnil(ptr) || ptr == voidptr(C.MAP_FAILED) {
		d := os.read_bytes(path) or {
			return error('cxstore: active log ${path} unreadable: ${err.msg()}')
		}
		return d, unsafe { nil }, usize(0)
	}
	mut data := []u8{}
	unsafe {
		data.data = ptr
		data.len = int(size)
		data.cap = int(size)
		data.flags = .nofree
	}
	return data, ptr, usize(size)
}

fn active_log_unmap(ptr voidptr, n usize) {
	if n > 0 {
		unsafe { C.munmap(ptr, n) }
	}
}

// active_log_pread reads `n` payload bytes at `off` of the log (one open,
// one pread, one close — a read of a not-yet-sealed object is rare: the put
// path asks the in-memory key set, never the payload).
fn active_log_pread(path string, off i64, n int) ?[]u8 {
	fd := C.open(&char(path.str), C.O_RDONLY | C.O_CLOEXEC)
	if fd < 0 {
		return none
	}
	defer {
		C.close(fd)
	}
	return active_log_pread_fd(fd, off, n)
}

// active_log_pread_fd reads `n` payload bytes at `off` through an open
// descriptor (the log's held one: no open, no close — #784 S0).
fn active_log_pread_fd(fd int, off i64, n int) ?[]u8 {
	mut out := []u8{len: n}
	mut got := 0
	for got < n {
		r := unsafe { C.pread(fd, &out[got], usize(n - got), off + i64(got)) }
		if r <= 0 {
			if r < 0 && C.errno == C.EINTR {
				continue
			}
			return none
		}
		got += int(r)
	}
	return out
}

// active_log_pread_raw reads `n` bytes at `off` through `fd` into `p` (a key read of the log's
// index: no array, https://github.com/cx-home/cx-platform-store/issues/212 P2)
fn active_log_pread_raw(fd int, p &u8, n int, off i64) bool {
	mut got := 0
	for got < n {
		r := unsafe { C.pread(fd, p + got, usize(n - got), off + i64(got)) }
		if r <= 0 {
			if r < 0 && C.errno == C.EINTR {
				continue
			}
			return false
		}
		got += int(r)
	}
	return true
}

// active_log_pread_held_fd reads buf.len payload bytes at `off` into `buf` (active_get_held)
fn active_log_pread_held_fd(fd int, off i64, mut buf []u8) bool {
	n := buf.len
	mut got := 0
	for got < n {
		r := unsafe { C.pread(fd, &buf[got], usize(n - got), off + i64(got)) }
		if r <= 0 {
			if r < 0 && C.errno == C.EINTR {
				continue
			}
			return false
		}
		got += int(r)
	}
	return true
}

// active_log_pread_into reads up to `n` bytes (at most buf.len) at `off` of an
// open log into `buf` (fewer at its end); answers the bytes read, -1 on an error (cx-platform-store#194).
fn active_log_pread_into(fd int, mut buf []u8, n int, off i64) int {
	want := if n < buf.len { n } else { buf.len }
	mut got := 0
	for got < want {
		r := unsafe { C.pread(fd, &buf[got], usize(want - got), off + i64(got)) }
		if r < 0 && C.errno == C.EINTR {
			continue
		}
		if r < 0 {
			return -1
		}
		if r == 0 {
			break
		}
		got += int(r)
	}
	return got
}

// active_log_size — the bytes of the open file (-1: fstat failed)
fn active_log_size(fd int) i64 {
	mut st := C.stat{}
	if unsafe { C.fstat(fd, &st) } != 0 {
		return -1
	}
	return i64(st.st_size)
}

// active_log_close closes a descriptor active_log_open_ro gave.
fn active_log_close(fd int) {
	C.close(fd)
}

fn C.dup(fd int) int

// active_log_open_ro — a read-only descriptor of `path` (-1 on failure): a
// flush handle on a log no append holds open yet (#784 W1).
fn active_log_open_ro(path string) int {
	return C.open(&char(path.str), C.O_RDONLY | C.O_CLOEXEC)
}

// active_log_open_ro_in — a read-only descriptor of `dir`/`name` (-1 on failure), the path
// joined on the stack: a key read of the log's index allocates nothing
// (https://github.com/cx-home/cx-platform-store/issues/212 P2)
fn active_log_open_ro_in(dir string, name string) int {
	n := dir.len + 1 + name.len
	if n >= 1024 {
		return -1
	}
	mut p := [1024]u8{}
	unsafe {
		vmemcpy(&p[0], dir.str, dir.len)
		p[dir.len] = `/`
		vmemcpy(&p[dir.len + 1], name.str, name.len)
		p[n] = 0
	}
	return C.open(&char(&p[0]), C.O_RDONLY | C.O_CLOEXEC)
}

// active_log_dup duplicates a descriptor (-1 on failure) — the deferred
// fsync's own handle on the log (#784 S0).
fn active_log_dup(fd int) int {
	return C.dup(fd)
}

// active_log_fsync makes a duplicated descriptor's bytes durable at level `d`
// (W1-DUR) and closes it; false when the flush failed.
pub fn active_log_fsync(fd int, d Durability) bool {
	ok := durable_sync(fd, d)
	C.close(fd)
	return ok
}

// active_log_fsync_on is active_log_fsync with the log's device known
// (durable_sync_on)
pub fn active_log_fsync_on(fd int, d Durability, dev u64) bool {
	ok := durable_sync_on(fd, d, dev)
	C.close(fd)
	return ok
}

// active_log_fsync_ref is active_log_fsync_on of a shared sync descriptor:
// its hold let go after the flush (take_sync_ref)
pub fn active_log_fsync_ref(s &SyncFd, d Durability, dev u64) bool {
	ok := durable_sync_on(s.fd, d, dev)
	s.release()
	return ok
}

fn C.pwrite(fd int, buf voidptr, n usize, off i64) isize

// held_zero_range writes zeros over [from, to) of `fd`, a page a write
fn held_zero_range(fd int, from i64, to i64) bool {
	page := unsafe { vcalloc_noscan(zero_ahead_page) }
	defer {
		unsafe { free(page) }
	}
	mut at := from
	for at < to {
		n := if to - at < zero_ahead_page { to - at } else { i64(zero_ahead_page) }
		w := unsafe { C.pwrite(fd, page, usize(n), at) }
		if w < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return false
		}
		at += i64(w)
	}
	return true
}

// held_cut cuts the open file to `n` bytes, the bytes before them untouched
fn held_cut(fd int, n i64) bool {
	return C.ftruncate(i32(fd), u64(n)) == 0
}
