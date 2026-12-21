module cxstore

import os

// active_log_io (Windows) — the log read whole (no mapping helper here yet).

fn active_log_map(path string) !([]u8, voidptr, usize) {
	d := os.read_bytes(path) or { return error('cxstore: active log ${path} unreadable: ${err.msg()}') }
	return d, unsafe { nil }, usize(0)
}

fn active_log_unmap(ptr voidptr, n usize) {
}

fn active_log_pread(path string, off i64, n int) ?[]u8 {
	mut f := os.open(path) or { return none }
	defer {
		f.close()
	}
	mut out := []u8{len: n}
	got := f.read_bytes_into(u64(off), mut out) or { return none }
	if got != n {
		return none
	}
	return out
}

// active_log_pread_fd — no positioned read on a held descriptor here; the
// caller falls back to active_log_pread (#784 S0).
fn active_log_pread_fd(fd int, off i64, n int) ?[]u8 {
	return none
}

// active_log_pread_held_fd — no positioned read on a held descriptor here (active_get reads)
fn active_log_pread_held_fd(fd int, off i64, mut buf []u8) bool {
	return false
}

// active_log_dup — not used on Windows: the store never sets defer_sync there
// (store_gc_wait), so every log append fsyncs under the lock as before.
fn active_log_dup(fd int) int {
	return -1
}

fn active_log_open_ro(path string) int {
	return -1
}

fn active_log_open_ro_in(dir string, name string) int {
	return -1
}

fn active_log_pread_raw(fd int, p &u8, n int, off i64) bool {
	return false
}

// active_log_pread_into — not reached: active_log_open_ro answers no
// descriptor here, so seal_write reads the log whole.
fn active_log_pread_into(fd int, mut buf []u8, n int, off i64) int {
	return -1
}

fn active_log_size(fd int) i64 {
	return -1
}

fn active_log_close(fd int) {
}

pub fn active_log_fsync(fd int, d Durability) bool {
	return true
}

pub fn active_log_fsync_on(fd int, d Durability, dev u64) bool {
	return true
}

pub fn active_log_fsync_ref(s &SyncFd, d Durability, dev u64) bool {
	s.release()
	return true
}

// held_zero_range — no zeros are written ahead here (set_zero_ahead is off)
fn held_zero_range(fd int, from i64, to i64) bool {
	return false
}

fn C._chsize_s(fd int, n i64) int

// held_cut cuts the open file to `n` bytes
fn held_cut(fd int, n i64) bool {
	return C._chsize_s(fd, n) == 0
}
