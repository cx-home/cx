module store

import os

#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>

fn C.munmap(addr voidptr, length usize) int
fn C.lseek(fd i32, offset i64, whence i32) i64

#include <sys/resource.h>

// struct rlimit as [2]u64 (rlim_cur, rlim_max), as vlib/os declares setrlimit
fn C.getrlimit(resource i32, rlp voidptr) i32

// cold_fd_soft_limit — the process's descriptor limit (RLIMIT_NOFILE, soft),
// or 256 when it does not read.
fn cold_fd_soft_limit() i64 {
	mut rl := [2]u64{}
	if C.getrlimit(i32(C.RLIMIT_NOFILE), voidptr(&rl[0])) != 0 {
		return 256
	}
	if rl[0] > u64(1) << 40 {
		return i64(1) << 40
	}
	return i64(rl[0])
}

// sfilt_mem_alloc — `n` bytes of zeroed pages of their own for a stack
// filter's words (store.md §10.1 Memory): an anonymous private mapping, its
// pages resident only once written, returned to the system whole by
// sfilt_mem_free — never a block the allocator keeps for reuse. nil when
// refused.
fn sfilt_mem_alloc(n usize) voidptr {
	p := unsafe { C.mmap(voidptr(0), n, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
	if isnil(p) || p == voidptr(C.MAP_FAILED) {
		return unsafe { nil }
	}
	return p
}

fn sfilt_mem_free(p voidptr, n usize) {
	unsafe { C.munmap(p, n) }
}

// cold_map maps a checkpoint image read-only: its pages come in as the
// lookups touch them and stay the page cache's (cx-platform-store#15). A
// failed map falls back to reading the file.
fn cold_map(path string, size int) !([]u8, voidptr, usize) {
	mut f := os.open(path) or { return error('checkpoint image ${os.base(path)} unreadable: ${err.msg()}') }
	ptr := unsafe { C.mmap(voidptr(0), usize(size), C.PROT_READ, C.MAP_PRIVATE, i32(f.fd), 0) }
	f.close()
	if isnil(ptr) || ptr == voidptr(C.MAP_FAILED) {
		data := os.read_bytes(path) or {
			return error('checkpoint image ${os.base(path)} unreadable: ${err.msg()}')
		}
		return data, unsafe { nil }, usize(0)
	}
	mut data := []u8{}
	unsafe {
		data.data = ptr
		data.len = size
		data.cap = size
		data.flags = .nofree
	}
	return data, ptr, usize(size)
}

fn cold_unmap(ptr voidptr, len usize) {
	unsafe { C.munmap(ptr, len) }
}

// cold_remap maps the image at `path` afresh over its mapping [ptr, ptr+len)
// (MAP_FIXED): the same bytes at the same addresses, so a reader on another
// thread reads on, while the pages the old mapping had faulted in leave the
// process's resident set (cx-platform-store#26, store.md §10.1 Memory). The
// file must still be `len` bytes. False when the file does not open or the
// map is refused; the kernel then keeps the old mapping (XNU restores a
// refused overwrite). Linux may already have removed it, so there a refused
// remap stops the process rather than leave a hole a reader would fault on.
fn cold_remap(ptr voidptr, len usize, path string) bool {
	mut f := os.open(path) or { return false }
	p := unsafe { C.mmap(ptr, len, C.PROT_READ, C.MAP_PRIVATE | C.MAP_FIXED, i32(f.fd), 0) }
	f.close()
	if p != ptr {
		$if linux {
			panic('cx store: checkpoint image ${os.base(path)}: its renewed mapping was refused and the old one may be gone; restart the process')
		}
		return false
	}
	return true
}

// cold_fd_open opens an image for its renewals (ColdImage.renew): read-only,
// not inherited by a child process. -1 when it does not open.
fn cold_fd_open(path string) int {
	return int(C.open(&char(path.str), C.O_RDONLY | C.O_CLOEXEC))
}

fn C.pread(fd i32, buf voidptr, n usize, off i64) isize

// cold_pread reads `n` bytes at `off` of `fd` into `buf` (a short read is
// retried, and a read a signal interrupted, EINTR) and answers the bytes
// read, or -1.
fn cold_pread(fd int, buf voidptr, n int, off i64) int {
	mut got := 0
	for got < n {
		r := unsafe { C.pread(i32(fd), &u8(buf) + got, usize(n - got), off + got) }
		if r < 0 && C.errno == C.EINTR {
			continue
		}
		if r <= 0 {
			return if got > 0 { got } else { -1 }
		}
		got += int(r)
	}
	return got
}

fn cold_fd_close(fd int) {
	C.close(i32(fd))
}

// cold_fd_size — the size of the file behind `fd`, or -1.
fn cold_fd_size(fd int) i64 {
	return C.lseek(i32(fd), 0, C.SEEK_END)
}

// cold_remap_fd is cold_remap from a descriptor the image holds: no path
// lookup, open or close a renewal.
fn cold_remap_fd(ptr voidptr, len usize, fd int) bool {
	p := unsafe { C.mmap(ptr, len, C.PROT_READ, C.MAP_PRIVATE | C.MAP_FIXED, i32(fd), 0) }
	if p != ptr {
		$if linux {
			panic('cx store: a checkpoint image\'s renewed mapping was refused and the old one may be gone; restart the process')
		}
		return false
	}
	return true
}
